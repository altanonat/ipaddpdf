import PDFKit
import QuartzCore
import SwiftUI
import UIKit

// MARK: - ReaderView (SwiftUI wrapper)

struct ReaderView: UIViewRepresentable {
    /// Changes every time a new document or blank notebook is opened.
    let documentID: UUID
    /// Nil for a blank-only notebook (no underlying PDF file).
    let documentURL: URL?
    let coordinator: InkCoordinator

    final class Coordinator {
        var loadedDocumentID: UUID?
        var loadedSlots: [PageSlot] = []
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeUIView(context: Context) -> FastReaderScrollView {
        let view = FastReaderScrollView()
        view.coordinator = coordinator
        coordinator.readerView = view
        let doc = documentURL.flatMap { PDFDocument(url: $0) }
        view.setContent(pdfDocument: doc, slots: coordinator.slots)
        context.coordinator.loadedDocumentID = documentID
        context.coordinator.loadedSlots = coordinator.slots
        view.applyTool(coordinator.tool)
        return view
    }

    func updateUIView(_ uiView: FastReaderScrollView, context: Context) {
        uiView.coordinator = coordinator
        coordinator.readerView = uiView
        if context.coordinator.loadedDocumentID != documentID {
            context.coordinator.loadedDocumentID = documentID
            let doc = documentURL.flatMap { PDFDocument(url: $0) }
            uiView.setContent(pdfDocument: doc, slots: coordinator.slots)
            context.coordinator.loadedSlots = coordinator.slots
            uiView.applyTool(coordinator.tool)
        } else if context.coordinator.loadedSlots != coordinator.slots {
            context.coordinator.loadedSlots = coordinator.slots
            uiView.applySlots(coordinator.slots)
        }
    }
}

// MARK: - FastReaderScrollView

/// Fast, low-latency PDF & notebook scroll view designed for Apple Pencil:
///
/// * Pages are rasterised via `PDFPage.draw(with: .cropBox, to:)` at the
///   current zoom bucket (respecting 0/90/180/270° rotation and crop boxes)
///   into an LRU-bounded cache; only visible pages exist in memory.
/// * `delaysContentTouches = false` removes UIScrollView's ~150 ms pen-down
///   buffering delay so Apple Pencil ink appears immediately on contact.
/// * Touch arbitration separates Pencil from finger/palm: Pencil always
///   writes/erases while 1 finger scrolls (or 2 fingers when finger-drawing
///   is enabled), with palm-lift cooldown and pinch suppression while drawing.
/// * A single `UIPencilInteraction` handles Apple Pencil double-tap cleanly
///   across all pages.
final class FastReaderScrollView: UIScrollView {
    weak var coordinator: InkCoordinator?

    private(set) var slots: [PageSlot] = []
    private var pdfPages: [PDFPage] = []
    private var pageSizes: [CGSize] = []     // upright displayed size per slot
    private var pageOffsets: [CGFloat] = []  // y origin of each page in content coords
    private var maxPageWidth: CGFloat = 0
    private var unscaledContentSize: CGSize = .zero

    let contentView = UIView()
    private var pageViews: [Int: PageView] = [:]
    private var imageCache = NSCache<NSNumber, UIImage>()
    private let renderQueue = DispatchQueue(label: "prink.render", qos: .userInitiated)

    private var needsFit = true
    private var isRelayingOut = false
    private var lastBoundsSize: CGSize = .zero
    private var lastVisibleRange: Range<Int>?
    private var lastReportedPageIndex: Int = -1
    private var documentRef: PDFDocument?
    private var documentGeneration: Int = 0
    private var pendingZoomRender: DispatchWorkItem?

    /// Active ink canvas currently receiving a live stroke/erase gesture.
    fileprivate weak var activeInkCanvas: InkCanvasView?
    /// Timestamp when the last Apple Pencil stroke ended (palm-lift cooldown).
    fileprivate var lastPencilEndTime: TimeInterval = 0

    private let topMargin: CGFloat = 24
    private let spacing: CGFloat = 24
    private let sideMargin: CGFloat = 24

