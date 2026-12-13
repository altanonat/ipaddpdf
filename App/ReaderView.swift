import PDFKit
import SwiftUI
import UIKit

// MARK: - ReaderView (SwiftUI wrapper)

struct ReaderView: UIViewRepresentable {
    /// Nil for a blank-only notebook (no underlying PDF file).
    let documentURL: URL?
    let coordinator: InkCoordinator

    final class Coordinator {
        var loadedURL: URL?
        var loadedSlots: [PageSlot] = []
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeUIView(context: Context) -> FastReaderScrollView {
        let view = FastReaderScrollView()
        view.coordinator = coordinator
        coordinator.readerView = view
        let doc = documentURL.flatMap { PDFDocument(url: $0) }
        view.setContent(pdfDocument: doc, slots: coordinator.slots)
        context.coordinator.loadedURL = documentURL
        context.coordinator.loadedSlots = coordinator.slots
        view.applyTool(coordinator.tool)
        return view
    }

    func updateUIView(_ uiView: FastReaderScrollView, context: Context) {
        uiView.coordinator = coordinator
        coordinator.readerView = uiView
        if context.coordinator.loadedURL != documentURL {
            context.coordinator.loadedURL = documentURL
            let doc = documentURL.flatMap { PDFDocument(url: $0) }
            uiView.setContent(pdfDocument: doc, slots: coordinator.slots)
            context.coordinator.loadedSlots = coordinator.slots
        } else if context.coordinator.loadedSlots != coordinator.slots {
            context.coordinator.loadedSlots = coordinator.slots
            uiView.applySlots(coordinator.slots)
        }
    }
}

// MARK: - FastReaderScrollView

/// A deliberately simple, fast PDF scroll view:
///
/// * Pages are rendered with PDFKit's `thumbnail(with:rotation:)` into
///   cached UIImages at the *current* zoom bucket — identical drawing
///   quality to `PDFView`, but only for pages on screen (plus a margin).
/// * During pinch-zoom the cached images are simply GPU-scaled (no work on
///   the main thread); on zoom-settle, visible pages re-render sharply on a
///   background serial queue.
/// * Page views are created lazily around the viewport and dropped when far
///   away, so memory stays bounded regardless of document length.
/// * Ink canvas coordinates are PDF *display points* (origin top-left), so
///   touch → Rust conversion is a division by nothing at all: `location(in:)`
///   already returns un-zoomed page points.
final class FastReaderScrollView: UIScrollView {
    weak var coordinator: InkCoordinator?

    private(set) var slots: [PageSlot] = []
    private var pdfPages: [PDFPage] = []
    private var pageSizes: [CGSize] = []     // displayed size per slot
    private var pageOffsets: [CGFloat] = []  // y origin of each page in content coords
    private var maxPageWidth: CGFloat = 0

    let contentView = UIView()
    private var pageViews: [Int: PageView] = [:]
    private var imageCache = NSCache<NSNumber, UIImage>()
    private let renderQueue = DispatchQueue(label: "prink.render", qos: .userInitiated)

    private var needsFit = true
    private var lastBoundsSize: CGSize = .zero
    private var lastVisibleRange: Range<Int>?
    private var documentRef: PDFDocument?

    private let topMargin: CGFloat = 24
    private let spacing: CGFloat = 24
    private let sideMargin: CGFloat = 24