    override init(frame: CGRect) {
        super.init(frame: frame)
        delegate = self
        // Eliminate UIScrollView's ~150 ms touch-down delay so Apple Pencil
        // strokes and dots begin immediately with zero artificial lag.
        delaysContentTouches = false
        canCancelContentTouches = true

        // Arbitrate touches by type on both pan and pinch recognisers so
        // Pencil touches and resting palms never hijack drawing.
        panGestureRecognizer.delegate = self
        pinchGestureRecognizer?.delegate = self

        backgroundColor = .systemGray5
        minimumZoomScale = 0.4
        maximumZoomScale = 6.0
        showsVerticalScrollIndicator = true
        showsHorizontalScrollIndicator = false
        contentInsetAdjustmentBehavior = .never
        imageCache.countLimit = 48
        imageCache.totalCostLimit = 220_000_000
        contentView.backgroundColor = .clear
        addSubview(contentView)

        // Single Apple Pencil hardware double-tap interaction for the whole
        // reader (attaching one per page causes multiple firings).
        let pencilInteraction = UIPencilInteraction()
        pencilInteraction.delegate = self
        addInteraction(pencilInteraction)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func touchesShouldCancel(in view: UIView) -> Bool {
        if let canvas = view as? InkCanvasView, canvas.hasActiveTouch {
            return false
        }
        return super.touchesShouldCancel(in: view)
    }

    // MARK: Document

    func setContent(pdfDocument doc: PDFDocument?, slots newSlots: [PageSlot]) {
        activeInkCanvas?.finishOrCancelActiveGesture()
        pendingZoomRender?.cancel()
        documentGeneration &+= 1
        // Always flush cached page bitmaps from any previous document!
        imageCache.removeAllObjects()

        isRelayingOut = true
        for pv in pageViews.values { pv.removeFromSuperview() }
        pageViews.removeAll()
        lastVisibleRange = nil
        lastReportedPageIndex = -1
        pdfPages = []
        pageSizes = []
        pageOffsets = []
        slots = newSlots
        documentRef = doc
        if let doc {
            pdfPages = (0..<doc.pageCount).compactMap { doc.page(at: $0) }
        }
        // Reset zoom safely while `isRelayingOut` suppresses delegate callbacks.
        setZoomScale(1.0, animated: false)
        contentInset = .zero
        contentOffset = .zero
        guard !slots.isEmpty else {
            unscaledContentSize = .zero
            contentView.bounds = .zero
            contentView.center = .zero
            contentSize = .zero
            isRelayingOut = false
            coordinator?.updateCurrentPage(index: 0, total: 0)
            return
        }
        computePageSizes()
        needsFit = true
        relayoutContent()
        isRelayingOut = false
        if bounds.width > 0 { fitWidth(animated: false) }
        updateVisiblePages(forceRender: true)
        reportCurrentPageIfNeeded()
    }

    /// Slot list changed (blank page inserted/deleted): rebuild layout and
    /// page views, keeping the same zoom and focusing `focusIndex` if provided.
    func applySlots(_ newSlots: [PageSlot], focusIndex: Int? = nil) {
        if newSlots == slots { return }
        activeInkCanvas?.finishOrCancelActiveGesture()
        let anchorIndex = min(focusIndex ?? (currentPageIndex ?? 0), max(0, newSlots.count - 1))
        let anchorZoom = max(minimumZoomScale, min(maximumZoomScale, zoomScale))

        // Suppress synchronous UIScrollViewDelegate callbacks while `slots`,
        // `pageSizes`, and `pageOffsets` are being rebuilt.
        isRelayingOut = true
        for pv in pageViews.values { pv.removeFromSuperview() }
        pageViews.removeAll()
        lastVisibleRange = nil
        lastReportedPageIndex = -1
        slots = newSlots
        pageSizes = []
        pageOffsets = []
        guard !slots.isEmpty else {
            setZoomScale(1.0, animated: false)
            unscaledContentSize = .zero
            contentView.bounds = .zero
            contentView.center = .zero
            contentSize = .zero
            isRelayingOut = false
            coordinator?.updateCurrentPage(index: 0, total: 0)
            return
        }
        computePageSizes()
        setZoomScale(1.0, animated: false)
        relayoutContent()
        setZoomScale(anchorZoom, animated: false)
        updateContentInsetsForCentering()
        if pageOffsets.indices.contains(anchorIndex) {
            let maxY = max(-contentInset.top, contentSize.height - bounds.height + contentInset.bottom)
            let y = min(maxY, max(-contentInset.top, pageOffsets[anchorIndex] * anchorZoom - 12))
            setContentOffset(CGPoint(x: contentOffset.x, y: y), animated: false)
        }
        isRelayingOut = false
        updateVisiblePages(forceRender: true)
        reportCurrentPageIfNeeded()
    }

    private func computePageSizes() {
        pageSizes = slots.map { slot in
            switch slot {
            case .pdf(let index):
                return pdfPages.indices.contains(index)
                    ? PDFExporter.displayedSize(for: pdfPages[index])
                    : CGSize(width: 612, height: 792)
            case .blank(_, _, let width, let height):
                return CGSize(width: width, height: height)
            }
        }
        maxPageWidth = pageSizes.map(\.width).max() ?? 0
    }

    /// Rust ink key for the page currently centred on screen.
    func currentRustPageKey() -> UInt32? {
        guard let idx = currentPageIndex, slots.indices.contains(idx) else { return nil }
        return slots[idx].rustKey
    }

    func applyTool(_ tool: InkTool) {
        // Safely finish/cancel any in-flight stroke if the tool changed mid-stroke
        // (e.g. accidental Pencil double-tap while drawing).
        activeInkCanvas?.finishOrCancelActiveGesture()
        updateGestureArbitration()
        for pv in pageViews.values {
            pv.inkCanvas.isUserInteractionEnabled = true
            pv.inkCanvas.hideHoverCursor()
        }
    }

    func updateGestureArbitration() {
        guard let coordinator else { return }
        let fingerDraws = coordinator.allowFingerDrawing && (coordinator.tool == .pen || coordinator.tool == .eraser)
        // When finger drawing is on, 1 finger writes/erases and 2 fingers scroll/zoom.
        // When finger drawing is off, Apple Pencil writes/erases and 1 finger scrolls.
        panGestureRecognizer.minimumNumberOfTouches = fingerDraws ? 2 : 1
        panGestureRecognizer.isEnabled = true
    }

    var currentPageIndex: Int? {
        guard !slots.isEmpty else { return nil }
        let midY = visibleContentRect().midY
        return pageIndex(atY: midY)
    }

    func zoom(by factor: CGFloat) {
        let target = min(max(zoomScale * factor, minimumZoomScale), maximumZoomScale)
        needsFit = false
        setZoomScale(target, animated: true)
        schedulePostZoomRender(targetScale: target, delay: 0.32)
    }

    func zoomToFit() {
        needsFit = true
        fitWidth(animated: true)
    }

    func reloadVisiblePages() {
        for pv in pageViews.values { pv.reloadStrokes() }
    }

    func reloadPage(_ index: Int) {
        pageViews[index]?.reloadStrokes()
    }

    /// Jump smoothly to a specific 0-based page index.
    func scrollToPage(_ index: Int, animated: Bool) {
        guard pageOffsets.indices.contains(index) else { return }
        let maxY = max(-contentInset.top, contentSize.height - bounds.height + contentInset.bottom)
        let targetY = min(maxY, max(-contentInset.top, pageOffsets[index] * zoomScale - 12))
        setContentOffset(CGPoint(x: contentOffset.x, y: targetY), animated: animated)
        if !animated {
            updateVisiblePages(forceRender: false)
        }
    }

    /// Updates a blank page's template style in place without recreating the
    /// page view or disturbing scroll position/ink.
    func updatePageTemplate(at index: Int, style: PageStyle) {
        guard slots.indices.contains(index),
              case .blank(let key, _, let width, let height) = slots[index] else { return }
        slots[index] = .blank(key: key, style: style, width: width, height: height)
        pageViews[index]?.applyBlankStyle(style, zoom: zoomScale)
    }

    // MARK: Layout

    override func layoutSubviews() {
        super.layoutSubviews()
        guard !isRelayingOut else { return }
        if bounds.size != lastBoundsSize {
            let hadSize = lastBoundsSize != .zero
            lastBoundsSize = bounds.size
            if !slots.isEmpty {
                relayoutContent()
                if needsFit {
                    fitWidth(animated: false)
                } else if hadSize {
                    updateContentInsetsForCentering()
                    updateVisiblePages(forceRender: false)
                }
            }
        }
    }

    /// Updates page layout safely regardless of current `zoomScale` (never
    /// writes `contentView.frame` directly while `contentView.transform` is scaled).
    private func relayoutContent() {
        guard !slots.isEmpty, pageSizes.count == slots.count else { return }
        pageOffsets.removeAll(keepingCapacity: true)
        var y = topMargin
        for i in slots.indices {
            pageOffsets.append(y)
            y += pageSizes[i].height + spacing
        }
        let totalHeight = y - spacing + topMargin
        let width = maxPageWidth + sideMargin * 2
        unscaledContentSize = CGSize(width: width, height: totalHeight)

        let scale = zoomScale
        contentView.bounds = CGRect(x: 0, y: 0, width: width, height: totalHeight)
        contentView.center = CGPoint(x: width * scale / 2, y: totalHeight * scale / 2)
        contentSize = CGSize(width: width * scale, height: totalHeight * scale)
        for (i, pv) in pageViews where pageSizes.indices.contains(i) && pageOffsets.indices.contains(i) {
            pv.frame = frame(forPage: i)
        }
        updateContentInsetsForCentering()
    }

    private func updateContentInsetsForCentering() {
        let horizontalInset = max(0, (bounds.width - contentSize.width) / 2)
        let verticalInset = max(0, (bounds.height - contentSize.height) / 2)
        let target = UIEdgeInsets(top: verticalInset, left: horizontalInset, bottom: verticalInset, right: horizontalInset)
        if contentInset != target {
            contentInset = target
        }
    }

    private func frame(forPage i: Int) -> CGRect {
        let size = pageSizes[i]
        let x = sideMargin + (maxPageWidth - size.width) / 2
        return CGRect(x: x, y: pageOffsets[i], width: size.width, height: size.height)
    }

    private func fitWidth(animated: Bool) {
        guard bounds.width > 0, !pageSizes.isEmpty else { return }
        let idx = currentPageIndex ?? 0
        let refWidth = pageSizes.indices.contains(idx) ? pageSizes[idx].width : pageSizes[0].width
        let target = (bounds.width - sideMargin * 2) / max(refWidth, 1)
        let clamped = min(max(target, minimumZoomScale), maximumZoomScale)
        needsFit = false
        setZoomScale(clamped, animated: animated)
        updateContentInsetsForCentering()
        if animated {
            schedulePostZoomRender(targetScale: clamped, delay: 0.32)
        } else {
            updateVisiblePages(forceRender: true)
            for pv in pageViews.values { pv.updateInkScale(clamped) }
        }
    }

    private func schedulePostZoomRender(targetScale: CGFloat, delay: TimeInterval) {
        pendingZoomRender?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.updateContentInsetsForCentering()
            self.updateVisiblePages(forceRender: true)
            for pv in self.pageViews.values { pv.updateInkScale(self.zoomScale) }
        }
        pendingZoomRender = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }

    // MARK: Visible pages

    private func visibleContentRect() -> CGRect {
        convert(bounds, to: contentView)
    }

    private func pageIndex(atY y: CGFloat) -> Int {
        let count = min(slots.count, pageOffsets.count)
        guard count > 0 else { return 0 }
        var lo = 0
        var hi = count - 1
        var ans = 0
        while lo <= hi {
            let mid = (lo + hi) / 2
            if pageOffsets[mid] <= y {
                ans = mid
                lo = mid + 1
            } else {
                hi = mid - 1
            }
        }
        return ans
    }

    private func visibleRange(expansionScreens: CGFloat) -> Range<Int>? {
        let count = min(slots.count, min(pageSizes.count, pageOffsets.count))
        guard count > 0, bounds.height > 0 else { return nil }
        var rect = visibleContentRect()
        rect.origin.y -= rect.height * expansionScreens
        rect.size.height *= 1 + expansionScreens * 2
        let start = max(0, pageIndex(atY: rect.minY) - 1)
        let end = min(count, pageIndex(atY: rect.maxY) + 2)
        guard end > start else { return nil }
        return start..<end
    }

    private var scaleBucket: Int {
        Int((zoomScale * UIScreen.main.scale * 10).rounded())
    }

    private func reportCurrentPageIfNeeded() {
        let total = slots.count
        guard total > 0, let idx = currentPageIndex else { return }
        if idx != lastReportedPageIndex {
            lastReportedPageIndex = idx
            coordinator?.updateCurrentPage(index: idx, total: total)
        }
    }

    private func updateVisiblePages(forceRender: Bool) {
        guard !isRelayingOut,
              !slots.isEmpty,
              pageSizes.count == slots.count,
              pageOffsets.count == slots.count,
              bounds.width > 0 else { return }
        reportCurrentPageIfNeeded()
        guard let range = visibleRange(expansionScreens: 1.2) else { return }
        if !forceRender, let last = lastVisibleRange, last == range { return }
        lastVisibleRange = range

        // Drop page views that are far off screen (bounded memory), never
        // dropping the page actively being drawn on.
        let keepLo = max(0, range.lowerBound - 3)
        let keepHi = min(slots.count, range.upperBound + 3)
        for idx in Array(pageViews.keys) where idx < keepLo || idx >= keepHi {
            if let pv = pageViews[idx], pv.inkCanvas === activeInkCanvas { continue }
            pageViews[idx]?.removeFromSuperview()
            pageViews.removeValue(forKey: idx)
        }

        let bucket = scaleBucket
        for idx in range {
            let pv = ensurePageView(idx)
            pv.inkCanvas.isUserInteractionEnabled = true
            if forceRender || pv.imageView.image == nil || pv.renderedBucket != bucket {
                requestRender(idx, into: pv)
            }
        }
    }

    private func ensurePageView(_ idx: Int) -> PageView {
        if let existing = pageViews[idx] { return existing }
        let slot = slots[idx]
        let pv = PageView(pageIndex: idx, pageSize: pageSizes[idx], frame: frame(forPage: idx), blankStyle: slot.blankStyle)
        pv.inkCanvas.coordinator = coordinator
        pv.inkCanvas.scrollView = self
        pv.inkCanvas.pageKey = slot.rustKey
        pv.updateInkScale(zoomScale)
        contentView.addSubview(pv)
        pageViews[idx] = pv
        pv.reloadStrokes()
        return pv
    }