    override init(frame: CGRect) {
        super.init(frame: frame)
        delegate = self
        // We arbitrate touches by type (see shouldReceive below): the pan
        // gesture only ever receives finger/mouse touches, so a pencil
        // touch can never start scrolling instead of drawing.
        panGestureRecognizer.delegate = self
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
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    // MARK: Document

    func setContent(pdfDocument doc: PDFDocument?, slots newSlots: [PageSlot]) {
        for pv in pageViews.values { pv.removeFromSuperview() }
        pageViews.removeAll()
        lastVisibleRange = nil
        pdfPages = []
        pageSizes = []
        pageOffsets = []
        slots = newSlots
        documentRef = doc
        if let doc {
            pdfPages = (0..<doc.pageCount).compactMap { doc.page(at: $0) }
        }
        guard !slots.isEmpty else {
            contentView.frame = .zero
            contentSize = .zero
            return
        }
        computePageSizes()
        needsFit = true
        relayoutContent()
        if bounds.width > 0 { fitWidth(animated: false) }
        updateVisiblePages(forceRender: true)
    }

    /// Slot list changed (blank page inserted/deleted): rebuild layout and
    /// page views, keeping the reader on the same page at the same zoom.
    func applySlots(_ newSlots: [PageSlot]) {
        let anchorIndex = min(currentPageIndex ?? 0, max(0, newSlots.count - 1))
        let anchorZoom = zoomScale
        for pv in pageViews.values { pv.removeFromSuperview() }
        pageViews.removeAll()
        lastVisibleRange = nil
        slots = newSlots
        guard !slots.isEmpty else {
            contentView.frame = .zero
            contentSize = .zero
            return
        }
        computePageSizes()
        relayoutContent()
        if anchorZoom > 0 { setZoomScale(anchorZoom, animated: false) }
        if pageOffsets.indices.contains(anchorIndex) {
            let y = max(0, pageOffsets[anchorIndex] * anchorZoom - 12)
            setContentOffset(CGPoint(x: contentOffset.x, y: y), animated: false)
        }
        updateVisiblePages(forceRender: true)
    }

    private func computePageSizes() {
        pageSizes = slots.map { slot in
            switch slot {
            case .pdf(let index):
                return pdfPages.indices.contains(index)
                    ? pdfPages[index].bounds(for: .cropBox).size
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
        // Pencil and finger are handled simultaneously, by touch type:
        // the scroll view's pan gesture always stays enabled so a finger
        // can scroll at any time, and every ink canvas always receives
        // touches so the pencil can draw/erase (per the selected tool).
        // While an actual ink stroke is in flight the canvas temporarily
        // disables the pan recogniser (see InkCanvasView) so the page
        // doesn't scroll out from under the pen; finger drawing (when
        // enabled in Settings) locks it the same way.
        panGestureRecognizer.isEnabled = true
        for pv in pageViews.values {
            pv.inkCanvas.isUserInteractionEnabled = true
        }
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

    // MARK: Layout

    override func layoutSubviews() {
        super.layoutSubviews()
        if bounds.size != lastBoundsSize {
            let hadSize = lastBoundsSize != .zero
            lastBoundsSize = bounds.size
            if !slots.isEmpty {
                relayoutContent()
                if needsFit {
                    fitWidth(animated: false)
                } else if hadSize {
                    // Keep the user's zoom; just refresh what's on screen.
                    updateVisiblePages(forceRender: false)
                }
            }
        }
    }

    private func relayoutContent() {
        guard !slots.isEmpty else { return }
        pageOffsets.removeAll(keepingCapacity: true)
        var y = topMargin
        for i in slots.indices {
            pageOffsets.append(y)
            y += pageSizes[i].height + spacing
        }
        let totalHeight = y - spacing + topMargin
        let width = maxPageWidth + sideMargin * 2
        contentView.frame = CGRect(x: 0, y: 0, width: width, height: totalHeight)
        contentSize = CGSize(width: width, height: totalHeight)
        for (i, pv) in pageViews {
            pv.frame = frame(forPage: i)
        }
    }

    private func frame(forPage i: Int) -> CGRect {
        let size = pageSizes[i]
        let x = sideMargin + (maxPageWidth - size.width) / 2
        return CGRect(x: x, y: pageOffsets[i], width: size.width, height: size.height)
    }

    private func fitWidth(animated: Bool) {
        guard bounds.width > 0, let first = pageSizes.first else { return }
        let target = (bounds.width - sideMargin * 2) / first.width
        let clamped = min(max(target, minimumZoomScale), maximumZoomScale)
        needsFit = false
        setZoomScale(clamped, animated: animated)
    }

    // MARK: Visible pages

    private func visibleContentRect() -> CGRect {
        convert(bounds, to: contentView)
    }

    private func pageIndex(atY y: CGFloat) -> Int {
        var lo = 0
        var hi = slots.count - 1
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
        guard !slots.isEmpty, bounds.height > 0 else { return nil }
        var rect = visibleContentRect()
        rect.origin.y -= rect.height * expansionScreens
        rect.size.height *= 1 + expansionScreens * 2
        let start = max(0, pageIndex(atY: rect.minY) - 1)
        let end = min(slots.count, pageIndex(atY: rect.maxY) + 2)
        guard end > start else { return nil }
        return start..<end
    }

    private var scaleBucket: Int {
        Int((zoomScale * UIScreen.main.scale * 10).rounded())
    }

    private func updateVisiblePages(forceRender: Bool) {
        guard !slots.isEmpty, bounds.width > 0 else { return }
        guard let range = visibleRange(expansionScreens: 1.2) else { return }
        if !forceRender, let last = lastVisibleRange, last == range { return }
        lastVisibleRange = range

        // Drop page views that are far off screen (bounded memory).
        let keepLo = max(0, range.lowerBound - 3)
        let keepHi = min(slots.count, range.upperBound + 3)
        for idx in Array(pageViews.keys) where idx < keepLo || idx >= keepHi {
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
        // Render at the current zoom (times screen scale), capped to a
        // 4096 px longest edge to bound memory on huge pages.
        var renderScale = max(zoomScale * UIScreen.main.scale, 1.0)
        let maxDim: CGFloat = 4096
        let longest = max(sizePt.width, sizePt.height) * renderScale
        if longest > maxDim { renderScale *= maxDim / longest }
        let target = CGSize(width: max(1, (sizePt.width * renderScale).rounded()),
                            height: max(1, (sizePt.height * renderScale).rounded()))
        renderQueue.async { [weak self] in
            let image = page.thumbnail(of: target, for: .cropBox)
            self?.imageCache.setObject(image, forKey: key, cost: Int(target.width * target.height * 4))
            DispatchQueue.main.async { [weak self] in
                guard let self, let current = self.pageViews[idx], current === pv,
                      current.requestedBucket == bucket else { return }
                current.imageView.image = image
                current.renderedBucket = bucket
            }
        }
    }
}

extension FastReaderScrollView: UIScrollViewDelegate, UIGestureRecognizerDelegate {
    /// Pencil touches never reach the pan recogniser — they belong to the
    /// ink canvas. Finger (and mouse) touches pan scroll as usual, so
    /// scrolling and writing work simultaneously, decided by touch type.
    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
        if gestureRecognizer === panGestureRecognizer {
            return touch.type != .pencil
        }
        return true
    }

    func viewForZooming(in scrollView: UIScrollView) -> UIView? { contentView }

    func scrollViewDidScroll(_ scrollView: UIScrollView) {
        updateVisiblePages(forceRender: false)
    }

    func scrollViewDidEndZooming(_ scrollView: UIScrollView, with view: UIView?, atScale scale: CGFloat) {
        updateVisiblePages(forceRender: true)
        for pv in pageViews.values { pv.updateInkScale(scale) }
    }
}

// MARK: - PageView

final class PageView: UIView {
    let pageIndex: Int
    let pageSize: CGSize
    let imageView = UIImageView()
    let inkCanvas: InkCanvasView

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
            let drawing = TemplateRenderer.drawing(style: blankStyle, size: pageSize)
            let strokeLayer = CAShapeLayer()
            strokeLayer.frame = bounds
            strokeLayer.path = drawing.stroke
            strokeLayer.strokeColor = TemplateRenderer.lineColor.cgColor
            strokeLayer.lineWidth = 0.75
            strokeLayer.fillColor = nil
            strokeLayer.contentsScale = UIScreen.main.scale
            layer.addSublayer(strokeLayer)
            let fillLayer = CAShapeLayer()
            fillLayer.frame = bounds
            fillLayer.path = drawing.fill
            fillLayer.fillColor = TemplateRenderer.lineColor.cgColor
            fillLayer.strokeColor = nil
            fillLayer.contentsScale = UIScreen.main.scale
            layer.addSublayer(fillLayer)
        }

        addSubview(inkCanvas)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func reloadStrokes() { inkCanvas.reloadStrokes() }
    func updateInkScale(_ zoom: CGFloat) { inkCanvas.updateContentsScale(zoom) }
}

// MARK: - InkCanvasView

/// Pencil canvas for one page. All committed geometry lives in the Rust
/// core; this view only streams touch batches into it and renders the
/// resulting polylines as shape layers.
///
/// Low-latency drawing strategy (standard for ink apps):
/// * coalesced touches are committed to Rust immediately and appended to
///   the live layer as a simple stroked path (no per-point work on main);
/// * predicted touches are smoothed by Rust (`prink_smooth_preview`) and
///   shown on a cheap preview layer that tracks ahead of the committed
///   stroke — they are discarded, never stored;
/// * on pen-up the stroke is finalised in Rust (Chaikin + RDP simplify +
///   variable widths) and replaced by a single filled-outline shape layer.
final class InkCanvasView: UIView {
    weak var coordinator: InkCoordinator?
    /// Rust ink key for this page slot (PDF index or stable blank key).
    var pageKey: UInt32 = 0

    private var strokeLayers: [UInt64: CAShapeLayer] = [:]
    private var predictedLayer: CAShapeLayer?

    /// One incrementally-drawn piece of the live stroke. Live ink is
    /// painted in `draw(_:)` into only the dirty rect of each new segment —
    /// no whole-path copies and no full-page layer re-rasterisation per
    /// touch event, which is where the previous live layer lost frames.
    private enum LiveSegment {
        case dot(center: CGPoint, width: CGFloat)
        /// Filled trapezoid between successive ribbon edge points
        /// ([left0, right0, right1, left1]) — adjacent segments share an
        /// edge, so width changes interpolate smoothly with no beading.
        case ribbon(points: [CGPoint])

        var bounds: CGRect {
            switch self {
            case .dot(let center, let width):
                return CGRect(x: center.x - width / 2, y: center.y - width / 2, width: width, height: width)
            case .ribbon(let points):
                var rect = CGRect.null
                for p in points { rect = rect.union(CGRect(x: p.x, y: p.y, width: 0, height: 0)) }
                return rect
            }
        }
    }

    private var liveSegments: [LiveSegment] = []
    private var liveColor: UIColor = .red
    private var liveBaseWidth: CGFloat = 3

    private var activeTouch: UITouch?
    private var activeStrokeID: UInt64 = 0
    private var strokeStartTimestamp: TimeInterval = 0
    private var lastCommittedPoint: CGPoint = .zero
    private var displayContentsScale: CGFloat = UIScreen.main.scale
    /// Ribbon state for incremental live rendering.
    private var ribbonLastPoint: CGPoint?
    private var ribbonLastLeft: CGPoint?
    private var ribbonLastRight: CGPoint?
    private var ribbonLastWidth: CGFloat = 0
    private var smoothedLiveWidth: CGFloat?
    private var liveSampleCount = 0
    /// Reused FFI send buffers (no per-event allocations on the hot path).
    private var reuseXs: [Float] = []
    private var reuseYs: [Float] = []
    private var reusePs: [Float] = []
    private var reuseTs: [UInt32] = []
    /// True while this canvas has temporarily disabled the reader's pan
    /// recogniser for the duration of an ink stroke.
    private var panLocked = false

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .clear
        isMultipleTouchEnabled = false
        layer.contentsScale = displayContentsScale
        // Strokes must not be clipped by the canvas' own bounds rounding.
        clipsToBounds = false
        // Double-tap (Pencil 2) toggles pen/eraser — see delegate below.
        let pencilInteraction = UIPencilInteraction()
        pencilInteraction.delegate = self
        addInteraction(pencilInteraction)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    // MARK: Reload from Rust

    func reloadStrokes() {
        guard let coordinator else { return }
        let ids = coordinator.ink.pageStrokeIDs(page: pageKey)
        let wanted = Set(ids)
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
    }

    func updateContentsScale(_ zoom: CGFloat) {
        let s = min(4.0, UIScreen.main.scale * max(zoom, 1.0))
        displayContentsScale = s
        layer.contentsScale = s
        for l in strokeLayers.values { l.contentsScale = s }
        predictedLayer?.contentsScale = s
        if !liveSegments.isEmpty { setNeedsDisplay() }
    }

    /// Paints only the live segments intersecting the dirty rect. Each new
    /// touch batch invalidates just its own bounding box, so the cost per
    /// event is O(new ink), not O(whole stroke / whole page).
    override func draw(_ rect: CGRect) {
        guard let context = UIGraphicsGetCurrentContext(), !liveSegments.isEmpty else { return }
        context.setLineCap(.round)
        context.setLineJoin(.round)
        for segment in liveSegments where segment.bounds.intersects(rect) {
            switch segment {
            case .dot(let center, let width):
                context.setFillColor(liveColor.cgColor)
                let r = width / 2
                context.fillEllipse(in: CGRect(x: center.x - r, y: center.y - r, width: width, height: width))
            case .ribbon(let points):
                guard points.count == 4 else { return }
                let path = CGMutablePath()
                path.move(to: points[0])
                path.addLine(to: points[1])
                path.addLine(to: points[2])
                path.addLine(to: points[3])
                path.closeSubpath()
                context.addPath(path)
                context.setFillColor(liveColor.cgColor)
                context.fillPath()
            }
        }
    }

    // MARK: Touches

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) {
        guard let touch = touches.first, accepted(touch), activeTouch == nil,
              let coordinator else { return }
        let loc = touch.location(in: self)

        if coordinator.tool == .eraser {
            activeTouch = touch
            lockPan()
            erase(at: loc)
            return
        }
        guard coordinator.tool == .pen else { return }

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
        strokeStartTimestamp = touch.timestamp
        lastCommittedPoint = loc
        lockPan()

        sendSamples([(touch, loc)], strokeID: id)

        liveColor = color.withAlphaComponent(CGFloat(coordinator.penOpacity) * 0.92)
        liveBaseWidth = CGFloat(coordinator.penWidth)
        smoothedLiveWidth = nil
        liveSampleCount = 0
        let startWidth = nextLiveWidth(for: touch)
        liveSegments = [.dot(center: loc, width: startWidth)]
        ribbonLastPoint = loc
        ribbonLastLeft = nil
        ribbonLastRight = nil
        ribbonLastWidth = startWidth
        setNeedsDisplay(liveSegments[0].bounds.insetBy(dx: -2, dy: -2))

        let preview = makeStrokeLayer(color: color.withAlphaComponent(CGFloat(coordinator.penOpacity) * 0.45), lineWidth: CGFloat(coordinator.penWidth))
        preview.fillColor = preview.strokeColor
        preview.strokeColor = nil
        preview.isHidden = true
        layer.addSublayer(preview)
        predictedLayer = preview
    }

    override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent?) {
        guard let coordinator, let active = activeTouch, touches.contains(active) else { return }
        let touch = active
        let loc = touch.location(in: self)

        if coordinator.tool == .eraser {
            erase(at: loc)
            return
        }
        guard coordinator.tool == .pen, activeStrokeID != 0 else { return }

        // Commit coalesced samples (+ the current one).
        var samples: [(UITouch, CGPoint)] = []
        if let coalesced = event?.coalescedTouches(for: touch) {
            samples = coalesced.map { ($0, $0.location(in: self)) }
        }
        if samples.last?.1 != loc {
            samples.append((touch, loc))
        }
        sendSamples(samples, strokeID: activeStrokeID)
        // Ribbon segments, appended incrementally and painted via
        // dirty-rect draws (see draw(_:)). Width is low-pass filtered so
        // pressure noise at 240 Hz doesn't make the edge lumpy, and each
        // trapezoid interpolates width between its two endpoints.
        var dirty: CGRect = .null
        for (sampleTouch, p) in samples {
            let w = nextLiveWidth(for: sampleTouch)
            if let last = ribbonLastPoint {
                let dx = p.x - last.x
                let dy = p.y - last.y
                let len = (dx * dx + dy * dy).squareRoot()
                if len > 1e-4 {
                    let nx = -dy / len
                    let ny = dx / len
                    let leftLast = ribbonLastLeft ?? CGPoint(x: last.x + nx * ribbonLastWidth / 2, y: last.y + ny * ribbonLastWidth / 2)
                    let rightLast = ribbonLastRight ?? CGPoint(x: last.x - nx * ribbonLastWidth / 2, y: last.y - ny * ribbonLastWidth / 2)
                    let leftP = CGPoint(x: p.x + nx * w / 2, y: p.y + ny * w / 2)
                    let rightP = CGPoint(x: p.x - nx * w / 2, y: p.y - ny * w / 2)
                    let segment = LiveSegment.ribbon(points: [leftLast, rightLast, rightP, leftP])
                    liveSegments.append(segment)
                    dirty = dirty.union(segment.bounds)
                    ribbonLastLeft = leftP
                    ribbonLastRight = rightP
                }
            } else {
                let segment = LiveSegment.dot(center: p, width: w)
                liveSegments.append(segment)
                dirty = dirty.union(segment.bounds)
            }
            ribbonLastPoint = p
            ribbonLastWidth = w
            lastCommittedPoint = p
        }
        if !dirty.isNull {
            setNeedsDisplay(dirty.insetBy(dx: -2, dy: -2))
        }

        // Preview the predicted tail. Raw predicted points are the most
        // responsive option — hardware prediction is already smooth, and
        // smoothing the tail only adds visible lag at direction changes.
        // The preview layer is framed to the tail's tiny bounding box, so
        // re-rasterising it each event is cheap.
        if let predicted = event?.predictedTouches(for: touch), !predicted.isEmpty {
            var points: [(CGPoint, CGFloat)] = [(lastCommittedPoint, smoothedLiveWidth ?? pressureWidth(for: touch))]
            for t in predicted {
                points.append((t.location(in: self), pressureWidth(for: t)))
            }
            updatePredictedLayer(path: ribbonPath(points: points))
        } else {
            predictedLayer?.isHidden = true
        }
    }

    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent?) {
        guard let coordinator, let active = activeTouch, touches.contains(active) else { return }
        if coordinator.tool == .pen && activeStrokeID != 0 {
            var samples: [(UITouch, CGPoint)] = []
            if let coalesced = event?.coalescedTouches(for: active) {
                samples = coalesced.map { ($0, $0.location(in: self)) }
            }
            let loc = active.location(in: self)
            if samples.last?.1 != loc { samples.append((active, loc)) }
            sendSamples(samples, strokeID: activeStrokeID)

            let zoom = coordinator.readerView?.zoomScale ?? 1.0
            let epsilon = Float(0.8 / max(zoom * UIScreen.main.scale, 1.0))
            coordinator.ink.finalizeStroke(id: activeStrokeID, epsilon: epsilon)

            predictedLayer?.removeFromSuperlayer()
            if let data = coordinator.ink.strokeData(id: activeStrokeID) {
                let layer = makeCommittedLayer(data)
                self.layer.addSublayer(layer)
                strokeLayers[activeStrokeID] = layer
            }
            coordinator.bump()
            coordinator.saveSoon()
        }
        clearLiveState()
    }

    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent?) {
        guard let active = activeTouch, touches.contains(active) else { return }
        if activeStrokeID != 0 {
            coordinator?.ink.cancelStroke(id: activeStrokeID)
        }
        predictedLayer?.removeFromSuperlayer()
        clearLiveState()
    }

    private func clearLiveState() {
        if panLocked {
            coordinator?.readerView?.panGestureRecognizer.isEnabled = true
            panLocked = false
        }
        activeTouch = nil
        activeStrokeID = 0
        predictedLayer = nil
        if !liveSegments.isEmpty {
            var rect: CGRect = .null
            for segment in liveSegments { rect = rect.union(segment.bounds) }
            liveSegments.removeAll()
            if !rect.isNull { setNeedsDisplay(rect.insetBy(dx: -2, dy: -2)) }
        }
        ribbonLastPoint = nil
        ribbonLastLeft = nil
        ribbonLastRight = nil
        ribbonLastWidth = 0
        smoothedLiveWidth = nil
        liveSampleCount = 0
    }

    /// Temporarily stop the reader from pan-scrolling while ink is flowing.
    /// Finger touches that are *not* drawing never lock the pan, so finger
    /// scrolling works even in Pen mode.
    private func lockPan() {
        guard !panLocked else { return }
        coordinator?.readerView?.panGestureRecognizer.isEnabled = false
        panLocked = true
    }

    // MARK: Helpers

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

    /// Instantaneous width from pressure (mirrors the Rust final width
    /// model closely enough that pen-up doesn't visibly change the stroke).
    private func pressureWidth(for touch: UITouch) -> CGFloat {
        let p = CGFloat(touchPressure(touch))
        let w = liveBaseWidth * (0.35 + 0.85 * pow(p, 0.7))
        return min(liveBaseWidth * 1.7, max(liveBaseWidth * 0.2, w))
    }