    private func requestRender(_ idx: Int, into pv: PageView) {
        let bucket = scaleBucket
        pv.requestedBucket = bucket
        // Blank pages draw their template as vector layers — no raster.
        guard case .pdf(let pdfIndex) = slots[idx], pdfPages.indices.contains(pdfIndex) else {
            pv.imageView.image = nil
            pv.renderedBucket = bucket
            return
        }
        let key = NSNumber(value: pdfIndex * 1_000_000 + bucket)
        if let cached = imageCache.object(forKey: key) {
            pv.imageView.image = cached
            pv.renderedBucket = bucket
            return
        }
        let page = pdfPages[pdfIndex]
        let sizePt = pageSizes[idx]
        let gen = documentGeneration
        // Render at the current zoom (times screen scale), capped to a
        // 4096 px longest edge to bound memory on huge pages.
        var renderScale = max(zoomScale * UIScreen.main.scale, 1.0)
        let maxDim: CGFloat = 4096
        let longest = max(sizePt.width, sizePt.height) * renderScale
        if longest > maxDim { renderScale *= maxDim / longest }
        let target = CGSize(width: max(1, (sizePt.width * renderScale).rounded()),
                            height: max(1, (sizePt.height * renderScale).rounded()))
        let scaleX = target.width / max(sizePt.width, 1)
        let scaleY = target.height / max(sizePt.height, 1)
        renderQueue.async { [weak self] in
            let format = UIGraphicsImageRendererFormat()
            format.scale = 1.0
            format.opaque = true
            let renderer = UIGraphicsImageRenderer(size: target, format: format)
            let image = renderer.image { ctx in
                let cg = ctx.cgContext
                cg.setFillColor(UIColor.white.cgColor)
                cg.fill(CGRect(origin: .zero, size: target))
                // Flip into Quartz bottom-left space and scale to target pixels.
                // `PDFPage.draw(with: .cropBox, to:)` handles rotation, cropBox
                // origin translation, and embedded annotations automatically.
                cg.translateBy(x: 0, y: target.height)
                cg.scaleBy(x: scaleX, y: -scaleY)
                page.draw(with: .cropBox, to: cg)
            }
            DispatchQueue.main.async { [weak self] in
                guard let self, self.documentGeneration == gen else { return }
                self.imageCache.setObject(image, forKey: key, cost: Int(target.width * target.height * 4))
                guard let current = self.pageViews[idx], current === pv,
                      current.requestedBucket == bucket else { return }
                current.imageView.image = image
                current.renderedBucket = bucket
            }
        }
    }
}

extension FastReaderScrollView: UIScrollViewDelegate, UIGestureRecognizerDelegate {
    /// Arbitrates Pencil vs finger/palm touches on pan and pinch recognisers:
    /// * Pencil touches never trigger scrolling or pinching.
    /// * While a stroke/erase is in flight, pan & pinch ignore resting palms.
    /// * A short cooldown after Pencil lift suppresses accidental palm-lift jolt.
    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
        if gestureRecognizer === panGestureRecognizer || gestureRecognizer === pinchGestureRecognizer {
            if touch.type == .pencil { return false }
            if activeInkCanvas != nil { return false }
            if gestureRecognizer === panGestureRecognizer && (CACurrentMediaTime() - lastPencilEndTime) < 0.18 {
                return false
            }
        }
        return true
    }

    func viewForZooming(in scrollView: UIScrollView) -> UIView? { contentView }

    func scrollViewDidScroll(_ scrollView: UIScrollView) {
        guard !isRelayingOut else { return }
        updateVisiblePages(forceRender: false)
    }

    func scrollViewDidZoom(_ scrollView: UIScrollView) {
        guard !isRelayingOut else { return }
        updateContentInsetsForCentering()
    }

    func scrollViewDidEndZooming(_ scrollView: UIScrollView, with view: UIView?, atScale scale: CGFloat) {
        guard !isRelayingOut else { return }
        updateContentInsetsForCentering()
        updateVisiblePages(forceRender: true)
        for pv in pageViews.values { pv.updateInkScale(scale) }
    }
}

extension FastReaderScrollView: UIPencilInteractionDelegate {
    /// Single handler for Apple Pencil double-tap (Pencil 2 / Pro): toggles
    /// between Pen and Eraser unless the user explicitly disabled double-tap
    /// in iPad Settings.
    func pencilInteractionDidTap(_ interaction: UIPencilInteraction) {
        guard let coordinator else { return }
        if UIPencilInteraction.preferredTapAction == .ignore { return }
        coordinator.tool = coordinator.tool == .eraser ? .pen : .eraser
    }
}

// MARK: - PageView

final class PageView: UIView {
    let pageIndex: Int
    let pageSize: CGSize
    let imageView = UIImageView()
    let inkCanvas: InkCanvasView
    private var templateLayers: [CAShapeLayer] = []

    var renderedBucket = 0
    var requestedBucket = 0

    init(pageIndex: Int, pageSize: CGSize, frame: CGRect, blankStyle: PageStyle? = nil) {
        self.pageIndex = pageIndex
        self.pageSize = pageSize
        inkCanvas = InkCanvasView(frame: CGRect(origin: .zero, size: pageSize))
        super.init(frame: frame)
        backgroundColor = .white
        layer.borderWidth = 1.0 / UIScreen.main.scale
        layer.borderColor = UIColor.separator.cgColor

        imageView.frame = bounds
        imageView.contentMode = .scaleToFill
        imageView.isUserInteractionEnabled = false
        addSubview(imageView)

        if let blankStyle {
            applyBlankStyle(blankStyle, zoom: 1.0)
        }

        addSubview(inkCanvas)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func applyBlankStyle(_ style: PageStyle, zoom: CGFloat) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        for tl in templateLayers { tl.removeFromSuperlayer() }
        templateLayers.removeAll()
        let drawing = TemplateRenderer.drawing(style: style, size: pageSize)
        let scale = min(4.0, UIScreen.main.scale * max(zoom, 1.0))
        let strokeLayer = CAShapeLayer()
        strokeLayer.frame = bounds
        strokeLayer.path = drawing.stroke
        strokeLayer.strokeColor = TemplateRenderer.lineColor.cgColor
        strokeLayer.lineWidth = 0.75
        strokeLayer.fillColor = nil
        strokeLayer.contentsScale = scale
        let fillLayer = CAShapeLayer()
        fillLayer.frame = bounds
        fillLayer.path = drawing.fill
        fillLayer.fillColor = TemplateRenderer.lineColor.cgColor
        fillLayer.strokeColor = nil
        fillLayer.contentsScale = scale
        // Insert beneath inkCanvas so strokes stay on top of template lines.
        layer.insertSublayer(strokeLayer, below: inkCanvas.layer)
        layer.insertSublayer(fillLayer, below: inkCanvas.layer)
        templateLayers = [strokeLayer, fillLayer]
        CATransaction.commit()
    }

    func reloadStrokes() { inkCanvas.reloadStrokes() }

    func updateInkScale(_ zoom: CGFloat) {
        let s = min(4.0, UIScreen.main.scale * max(zoom, 1.0))
        for tl in templateLayers { tl.contentsScale = s }
        inkCanvas.updateContentsScale(zoom)
    }
}

// MARK: - InkCanvasView

/// High-responsiveness Apple Pencil canvas for one page.
///
/// Key design choices for OneNote/GoodNotes-grade writing feel:
/// * **Zero idle bitmap backing store** — does NOT override `draw(_:)` (which
///   allocates ~30 MB per visible page at 4× zoom). Live strokes render into
///   tiny chunked vector `CAShapeLayer`s (≤24 segments per chunk) so only the
///   latest ~20–60 pt patch re-rasterises per 240 Hz touch batch, and older
///   chunks stay frozen on the GPU.
/// * **No implicit Core Animation lag** — all layer frame/path/position updates
///   disable implicit animations, eliminating the 250 ms rubber-band drift on
///   predicted ink.
/// * **Sub-point precision + estimated property updates** — uses
///   `preciseLocation(in:)` and implements `touchesEstimatedPropertiesUpdated`
///   to feed hardware-refined Apple Pencil force/tilt/position into Rust.
/// * **Zero pen-up pop** — live ink uses the exact same pressure + velocity
///   width curve, arc-length start taper, and opacity (with `allowsGroupOpacity`
///   for seamless semi-transparent highlighters) as the Rust finaliser.
/// * **Bowtie-free geometry** — live segments use tangent-aligned capsules with
///   round joins; committed strokes use centripetal Catmull-Rom densification
///   and corner-splitting at sharp turns/hairpins.
/// * **Continuous segment eraser + visual cursor + Apple Pencil hover** —
///   fast eraser swipes test segment-to-stroke distance across coalesced
///   touches and group into a single Undo step.
final class InkCanvasView: UIView {
    weak var coordinator: InkCoordinator?
    weak var scrollView: FastReaderScrollView?
    /// Rust ink key for this page slot (PDF index or stable blank key).
    var pageKey: UInt32 = 0

    /// Disables all implicit Core Animation transitions on standalone layers.
    private static let noActions: [String: CAAction] = [
        "position": NSNull(),
        "bounds": NSNull(),
        "hidden": NSNull(),
        "opacity": NSNull(),
        "path": NSNull(),
        "contentsScale": NSNull(),
        "fillColor": NSNull(),
        "strokeColor": NSNull(),
        "lineWidth": NSNull(),
        "sublayers": NSNull()
    ]

    private var strokeLayers: [UInt64: CAShapeLayer] = [:]

    // Live stroke chunked vector layers (created only while drawing)
    private var liveContainerLayer: CALayer?
    private var activeChunkLayer: CAShapeLayer?
    private var activeChunkPath: CGMutablePath?
    private var activeChunkSegmentCount: Int = 0
    private var predictedLayer: CAShapeLayer?
    private static let maxSegmentsPerChunk = 24

    // Eraser / Apple Pencil Hover visual cursor
    private var cursorLayer: CAShapeLayer?

    // Live stroke state
    private var liveOpaqueColor: UIColor = .red
    private var liveColorARGB: UInt32 = 0xFFFF0000
    private var liveOpacity: Float = 1.0
    private var liveBaseWidth: CGFloat = 3.0
    private var liveLastPoint: CGPoint?
    private var liveLastWidth: CGFloat = 3.0
    private var liveLastTimestamp: TimeInterval = 0
    private var liveSmoothedVelocity: CGFloat = 0
    private var liveSmoothedWidth: CGFloat?
    private var liveArcLength: CGFloat = 0

    // Hold-to-snap straight line state
    private var strokeStartPoint: CGPoint = .zero
    private var rawStrokePoints: [CGPoint] = []
    private var snapStillAnchor: CGPoint = .zero
    private var snapTimer: DispatchWorkItem?
    private var isSnappedLine = false
    private var snappedLineEnd: CGPoint = .zero
    private var snappedLineWidth: CGFloat = 3.0
    private var snappedLinePressure: Float = 0.65
    private var snappedLineLayer: CAShapeLayer?

    // Touch & Rust tracking
    private var activeTouch: UITouch?
    private var activeStrokeID: UInt64 = 0
    private var activeGestureTool: InkTool = .navigate
    private var strokeStartTimestamp: TimeInterval = 0
    private var committedSampleCount: UInt32 = 0
    private var estimationMap: [NSNumber: UInt32] = [:]

    // Eraser drag state
    private var lastEraserPoint: CGPoint?
    private var eraserDidEraseInGesture = false

    private var displayContentsScale: CGFloat = UIScreen.main.scale
    /// Reused FFI send buffers (no per-event allocations on the touch hot path).
    private var reuseXs: [Float] = []
    private var reuseYs: [Float] = []
    private var reusePs: [Float] = []
    private var reuseTs: [UInt32] = []
    /// True while this canvas has temporarily disabled the reader's pan
    /// recogniser for the duration of an ink stroke.
    private var panLocked = false

    var hasActiveTouch: Bool { activeTouch != nil }

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .clear
        // MUST be true so a palm resting on the canvas BEFORE Apple Pencil
        // touches down does not cause UIKit to drop the Pencil touch!
        isMultipleTouchEnabled = true
        clipsToBounds = false

        // Apple Pencil Hover preview (supported on M2+ iPads; harmless no-op on others).
        let hover = UIHoverGestureRecognizer(target: self, action: #selector(handleHover(_:)))
        addGestureRecognizer(hover)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    // MARK: Reload from Rust

    func reloadStrokes() {
        guard let coordinator else { return }
        let ids = coordinator.ink.pageStrokeIDs(page: pageKey)
        let wanted = Set(ids)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        for (id, layer) in strokeLayers where !wanted.contains(id) {
            layer.removeFromSuperlayer()
            strokeLayers.removeValue(forKey: id)
        }
        for id in ids {
            guard let data = coordinator.ink.strokeData(id: id) else { continue }
            strokeLayers[id]?.removeFromSuperlayer()
            let layer = makeCommittedLayer(data)
            self.layer.addSublayer(layer)
            strokeLayers[id] = layer
        }
        CATransaction.commit()
    }

    func updateContentsScale(_ zoom: CGFloat) {
        let s = min(4.0, UIScreen.main.scale * max(zoom, 1.0))
        displayContentsScale = s
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        for l in strokeLayers.values { l.contentsScale = s }
        if let container = liveContainerLayer {
            for sub in container.sublayers ?? [] { sub.contentsScale = s }
        }
        predictedLayer?.contentsScale = s
        cursorLayer?.contentsScale = s
        CATransaction.commit()
    }

    func hideHoverCursor() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        cursorLayer?.isHidden = true
        CATransaction.commit()
    }

    /// Cleanly finishes or cancels an in-flight stroke/erase when the tool
    /// changes or document resets mid-gesture.
    func finishOrCancelActiveGesture() {
        guard activeTouch != nil || activeStrokeID != 0 else { return }
        if activeGestureTool == .pen && activeStrokeID != 0, let coordinator {
            if committedSampleCount > 0 {
                let zoom = scrollView?.zoomScale ?? 1.0
                let epsilon = Float(0.75 / max(zoom * UIScreen.main.scale, 1.0))
                coordinator.ink.finalizeStroke(id: activeStrokeID, epsilon: epsilon)
                if let data = coordinator.ink.strokeData(id: activeStrokeID) {
                    CATransaction.begin()
                    CATransaction.setDisableActions(true)
                    let layer = makeCommittedLayer(data)
                    self.layer.addSublayer(layer)
                    strokeLayers[activeStrokeID] = layer
                    CATransaction.commit()
                }
                coordinator.bump()
                coordinator.saveSoon()
            } else {
                coordinator.ink.cancelStroke(id: activeStrokeID)
            }
        }
        clearLiveState()
    }

    // MARK: Apple Pencil Hover

    @objc private func handleHover(_ gesture: UIHoverGestureRecognizer) {
        guard activeTouch == nil, let coordinator else {
            hideHoverCursor()
            return
        }
        switch gesture.state {
        case .began, .changed:
            let loc = gesture.location(in: self)
            switch coordinator.tool {
            case .pen:
                let r = max(1.5, CGFloat(coordinator.penWidth) * 0.5)
                showCursor(at: loc, radius: r, fillColor: UIColor(coordinator.inkColor).withAlphaComponent(0.35),
                           strokeColor: UIColor(coordinator.inkColor).withAlphaComponent(0.85), dashed: false)
            case .eraser:
                let r = eraserRadius()
                showCursor(at: loc, radius: r, fillColor: UIColor.systemGray.withAlphaComponent(0.14),
                           strokeColor: UIColor.label.withAlphaComponent(0.55), dashed: true)
            case .navigate:
                hideHoverCursor()
            }
        default:
            hideHoverCursor()
        }
    }