    /// Low-pass-filtered live width with a short pen-down taper. Raw
    /// 240 Hz pressure noise otherwise makes the ribbon edge lumpy.
    private func nextLiveWidth(for touch: UITouch) -> CGFloat {
        let target = pressureWidth(for: touch)
        let smoothed = smoothedLiveWidth.map { $0 * 0.65 + target * 0.35 } ?? target
        smoothedLiveWidth = smoothed
        let ramp = min(1.0, 0.45 + CGFloat(liveSampleCount) * 0.16)
        liveSampleCount += 1
        return smoothed * ramp
    }

    /// Filled ribbon path through points with per-point widths (used for
    /// the predicted tail preview).
    private func ribbonPath(points: [(CGPoint, CGFloat)]) -> CGPath {
        let path = CGMutablePath()
        let n = points.count
        guard n >= 2 else {
            if let (center, width) = points.first {
                let r = width / 2
                path.addEllipse(in: CGRect(x: center.x - r, y: center.y - r, width: width, height: width))
            }
            return path
        }
        var left: [CGPoint] = []
        var right: [CGPoint] = []
        left.reserveCapacity(n)
        right.reserveCapacity(n)
        for i in 0..<n {
            let prev = i > 0 ? points[i - 1].0 : points[i].0
            let next = i < n - 1 ? points[i + 1].0 : points[i].0
            var dx = next.x - prev.x
            var dy = next.y - prev.y
            let len = (dx * dx + dy * dy).squareRoot()
            if len > 0 {
                dx /= len
                dy /= len
            }
            let nx = len > 0 ? -dy : 0.0
            let ny = len > 0 ? dx : 1.0
            let hw = points[i].1 / 2
            let c = points[i].0
            left.append(CGPoint(x: c.x + nx * hw, y: c.y + ny * hw))
            right.append(CGPoint(x: c.x - nx * hw, y: c.y - ny * hw))
        }
        path.move(to: left[0])
        for p in left.dropFirst() { path.addLine(to: p) }
        for p in right.reversed() { path.addLine(to: p) }
        path.closeSubpath()
        return path
    }