    private func showCursor(at center: CGPoint, radius: CGFloat, fillColor: UIColor, strokeColor: UIColor, dashed: Bool) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        let cl: CAShapeLayer
        if let existing = cursorLayer {
            cl = existing
        } else {
            cl = CAShapeLayer()
            cl.actions = Self.noActions
            cl.zPosition = 100
            layer.addSublayer(cl)
            cursorLayer = cl
        }
        let d = radius * 2
        let pad: CGFloat = 2
        cl.bounds = CGRect(x: 0, y: 0, width: d + pad * 2, height: d + pad * 2)
        cl.anchorPoint = CGPoint(x: 0.5, y: 0.5)
        cl.position = center
        cl.path = UIBezierPath(ovalIn: CGRect(x: pad, y: pad, width: d, height: d)).cgPath
        cl.fillColor = fillColor.cgColor
        cl.strokeColor = strokeColor.cgColor
        cl.lineWidth = max(0.75, 1.25 / max(scrollView?.zoomScale ?? 1.0, 0.5))
        cl.lineDashPattern = dashed ? [4, 3] : nil
        cl.contentsScale = displayContentsScale
        cl.isHidden = false
        CATransaction.commit()
    }

    // MARK: Touches

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) {
        // Select the first ACCEPTED touch (e.g. Apple Pencil) even if a palm
        // touch arrived in the exact same UIEvent!
        guard activeTouch == nil,
              let coordinator,
              coordinator.tool != .navigate,
              let touch = touches.first(where: { accepted($0) }) else { return }

        let loc = touch.preciseLocation(in: self)

        if coordinator.tool == .eraser {
            activeTouch = touch
            activeGestureTool = .eraser
            lastEraserPoint = loc
            eraserDidEraseInGesture = false
            lockPan()
            showEraserCursor(at: loc)
            eraseSegment(from: loc, to: loc)
            return
        }
        guard coordinator.tool == .pen else { return }

        hideHoverCursor()
        let color = UIColor(coordinator.inkColor)
        let opacity = Float(min(1.0, max(0.05, coordinator.penOpacity)))
        let startMs = UInt64(max(0, touch.timestamp * 1000))
        let id = coordinator.ink.beginStroke(
            page: pageKey,
            colorARGB: color.argbValue,
            baseWidth: Float(coordinator.penWidth),
            opacity: opacity,
            startTimeMs: startMs
        )
        guard id != 0 else { return }

        activeStrokeID = id
        activeTouch = touch
        activeGestureTool = .pen
        strokeStartTimestamp = touch.timestamp
        committedSampleCount = 0
        estimationMap.removeAll(keepingCapacity: true)
        lockPan()

        sendSamples([(touch, loc)], strokeID: id)

        liveOpaqueColor = color.withAlphaComponent(1.0)
        liveColorARGB = color.argbValue
        liveOpacity = opacity
        liveBaseWidth = CGFloat(coordinator.penWidth)
        liveSmoothedVelocity = 0
        liveSmoothedWidth = nil
        liveArcLength = 0
        liveLastTimestamp = touch.timestamp

        strokeStartPoint = loc
        rawStrokePoints = [loc]
        snapStillAnchor = loc
        isSnappedLine = false
        snappedLineEnd = loc
        snappedLinePressure = touchPressure(touch)
        snapTimer?.cancel()
        snapTimer = nil

        let startWidth = nextLiveWidth(for: touch, point: loc, isStart: true)
        liveLastPoint = loc
        liveLastWidth = startWidth

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        let container = CALayer()
        container.actions = Self.noActions
        container.opacity = opacity
        // Group opacity makes overlapping live capsules & predicted tail
        // composite cleanly with uniform alpha in highlighter mode!
        container.allowsGroupOpacity = opacity < 0.999
        container.zPosition = 10
        layer.addSublayer(container)
        liveContainerLayer = container

        let preview = makeLiveFillLayer()
        preview.isHidden = true
        preview.zPosition = 1
        container.addSublayer(preview)
        predictedLayer = preview

        startNewChunk(in: container)
        appendDotToActiveChunk(center: loc, width: startWidth)
        flushActiveChunkGeometry()
        CATransaction.commit()
    }

    override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent?) {
        guard let coordinator, let active = activeTouch, touches.contains(active) else { return }
        let loc = active.preciseLocation(in: self)

        if activeGestureTool == .eraser {
            var pts: [CGPoint] = []
            if let coalesced = event?.coalescedTouches(for: active) {
                pts = coalesced.map { $0.preciseLocation(in: self) }
            }
            if pts.last != loc { pts.append(loc) }
            var prev = lastEraserPoint ?? loc
            for p in pts {
                eraseSegment(from: prev, to: p)
                prev = p
            }
            lastEraserPoint = prev
            showEraserCursor(at: loc)
            return
        }

        guard activeGestureTool == .pen, activeStrokeID != 0, let container = liveContainerLayer else { return }

        // If already snapped into straight-line mode, smoothly track the
        // endpoint like a ruler (with gentle horizontal/vertical snapping).
        if isSnappedLine {
            snappedLineEnd = snappedEndpoint(from: strokeStartPoint, to: loc)
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            updateSnappedLineVisual()
            CATransaction.commit()
            return
        }

        // Commit coalesced sub-frame samples (+ the current sample if distinct).
        var samples: [(UITouch, CGPoint)] = []
        if let coalesced = event?.coalescedTouches(for: active) {
            samples = coalesced.map { ($0, $0.preciseLocation(in: self)) }
        }
        if samples.last?.1 != loc {
            samples.append((active, loc))
        }
        sendSamples(samples, strokeID: activeStrokeID)

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        for (sampleTouch, p) in samples {
            let prevPoint = liveLastPoint ?? p
            let prevWidth = liveLastWidth
            let w = nextLiveWidth(for: sampleTouch, point: p, isStart: false)
            if activeChunkSegmentCount >= Self.maxSegmentsPerChunk {
                flushActiveChunkGeometry()
                startNewChunk(in: container)
            }
            appendCapsuleToActiveChunk(from: prevPoint, w0: prevWidth, to: p, w1: w)
            activeChunkSegmentCount += 1
            liveLastPoint = p
            liveLastWidth = w
            if rawStrokePoints.count < 2000 {
                rawStrokePoints.append(p)
            }
        }
        flushActiveChunkGeometry()

        // Hold-to-snap timer: if the user holds the Pencil still for 0.45 s
        // at the end of a roughly straight stroke, snap into a straight line.
        if hypot(loc.x - snapStillAnchor.x, loc.y - snapStillAnchor.y) > 3.5 {
            snapStillAnchor = loc
            scheduleSnapTimer()
        } else if snapTimer == nil && rawStrokePoints.count >= 4 {
            scheduleSnapTimer()
        }

        // Predicted tail: hardware-predicted points ahead of the tip, rendered
        // with the exact same bowtie-free capsule path and zero animation lag.
        if let predicted = event?.predictedTouches(for: active), !predicted.isEmpty, let startPt = liveLastPoint {
            var points: [(CGPoint, CGFloat)] = [(startPt, liveLastWidth)]
            var vel = liveSmoothedVelocity
            var prevT = liveLastTimestamp
            var prevP = startPt
            for t in predicted {
                let p = t.preciseLocation(in: self)
                let dt = t.timestamp - prevT
                if dt > 0.0005 {
                    let dx = p.x - prevP.x
                    let dy = p.y - prevP.y
                    let rawV = (dx * dx + dy * dy).squareRoot() / CGFloat(dt)
                    vel = vel > 0 ? (0.45 * rawV + 0.55 * vel) : rawV
                }
                let w = widthFromPressureVelocity(pressure: CGFloat(touchPressure(t)), velocity: vel)
                points.append((p, w))
                prevT = t.timestamp
                prevP = p
            }
            updatePredictedLayer(path: capsuleChainPath(points: points))
        } else {
            predictedLayer?.isHidden = true
        }
        CATransaction.commit()
    }

    override func touchesEstimatedPropertiesUpdated(_ touches: Set<UITouch>) {
        guard let coordinator, activeStrokeID != 0, activeGestureTool == .pen else { return }
        for touch in touches {
            guard let key = touch.estimationUpdateIndex,
                  let sampleIdx = estimationMap[key] else { continue }
            let loc = touch.preciseLocation(in: self)
            let p = touchPressure(touch)
            coordinator.ink.updateStrokeSample(
                id: activeStrokeID,
                sampleIndex: sampleIdx,
                x: Float(loc.x),
                y: Float(loc.y),
                pressure: p
            )
            if touch.estimatedPropertiesExpectingUpdates.isEmpty {
                estimationMap.removeValue(forKey: key)
            }
        }
    }

    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent?) {
        guard let coordinator, let active = activeTouch, touches.contains(active) else { return }
        let wasPencil = active.type == .pencil

        if activeGestureTool == .eraser {
            let loc = active.preciseLocation(in: self)
            if let prev = lastEraserPoint {
                eraseSegment(from: prev, to: loc)
            }
            clearLiveState()
            if wasPencil { scrollView?.lastPencilEndTime = CACurrentMediaTime() }
            return
        }

        if activeGestureTool == .pen && activeStrokeID != 0 {
            snapTimer?.cancel()
            snapTimer = nil

            let finalStrokeID: UInt64
            if isSnappedLine {
                // Replace the raw live stroke with a clean straight line in Rust.
                coordinator.ink.cancelStroke(id: activeStrokeID)
                let startMs = UInt64(max(0, strokeStartTimestamp * 1000))
                let newID = coordinator.ink.beginStroke(
                    page: pageKey,
                    colorARGB: liveColorARGB,
                    baseWidth: Float(liveBaseWidth),
                    opacity: liveOpacity,
                    startTimeMs: startMs
                )
                if newID != 0 {
                    let p0 = strokeStartPoint
                    let p1 = snappedEndpoint(from: p0, to: active.preciseLocation(in: self))
                    let steps = max(2, min(40, Int((hypot(p1.x - p0.x, p1.y - p0.y) / 8.0).rounded(.up))))
                    var xs: [Float] = []
                    var ys: [Float] = []
                    var ps: [Float] = []
                    var ts: [UInt32] = []
                    xs.reserveCapacity(steps + 1)
                    ys.reserveCapacity(steps + 1)
                    ps.reserveCapacity(steps + 1)
                    ts.reserveCapacity(steps + 1)
                    for i in 0...steps {
                        let t = CGFloat(i) / CGFloat(steps)
                        xs.append(Float(p0.x + (p1.x - p0.x) * t))
                        ys.append(Float(p0.y + (p1.y - p0.y) * t))
                        ps.append(snappedLinePressure)
                        ts.append(UInt32(i * 12))
                    }
                    coordinator.ink.extendStroke(id: newID, xs: xs, ys: ys, pressures: ps, tMs: ts)
                    coordinator.ink.finalizeStroke(id: newID, epsilon: 0.25)
                }
                finalStrokeID = newID
            } else {
                var samples: [(UITouch, CGPoint)] = []
                if let coalesced = event?.coalescedTouches(for: active) {
                    samples = coalesced.map { ($0, $0.preciseLocation(in: self)) }
                }
                let loc = active.preciseLocation(in: self)
                if samples.last?.1 != loc { samples.append((active, loc)) }
                sendSamples(samples, strokeID: activeStrokeID)

                let zoom = scrollView?.zoomScale ?? 1.0
                let epsilon = Float(0.75 / max(zoom * UIScreen.main.scale, 1.0))
                coordinator.ink.finalizeStroke(id: activeStrokeID, epsilon: epsilon)
                finalStrokeID = activeStrokeID
            }

            let finalizedData = finalStrokeID != 0 ? coordinator.ink.strokeData(id: finalStrokeID) : nil

            // Atomic swap: remove live chunk layers + predicted tail and add
            // the committed smooth stroke layer in the exact same transaction.
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            if let data = finalizedData {
                let committed = makeCommittedLayer(data)
                self.layer.addSublayer(committed)
                strokeLayers[finalStrokeID] = committed
            }
            clearLiveStateInternal()
            CATransaction.commit()

            coordinator.bump()
            coordinator.saveSoon()
        } else {
            clearLiveState()
        }
        if wasPencil { scrollView?.lastPencilEndTime = CACurrentMediaTime() }
    }

    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent?) {
        guard let active = activeTouch, touches.contains(active) else { return }
        if activeGestureTool == .pen && activeStrokeID != 0 {
            coordinator?.ink.cancelStroke(id: activeStrokeID)
        }
        clearLiveState()
    }

    private func clearLiveState() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        clearLiveStateInternal()
        CATransaction.commit()
    }

    private func clearLiveStateInternal() {
        if panLocked {
            scrollView?.panGestureRecognizer.isEnabled = true
            panLocked = false
        }
        if scrollView?.activeInkCanvas === self {
            scrollView?.activeInkCanvas = nil
        }
        activeTouch = nil
        activeStrokeID = 0
        activeGestureTool = .navigate
        committedSampleCount = 0
        estimationMap.removeAll(keepingCapacity: true)

        liveContainerLayer?.removeFromSuperlayer()
        liveContainerLayer = nil
        activeChunkLayer = nil
        activeChunkPath = nil
        activeChunkSegmentCount = 0
        predictedLayer?.removeFromSuperlayer()
        predictedLayer = nil
        cursorLayer?.isHidden = true

        liveLastPoint = nil
        liveLastWidth = 0
        liveLastTimestamp = 0
        liveSmoothedVelocity = 0
        liveSmoothedWidth = nil
        liveArcLength = 0
        lastEraserPoint = nil
        eraserDidEraseInGesture = false
        snapTimer?.cancel()
        snapTimer = nil
        rawStrokePoints.removeAll(keepingCapacity: true)
        isSnappedLine = false
        snappedLineLayer?.removeFromSuperlayer()
        snappedLineLayer = nil
    }

    // MARK: Hold-to-Snap Straight Line

    private func scheduleSnapTimer() {
        snapTimer?.cancel()
        let work = DispatchWorkItem { [weak self] in
            self?.trySnapToStraightLine()
        }
        snapTimer = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.45, execute: work)
    }

    private func trySnapToStraightLine() {
        guard activeTouch != nil, activeGestureTool == .pen, !isSnappedLine,
              let container = liveContainerLayer,
              let endPt = rawStrokePoints.last else { return }
        let startPt = strokeStartPoint
        let dx = endPt.x - startPt.x
        let dy = endPt.y - startPt.y
        let length = hypot(dx, dy)
        guard length >= 24.0 else { return }

        // Ensure the drawn stroke was genuinely intended as a straight line:
        // every raw sample must lie reasonably close to start -> end.
        let maxAllowedDev = max(14.0, length * 0.14)
        for p in rawStrokePoints {
            let perp = abs((p.y - startPt.y) * dx - (p.x - startPt.x) * dy) / length
            if perp > maxAllowedDev { return }
        }

        isSnappedLine = true
        snappedLineEnd = snappedEndpoint(from: startPt, to: endPt)
        snappedLineWidth = max(liveBaseWidth * 0.6, liveSmoothedWidth ?? liveBaseWidth)
        if let active = activeTouch {
            snappedLinePressure = max(0.35, touchPressure(active))
        }

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        // Clear freehand live chunks and replace with the crisp straight line.
        for sub in container.sublayers ?? [] {
            sub.removeFromSuperlayer()
        }
        activeChunkLayer = nil
        activeChunkPath = nil
        predictedLayer = nil
        let lineLayer = makeLiveFillLayer()
        container.addSublayer(lineLayer)
        snappedLineLayer = lineLayer
        updateSnappedLineVisual()
        CATransaction.commit()
    }

    /// Gently snaps lines within ±3.5° of horizontal or vertical for crisp
    /// underlines, dividers, and axes.
    private func snappedEndpoint(from start: CGPoint, to rawEnd: CGPoint) -> CGPoint {
        let dx = rawEnd.x - start.x
        let dy = rawEnd.y - start.y
        let len = hypot(dx, dy)
        guard len > 12.0 else { return rawEnd }
        let angle = atan2(dy, dx)
        let threshold: CGFloat = 3.5 * .pi / 180.0
        // Check proximity to 0, ±π/2, ±π
        let multiples: [CGFloat] = [0, .pi / 2, -.pi / 2, .pi, -.pi]
        for target in multiples {
            if abs(angle - target) < threshold {
                return CGPoint(x: start.x + cos(target) * len, y: start.y + sin(target) * len)
            }
        }
        return rawEnd
    }

    private func updateSnappedLineVisual() {
        guard let layer = snappedLineLayer else { return }
        let path = CGMutablePath()
        Self.addCapsule(to: path, from: strokeStartPoint, w0: snappedLineWidth,
                        to: snappedLineEnd, w1: snappedLineWidth, includeStartCap: true)
        let rawBox = path.boundingBoxOfPath
        guard !rawBox.isNull, !rawBox.isEmpty else { return }
        let rect = rawBox.insetBy(dx: -2, dy: -2)
        var transform = CGAffineTransform(translationX: -rect.origin.x, y: -rect.origin.y)
        layer.path = path.copy(using: &transform)
        layer.bounds = CGRect(origin: .zero, size: rect.size)
        layer.anchorPoint = .zero
        layer.position = rect.origin
        layer.contentsScale = displayContentsScale
    }

    /// Temporarily stop the reader from pan-scrolling while ink is flowing.
    private func lockPan() {
        scrollView?.activeInkCanvas = self
        guard !panLocked else { return }
        scrollView?.panGestureRecognizer.isEnabled = false
        panLocked = true
    }

    // MARK: Live Chunked Vector Helpers

    private func makeLiveFillLayer() -> CAShapeLayer {
        let l = CAShapeLayer()
        l.actions = Self.noActions
        l.fillColor = liveOpaqueColor.cgColor
        l.strokeColor = nil
        l.contentsScale = displayContentsScale
        return l
    }

    private func startNewChunk(in container: CALayer) {
        let chunk = makeLiveFillLayer()
        container.addSublayer(chunk)
        activeChunkLayer = chunk
        activeChunkPath = CGMutablePath()
        activeChunkSegmentCount = 0
    }

    private func appendDotToActiveChunk(center: CGPoint, width: CGFloat) {
        guard let path = activeChunkPath else { return }
        let r = max(0.2, width * 0.5)
        path.addEllipse(in: CGRect(x: center.x - r, y: center.y - r, width: r * 2, height: r * 2))
    }

    /// Appends a bowtie-free tapered capsule connecting `(p0, w0)` to `(p1, w1)`
    /// plus a round join circle at `p1`. Using the segment's own perpendicular
    /// normal makes sharp corners and 180° hairpins completely artifact-free.
    private func appendCapsuleToActiveChunk(from p0: CGPoint, w0: CGFloat, to p1: CGPoint, w1: CGFloat) {
        guard let path = activeChunkPath else { return }
        Self.addCapsule(to: path, from: p0, w0: w0, to: p1, w1: w1, includeStartCap: false)
    }

    private static func addCapsule(to path: CGMutablePath, from p0: CGPoint, w0: CGFloat, to p1: CGPoint, w1: CGFloat, includeStartCap: Bool) {
        let r0 = max(0.2, w0 * 0.5)
        let r1 = max(0.2, w1 * 0.5)
        if includeStartCap {
            path.addEllipse(in: CGRect(x: p0.x - r0, y: p0.y - r0, width: r0 * 2, height: r0 * 2))
        }
        let dx = p1.x - p0.x
        let dy = p1.y - p0.y
        let d = (dx * dx + dy * dy).squareRoot()
        if d > 1e-4 {
            // Match addEllipse's winding so the nonzero fill keeps the
            // overlap between the segment and each round join solid.
            let nx = dy / d
            let ny = -dx / d
            path.move(to: CGPoint(x: p0.x + nx * r0, y: p0.y + ny * r0))
            path.addLine(to: CGPoint(x: p1.x + nx * r1, y: p1.y + ny * r1))
            path.addLine(to: CGPoint(x: p1.x - nx * r1, y: p1.y - ny * r1))
            path.addLine(to: CGPoint(x: p0.x - nx * r0, y: p0.y - ny * r0))
            path.closeSubpath()
        }
        path.addEllipse(in: CGRect(x: p1.x - r1, y: p1.y - r1, width: r1 * 2, height: r1 * 2))
    }

    private func flushActiveChunkGeometry() {
        guard let chunk = activeChunkLayer, let path = activeChunkPath else { return }
        let rawBox = path.boundingBoxOfPath
        guard !rawBox.isNull, !rawBox.isEmpty else { return }
        let rect = rawBox.insetBy(dx: -2, dy: -2)
        var transform = CGAffineTransform(translationX: -rect.origin.x, y: -rect.origin.y)
        chunk.path = path.copy(using: &transform)
        chunk.bounds = CGRect(origin: .zero, size: rect.size)
        chunk.anchorPoint = .zero
        chunk.position = rect.origin
        chunk.contentsScale = displayContentsScale
    }

    private func capsuleChainPath(points: [(CGPoint, CGFloat)]) -> CGPath {
        let path = CGMutablePath()
        let n = points.count
        guard n >= 2 else {
            if let (c, w) = points.first {
                let r = max(0.2, w * 0.5)
                path.addEllipse(in: CGRect(x: c.x - r, y: c.y - r, width: r * 2, height: r * 2))
            }
            return path
        }
        for i in 0..<(n - 1) {
            Self.addCapsule(to: path, from: points[i].0, w0: points[i].1, to: points[i + 1].0, w1: points[i + 1].1, includeStartCap: i == 0)
        }
        return path
    }

    private func updatePredictedLayer(path: CGPath) {
        guard let layer = predictedLayer else { return }
        let rawBox = path.boundingBoxOfPath
        guard !rawBox.isNull, !rawBox.isEmpty else {
            layer.isHidden = true
            return
        }
        let rect = rawBox.insetBy(dx: -2, dy: -2)
        var transform = CGAffineTransform(translationX: -rect.origin.x, y: -rect.origin.y)
        layer.path = path.copy(using: &transform)
        layer.bounds = CGRect(origin: .zero, size: rect.size)
        layer.anchorPoint = .zero
        layer.position = rect.origin
        layer.contentsScale = displayContentsScale
        layer.isHidden = false
    }

    // MARK: Touch Filtering & Width Model (Exact Parity with Rust Core)

    private func accepted(_ touch: UITouch) -> Bool {
        guard let coordinator else { return false }
        if touch.type == .pencil { return true }
        if coordinator.allowFingerDrawing && (touch.type == .direct || touch.type == .indirect) { return true }
        #if targetEnvironment(simulator)
        if touch.type == .mouse { return true }
        #endif
        return false
    }

    private func touchPressure(_ touch: UITouch) -> Float {
        var pressure: Float = 0.5
        if touch.maximumPossibleForce > 0, touch.force > 0 {
            pressure = Float(min(1.0, touch.force / touch.maximumPossibleForce))
        }
        // Tilt shading: a more tilted pencil lays down a wider, heavier
        // line (altitude is π/2 when held vertically, →0 when flat).
        if touch.type == .pencil {
            let flatness = min(1.0, max(0.0, (Float.pi / 2 - Float(touch.altitudeAngle)) / (Float.pi / 2)))
            pressure *= 1.0 + flatness * 0.35
        }
        return min(1.0, pressure)
    }

    /// Mirrors `rust-core/src/ink.rs::width_from_pressure_velocity` exactly so
    /// live strokes match finalized strokes with zero visible pop on pen-up.
    private func widthFromPressureVelocity(pressure: CGFloat, velocity: CGFloat) -> CGFloat {
        let speedFactor = 0.45 + 0.55 / (1.0 + velocity / 700.0)
        let p = min(1.0, max(0.0, pressure))
        let pressureFactor = 0.35 + 0.85 * pow(p, 0.7)
        let raw = liveBaseWidth * pressureFactor * speedFactor
        return max(0.35, min(liveBaseWidth * 1.7, max(liveBaseWidth * 0.2, raw)))
    }

    /// Low-pass-filtered live width with velocity sensitivity and arc-length
    /// start taper matching the Rust finaliser.
    private func nextLiveWidth(for touch: UITouch, point: CGPoint, isStart: Bool) -> CGFloat {
        if !isStart, let prev = liveLastPoint {
            let dx = point.x - prev.x
            let dy = point.y - prev.y
            let dist = (dx * dx + dy * dy).squareRoot()
            liveArcLength += dist
            let dt = touch.timestamp - liveLastTimestamp
            if dt > 0.0005 {
                let rawV = dist / CGFloat(dt)
                liveSmoothedVelocity = liveSmoothedVelocity > 0
                    ? (0.45 * rawV + 0.55 * liveSmoothedVelocity)
                    : rawV
            }
            liveLastTimestamp = touch.timestamp
        }
        let target = widthFromPressureVelocity(pressure: CGFloat(touchPressure(touch)), velocity: liveSmoothedVelocity)
        let smoothed = liveSmoothedWidth.map { $0 * 0.6 + target * 0.4 } ?? target
        liveSmoothedWidth = smoothed

        // Smoothstep arc-length pen-down taper matching Rust's `recompute_widths`.
        let taperLen = max(liveBaseWidth * 2.5, 6.0)
        let u = min(1.0, liveArcLength / taperLen)
        let smoothU = u * u * (3.0 - 2.0 * u)
        let ramp = 0.50 + 0.50 * smoothU
        return max(0.35, smoothed * ramp)
    }

    private func sendSamples(_ samples: [(UITouch, CGPoint)], strokeID: UInt64) {
        guard let coordinator, !samples.isEmpty else { return }
        reuseXs.removeAll(keepingCapacity: true)
        reuseYs.removeAll(keepingCapacity: true)
        reusePs.removeAll(keepingCapacity: true)
        reuseTs.removeAll(keepingCapacity: true)
        reuseXs.reserveCapacity(samples.count)
        reuseYs.reserveCapacity(samples.count)
        reusePs.reserveCapacity(samples.count)
        reuseTs.reserveCapacity(samples.count)
        for (touch, p) in samples {
            let idx = committedSampleCount
            committedSampleCount &+= 1
            if let estKey = touch.estimationUpdateIndex, !touch.estimatedPropertiesExpectingUpdates.isEmpty {
                estimationMap[estKey] = idx
            }
            reuseXs.append(Float(p.x))
            reuseYs.append(Float(p.y))
            reusePs.append(touchPressure(touch))
            reuseTs.append(UInt32(max(0, (touch.timestamp - strokeStartTimestamp) * 1000)))
        }
        coordinator.ink.extendStroke(id: strokeID, xs: reuseXs, ys: reuseYs, pressures: reusePs, tMs: reuseTs)
    }

    // MARK: Eraser

    private func eraserRadius() -> CGFloat {
        let base = coordinator?.penWidth ?? 3.0
        return CGFloat(max(12.0, min(36.0, base * 3.0)))
    }

    private func showEraserCursor(at point: CGPoint) {
        showCursor(at: point, radius: eraserRadius(),
                   fillColor: UIColor.systemGray.withAlphaComponent(0.18),
                   strokeColor: UIColor.label.withAlphaComponent(0.65),
                   dashed: false)
    }

    private func eraseSegment(from p0: CGPoint, to p1: CGPoint) {
        guard let coordinator else { return }
        let radius = Float(eraserRadius())
        let removed = coordinator.ink.eraseSegment(
            page: pageKey,
            x0: Float(p0.x), y0: Float(p0.y),
            x1: Float(p1.x), y1: Float(p1.y),
            radius: radius,
            mergeUndo: eraserDidEraseInGesture
        )
        guard removed > 0 else { return }
        eraserDidEraseInGesture = true
        let alive = Set(coordinator.ink.pageStrokeIDs(page: pageKey))
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        for (id, layer) in strokeLayers where !alive.contains(id) {
            layer.removeFromSuperlayer()
            strokeLayers.removeValue(forKey: id)
        }
        CATransaction.commit()
        coordinator.bump()
        coordinator.saveSoon()
    }

    // MARK: Committed Stroke Geometry

    private func makeCommittedLayer(_ data: RustStrokeData) -> CAShapeLayer {
        let layer = CAShapeLayer()
        layer.actions = Self.noActions
        // Use opaque fillColor + layer.opacity so overlapping round joins/caps
        // within a single semi-transparent highlighter stroke never double-blend.
        layer.fillColor = data.color.withAlphaComponent(1.0).cgColor
        layer.opacity = data.opacity
        layer.strokeColor = nil
        layer.contentsScale = displayContentsScale

        let path = Self.variableWidthPath(xs: data.xs, ys: data.ys, widths: data.widths)
        let pad = max(2.0, CGFloat(data.baseWidth) * 0.5 + 2.0)
        var rect = path.boundingBoxOfPath.insetBy(dx: -pad, dy: -pad)
        if rect.isNull || rect.isEmpty {
            rect = CGRect(origin: .zero, size: CGSize(width: 1, height: 1))
        }
        var transform = CGAffineTransform(translationX: -rect.origin.x, y: -rect.origin.y)
        layer.path = path.copy(using: &transform)
        layer.bounds = CGRect(origin: .zero, size: rect.size)
        layer.anchorPoint = .zero
        layer.position = rect.origin
        return layer
    }

    /// Filled-outline path for a variable-width stroke:
    /// 1. Deduplicates near-coincident consecutive samples.
    /// 2. Densifies with **centripetal Catmull-Rom** (α = 0.5), which never
    ///    overshoots or forms loops across unevenly spaced simplified points.
    /// 3. Splits smooth offset ribbons at sharp corners / hairpin turns
    ///    (angle > ~75°) with round join circles so letters like 'M', 'W', 'V',
    ///    'A', '1', 'Z' never pinch or twist into bowties.
    static func variableWidthPath(xs: [Float], ys: [Float], widths: [Float]) -> CGPath {
        let path = CGMutablePath()
        let rawCount = min(xs.count, min(ys.count, widths.count))
        guard rawCount > 0 else { return path }

        // Deduplicate near-identical consecutive samples.
        var cleanX: [Float] = []
        var cleanY: [Float] = []
        var cleanW: [Float] = []
        cleanX.reserveCapacity(rawCount)
        cleanY.reserveCapacity(rawCount)
        cleanW.reserveCapacity(rawCount)
        for i in 0..<rawCount {
            let x = xs[i], y = ys[i], w = max(0.35, widths[i])
            if let lx = cleanX.last, let ly = cleanY.last {
                let dx = x - lx, dy = y - ly
                if dx * dx + dy * dy < 0.0025 { // < 0.05 pt
                    cleanW[cleanW.count - 1] = max(cleanW[cleanW.count - 1], w)
                    continue
                }
            }
            cleanX.append(x)
            cleanY.append(y)
            cleanW.append(w)
        }

        let n = cleanX.count
        guard n > 0 else { return path }
        if n == 1 {
            let r = CGFloat(cleanW[0]) * 0.5
            let c = CGPoint(x: CGFloat(cleanX[0]), y: CGFloat(cleanY[0]))
            path.addEllipse(in: CGRect(x: c.x - r, y: c.y - r, width: 2 * r, height: 2 * r))
            return path
        }

        let dense = densifiedPoints(xs: cleanX, ys: cleanY, widths: cleanW)
        let dn = dense.count
        guard dn >= 2 else { return path }

        // Compute unit segment directions for each edge i -> i+1.
        var segDir: [CGPoint] = []
        segDir.reserveCapacity(dn - 1)
        for i in 0..<(dn - 1) {
            let dx = dense[i + 1].point.x - dense[i].point.x
            let dy = dense[i + 1].point.y - dense[i].point.y
            let len = (dx * dx + dy * dy).squareRoot()
            if len > 1e-5 {
                segDir.append(CGPoint(x: dx / len, y: dy / len))
            } else {
                segDir.append(segDir.last ?? CGPoint(x: 1, y: 0))
            }
        }

        // Partition into smooth runs separated by sharp corners (dot < 0.25, ~75°).
        var runStart = 0
        for i in 1..<(dn - 1) {
            let dPrev = segDir[i - 1]
            let dNext = segDir[i]
            let dot = dPrev.x * dNext.x + dPrev.y * dNext.y
            if dot < 0.25 {
                appendSmoothRibbon(to: path, dense: dense, segDir: segDir, range: runStart...i)
                // Round join circle at the sharp corner vertex.
                let r = dense[i].width * 0.5
                let c = dense[i].point
                path.addEllipse(in: CGRect(x: c.x - r, y: c.y - r, width: 2 * r, height: 2 * r))
                runStart = i
            }
        }
        appendSmoothRibbon(to: path, dense: dense, segDir: segDir, range: runStart...(dn - 1))

        // Round start and end caps.
        for entry in [dense[0], dense[dn - 1]] {
            let r = entry.width * 0.5
            let c = entry.point
            path.addEllipse(in: CGRect(x: c.x - r, y: c.y - r, width: 2 * r, height: 2 * r))
        }
        return path
    }

    private static func appendSmoothRibbon(
        to path: CGMutablePath,
        dense: [(point: CGPoint, width: CGFloat)],
        segDir: [CGPoint],
        range: ClosedRange<Int>
    ) {
        let lo = range.lowerBound
        let hi = range.upperBound
        let count = hi - lo + 1
        guard count >= 2 else { return }

        var left: [CGPoint] = []
        var right: [CGPoint] = []
        left.reserveCapacity(count)
        right.reserveCapacity(count)

        for i in lo...hi {
            let tx: CGFloat
            let ty: CGFloat
            if i == lo {
                tx = segDir[i].x
                ty = segDir[i].y
            } else if i == hi {
                tx = segDir[i - 1].x
                ty = segDir[i - 1].y
            } else {
                let ax = segDir[i - 1].x + segDir[i].x
                let ay = segDir[i - 1].y + segDir[i].y
                let alen = (ax * ax + ay * ay).squareRoot()
                if alen > 1e-5 {
                    tx = ax / alen
                    ty = ay / alen
                } else {
                    tx = segDir[i].x
                    ty = segDir[i].y
                }
            }
            // Wind the ribbon in the same direction as its caps and corner circles.
            let nx = ty
            let ny = -tx
            let hw = dense[i].width * 0.5
            let c = dense[i].point
            left.append(CGPoint(x: c.x + nx * hw, y: c.y + ny * hw))
            right.append(CGPoint(x: c.x - nx * hw, y: c.y - ny * hw))
        }

        path.move(to: left[0])
        if count > 2 {
            for i in 1..<(count - 1) {
                let mid = CGPoint(x: (left[i].x + left[i + 1].x) * 0.5, y: (left[i].y + left[i + 1].y) * 0.5)
                path.addQuadCurve(to: mid, control: left[i])
            }
        }
        path.addLine(to: left[count - 1])
        path.addLine(to: right[count - 1])
        if count > 2 {
            for i in stride(from: count - 2, through: 1, by: -1) {
                let mid = CGPoint(x: (right[i].x + right[i - 1].x) * 0.5, y: (right[i].y + right[i - 1].y) * 0.5)
                path.addQuadCurve(to: mid, control: right[i])
            }
        }
        path.addLine(to: right[0])
        path.closeSubpath()
    }

    /// Centripetal Catmull-Rom (α = 0.5) densification of a stroke polyline:
    /// inserts interpolated points at ≤2 pt spacing (widths lerped) without
    /// ever forming overshoot loops or cusps on unevenly spaced RDP segments.
    static func densifiedPoints(xs: [Float], ys: [Float], widths: [Float]) -> [(point: CGPoint, width: CGFloat)] {
        let n = min(xs.count, min(ys.count, widths.count))
        guard n >= 2 else { return [] }
        func pt(_ i: Int) -> CGPoint { CGPoint(x: CGFloat(xs[i]), y: CGFloat(ys[i])) }
        var out: [(CGPoint, CGFloat)] = []
        out.reserveCapacity(n * 2)
        func unitDir(_ a: CGPoint, _ b: CGPoint) -> CGPoint? {
            let dx = b.x - a.x, dy = b.y - a.y
            let d = hypot(dx, dy)
            return d > 1e-5 ? CGPoint(x: dx / d, y: dy / d) : nil
        }
        for i in 0..<(n - 1) {
            let p1 = pt(i)
            let p2 = pt(i + 1)
            let curDir = unitDir(p1, p2)
            // Reflect phantom endpoints at stroke ends AND at sharp corners
            // (angle > ~75°) so straight lines entering sharp corners (e.g.
            // 'L', 'M', 'W', boxes) never bulge or overshoot.
            var p0 = i > 0 ? pt(i - 1) : CGPoint(x: 2 * p1.x - p2.x, y: 2 * p1.y - p2.y)
            if i > 0, let cur = curDir, let prev = unitDir(pt(i - 1), p1),
               (prev.x * cur.x + prev.y * cur.y) < 0.25 {
                p0 = CGPoint(x: 2 * p1.x - p2.x, y: 2 * p1.y - p2.y)
            }
            var p3 = i + 2 < n ? pt(i + 2) : CGPoint(x: 2 * p2.x - p1.x, y: 2 * p2.y - p1.y)
            if i + 2 < n, let cur = curDir, let next = unitDir(p2, pt(i + 2)),
               (cur.x * next.x + cur.y * next.y) < 0.25 {
                p3 = CGPoint(x: 2 * p2.x - p1.x, y: 2 * p2.y - p1.y)
            }

            let dist = hypot(p2.x - p1.x, p2.y - p1.y)
            let steps = min(20, max(1, Int((dist / 2.0).rounded(.up))))
            let w1 = CGFloat(widths[i])
            let w2 = CGFloat(widths[i + 1])
            for s in 0..<steps {
                let u = CGFloat(s) / CGFloat(steps)
                let p = s == 0 ? p1 : centripetalCatmullRom(p0, p1, p2, p3, u: u)
                out.append((p, w1 + (w2 - w1) * u))
            }
        }
        out.append((pt(n - 1), CGFloat(widths[n - 1])))
        return out
    }

    /// Barry-Goldman centripetal Catmull-Rom evaluation (α = 0.5).
    private static func centripetalCatmullRom(
        _ p0: CGPoint, _ p1: CGPoint, _ p2: CGPoint, _ p3: CGPoint, u: CGFloat
    ) -> CGPoint {
        func knot(_ a: CGPoint, _ b: CGPoint) -> CGFloat {
            let d = hypot(b.x - a.x, b.y - a.y)
            return max(1e-4, d.squareRoot()) // d^0.5 (centripetal)
        }
        let t0: CGFloat = 0
        let t1 = t0 + knot(p0, p1)
        let t2 = t1 + knot(p1, p2)
        let t3 = t2 + knot(p2, p3)
        let t = t1 + u * (t2 - t1)

        func lerp(_ a: CGPoint, _ b: CGPoint, _ ta: CGFloat, _ tb: CGFloat) -> CGPoint {
            let denom = tb - ta
            guard abs(denom) > 1e-6 else { return a }
            let k = (t - ta) / denom
            return CGPoint(x: a.x + (b.x - a.x) * k, y: a.y + (b.y - a.y) * k)
        }

        let a1 = lerp(p0, p1, t0, t1)
        let a2 = lerp(p1, p2, t1, t2)
        let a3 = lerp(p2, p3, t2, t3)
        let b1 = lerp(a1, a2, t0, t2)
        let b2 = lerp(a2, a3, t1, t3)
        return lerp(b1, b2, t1, t2)
    }
}