    /// Frames the predicted-preview layer to just the predicted tail's
    /// bounding box (translated path), so updating it per event only
    /// re-rasterises a few square millimetres instead of the whole page.
    private func updatePredictedLayer(path: CGPath) {
        guard let layer = predictedLayer else { return }
        let pad = layer.lineWidth * 0.75 + 2
        var rect = path.boundingBox.insetBy(dx: -pad, dy: -pad)
        rect = rect.intersection(bounds)
        if rect.isNull || rect.isEmpty {
            layer.isHidden = true
            return
        }
        let transform = CGAffineTransform(translationX: -rect.origin.x, y: -rect.origin.y)
        let shifted = CGMutablePath()
        shifted.addPath(path, transform: transform)
        layer.path = shifted
        layer.bounds = CGRect(origin: .zero, size: rect.size)
        layer.anchorPoint = CGPoint(x: 0, y: 0)
        layer.position = rect.origin
        layer.contentsScale = displayContentsScale
        layer.isHidden = false
    }

    private func sendSamples(_ samples: [(UITouch, CGPoint)], strokeID: UInt64) {
        guard let coordinator, !samples.isEmpty else { return }
        // Reused buffers: no heap allocations on the touch hot path.
        reuseXs.removeAll(keepingCapacity: true)
        reuseYs.removeAll(keepingCapacity: true)
        reusePs.removeAll(keepingCapacity: true)
        reuseTs.removeAll(keepingCapacity: true)
        reuseXs.reserveCapacity(samples.count)
        reuseYs.reserveCapacity(samples.count)
        reusePs.reserveCapacity(samples.count)
        reuseTs.reserveCapacity(samples.count)
        for (touch, p) in samples {
            reuseXs.append(Float(p.x))
            reuseYs.append(Float(p.y))
            reusePs.append(touchPressure(touch))
            reuseTs.append(UInt32(max(0, (touch.timestamp - strokeStartTimestamp) * 1000)))
        }
        coordinator.ink.extendStroke(id: strokeID, xs: reuseXs, ys: reuseYs, pressures: reusePs, tMs: reuseTs)
    }

    private func erase(at point: CGPoint) {
        guard let coordinator else { return }
        let radius = Float(max(14.0, coordinator.penWidth * 3))
        let removed = coordinator.ink.eraseAt(page: pageKey, x: Float(point.x), y: Float(point.y), radius: radius)
        guard removed > 0 else { return }
        // Drop layers for strokes that no longer exist (cheap page scan).
        let alive = Set(coordinator.ink.pageStrokeIDs(page: pageKey))
        for (id, layer) in strokeLayers where !alive.contains(id) {
            layer.removeFromSuperlayer()
            strokeLayers.removeValue(forKey: id)
        }
        coordinator.bump()
        coordinator.saveSoon()
    }

    private func makeStrokeLayer(color: UIColor, lineWidth: CGFloat) -> CAShapeLayer {
        let layer = CAShapeLayer()
        layer.bounds = bounds
        layer.anchorPoint = CGPoint(x: 0, y: 0)
        layer.position = .zero
        layer.fillColor = nil
        layer.strokeColor = color.cgColor
        layer.lineWidth = lineWidth
        layer.lineCap = .round
        layer.lineJoin = .round
        layer.contentsScale = displayContentsScale
        return layer
    }

    private func makeCommittedLayer(_ data: RustStrokeData) -> CAShapeLayer {
        let layer = CAShapeLayer()
        layer.fillColor = data.color.withAlphaComponent(CGFloat(data.opacity)).cgColor
        layer.strokeColor = nil
        layer.contentsScale = displayContentsScale

        let path = Self.variableWidthPath(xs: data.xs, ys: data.ys, widths: data.widths)
        let pad = CGFloat(data.baseWidth) * 0.75 + 2
        var rect = path.boundingBox.insetBy(dx: -pad, dy: -pad)
        rect = rect.intersection(CGRect(origin: .zero, size: bounds.size))
        if rect.isNull || rect.isEmpty {
            rect = CGRect(origin: .zero, size: bounds.size)
        }
        // Anchor at top-left so the layer's frame maps 1:1 onto page coords;
        // the path is translated by -rect.origin to match.
        let transform = CGAffineTransform(translationX: -rect.origin.x, y: -rect.origin.y)
        let shifted = CGMutablePath()
        shifted.addPath(path, transform: transform)
        layer.path = shifted
        layer.bounds = CGRect(origin: .zero, size: rect.size)
        layer.anchorPoint = CGPoint(x: 0, y: 0)
        layer.position = rect.origin
        return layer
    }

    /// Filled-outline path for a variable-width stroke: offset both sides by
    /// the per-point half-width, close the shape, and add round end caps.
    static func variableWidthPath(xs: [Float], ys: [Float], widths: [Float]) -> CGPath {
        let path = CGMutablePath()
        let n = min(xs.count, min(ys.count, widths.count))
        guard n > 0 else { return path }
        if n == 1 {
            let r = CGFloat(widths[0]) / 2
            let c = CGPoint(x: CGFloat(xs[0]), y: CGFloat(ys[0]))
            path.addEllipse(in: CGRect(x: c.x - r, y: c.y - r, width: 2 * r, height: 2 * r))
            return path
        }
        // Densify via Catmull-Rom so offset edges are smooth curves rather
        // than chords between sparse simplified points.
        let dense = densifiedPoints(xs: xs, ys: ys, widths: widths)
        let dn = dense.count
        var left: [CGPoint] = []
        var right: [CGPoint] = []
        left.reserveCapacity(dn)
        right.reserveCapacity(dn)
        for i in 0..<dn {
            let prev = i > 0 ? dense[i - 1].point : dense[i].point
            let next = i < dn - 1 ? dense[i + 1].point : dense[i].point
            var dx = next.x - prev.x
            var dy = next.y - prev.y
            let len = (dx * dx + dy * dy).squareRoot()
            if len > 0 {
                dx /= len
                dy /= len
            }
            // Normal (-dy, dx); fall back to vertical normal for a dot segment.
            let nx = len > 0 ? -dy : 0.0
            let ny = len > 0 ? dx : 1.0
            let hw = dense[i].width / 2
            let c = dense[i].point
            left.append(CGPoint(x: c.x + nx * hw, y: c.y + ny * hw))
            right.append(CGPoint(x: c.x - nx * hw, y: c.y - ny * hw))
        }
        // Smooth offset curves: quadratic through edge midpoints with the
        // edge points as controls (no faceted polygon corners).
        path.move(to: left[0])
        if dn > 2 {
            for i in 1..<(dn - 1) {
                let mid = CGPoint(x: (left[i].x + left[i + 1].x) / 2, y: (left[i].y + left[i + 1].y) / 2)
                path.addQuadCurve(to: mid, control: left[i])
            }
        }
        path.addLine(to: left[dn - 1])
        path.addLine(to: right[dn - 1])
        if dn > 2 {
            for i in stride(from: dn - 2, through: 1, by: -1) {
                let mid = CGPoint(x: (right[i].x + right[i - 1].x) / 2, y: (right[i].y + right[i - 1].y) / 2)
                path.addQuadCurve(to: mid, control: right[i])
            }
        }
        path.addLine(to: right[0])
        path.closeSubpath()
        // Round caps.
        for entry in [dense[0], dense[dn - 1]] {
            let r = entry.width / 2
            let c = entry.point
            path.addEllipse(in: CGRect(x: c.x - r, y: c.y - r, width: 2 * r, height: 2 * r))
        }
        return path
    }

    /// Catmull-Rom densification of a stroke polyline: inserts interpolated
    /// points at ≤2 pt spacing (widths lerped), so downstream offset curves
    /// are smooth even where the simplified stroke has sparse samples.
    static func densifiedPoints(xs: [Float], ys: [Float], widths: [Float]) -> [(point: CGPoint, width: CGFloat)] {
        let n = min(xs.count, min(ys.count, widths.count))
        guard n >= 2 else { return [] }
        func pt(_ i: Int) -> CGPoint { CGPoint(x: CGFloat(xs[i]), y: CGFloat(ys[i])) }
        var out: [(CGPoint, CGFloat)] = []
        out.reserveCapacity(n * 2)
        for i in 0..<(n - 1) {
            let p0 = pt(max(0, i - 1))
            let p1 = pt(i)
            let p2 = pt(i + 1)
            let p3 = pt(min(n - 1, i + 2))
            let dist = (p2.x - p1.x) * (p2.x - p1.x) + (p2.y - p1.y) * (p2.y - p1.y)
            let steps = min(16, max(1, Int(dist.squareRoot() / 2)))
            let w1 = CGFloat(widths[i])
            let w2 = CGFloat(widths[i + 1])
            for s in 0..<steps {
                let t = CGFloat(s) / CGFloat(steps)
                out.append((catmullRom(p0, p1, p2, p3, t), w1 + (w2 - w1) * t))
            }
        }
        out.append((pt(n - 1), CGFloat(widths[n - 1])))
        return out
    }

    private static func catmullRom(_ p0: CGPoint, _ p1: CGPoint, _ p2: CGPoint, _ p3: CGPoint, _ t: CGFloat) -> CGPoint {
        let t2 = t * t
        let t3 = t2 * t
        func comp(_ a: CGFloat, _ b: CGFloat, _ c: CGFloat, _ d: CGFloat) -> CGFloat {
            0.5 * ((2 * b) + (-a + c) * t + (2 * a - 5 * b + 4 * c - d) * t2 + (-a + 3 * b - 3 * c + d) * t3)
        }
        return CGPoint(
            x: comp(p0.x, p1.x, p2.x, p3.x),
            y: comp(p0.y, p1.y, p2.y, p3.y)
        )
    }
}

// MARK: - Apple Pencil hardware gestures

extension InkCanvasView: UIPencilInteractionDelegate {
    /// Double-tap the pencil (Pencil 2) toggles between pen and eraser,
    /// matching the behaviour of Notes/GoodNotes-style apps.
    func pencilInteractionDidTap(_ interaction: UIPencilInteraction) {
        guard let coordinator else { return }
        coordinator.tool = coordinator.tool == .eraser ? .pen : .eraser
    }
}
