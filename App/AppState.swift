import PDFKit
import SwiftUI
import UIKit

enum InkTool: String, CaseIterable {
    case navigate = "Navigate"
    case pen = "Pen"
    case eraser = "Eraser"
}

/// Quick one-tap writing presets for Apple Pencil.
struct InkPreset: Identifiable {
    let id: String
    let name: String
    let color: Color
    let width: Double
    let opacity: Double
    let isHighlighter: Bool

    static let defaults: [InkPreset] = [
        InkPreset(id: "black", name: "Black", color: Color(uiColor: .black), width: 2.5, opacity: 1.0, isHighlighter: false),
        InkPreset(id: "blue", name: "Blue", color: Color(red: 0.08, green: 0.36, blue: 0.88), width: 2.5, opacity: 1.0, isHighlighter: false),
        InkPreset(id: "red", name: "Red", color: Color(red: 0.86, green: 0.14, blue: 0.16), width: 2.5, opacity: 1.0, isHighlighter: false),
        InkPreset(id: "green", name: "Green", color: Color(red: 0.10, green: 0.58, blue: 0.28), width: 2.5, opacity: 1.0, isHighlighter: false),
        InkPreset(id: "highlighter", name: "Highlight", color: Color(red: 1.0, green: 0.88, blue: 0.12), width: 14.0, opacity: 0.35, isHighlighter: true)
    ]
}

/// Owns the Rust ink document and all drawing settings. Pencil settings
/// (colour, width, opacity, finger-drawing) persist in UserDefaults and
/// are restored on launch — the last colour you picked is the colour you
/// start with next time. The tool itself always starts in Pen mode so the
/// pencil writes immediately.
final class InkCoordinator: ObservableObject {
    private enum Keys {
        static let colorRed = "prink.color.red"
        static let colorGreen = "prink.color.green"
        static let colorBlue = "prink.color.blue"
        static let colorAlpha = "prink.color.alpha"
        static let penWidth = "prink.penWidth"
        static let penOpacity = "prink.penOpacity"
        static let allowFingerDrawing = "prink.allowFingerDrawing"
    }

    @Published var tool: InkTool = .pen {
        didSet { readerView?.applyTool(tool) }
    }
    @Published var inkColor: Color = .red {
        didSet { saveColor() }
    }
    @Published var penWidth: Double = 3.0 {
        didSet { UserDefaults.standard.set(penWidth, forKey: Keys.penWidth) }
    }
    @Published var penOpacity: Double = 1.0 {
        didSet { UserDefaults.standard.set(penOpacity, forKey: Keys.penOpacity) }
    }
    @Published var allowFingerDrawing = false {
        didSet {
            UserDefaults.standard.set(allowFingerDrawing, forKey: Keys.allowFingerDrawing)
            readerView?.updateGestureArbitration()
        }
    }
    /// Bumped after every mutation so toolbar enable-state refreshes.
    @Published var revision = 0

    /// The Rust document. Replaced wholesale when another PDF is opened.
    var ink = RustInkDocument()
    private(set) var sidecarURL: URL?

    // MARK: Notebook structure (PDF pages + blank pages)

    /// Unique identifier bumped every time a document is opened so ReaderView
    /// always reloads even when switching between two blank notebooks.
    @Published private(set) var documentID = UUID()
    /// Ordered pages of the current document.
    @Published var slots: [PageSlot] = []
    @Published private(set) var documentTitle: String?
    @Published private(set) var currentPageIndex: Int = 0
    @Published private(set) var totalPages: Int = 0
    private(set) var manifestURL: URL?
    private(set) var sourcePDFURL: URL?
    private var nextBlankKey: UInt32 = PageSlot.firstBlankKey

    weak var readerView: FastReaderScrollView?

    private let saveQueue = DispatchQueue(label: "prink.save", qos: .utility)
    private var pendingSave: DispatchWorkItem?
    private var hasUnsavedChanges = false

    var canUndo: Bool { ink.canUndo }
    var canRedo: Bool { ink.canRedo }

    /// Style of the current page if it is a blank page, or nil for a PDF page.
    var currentBlankPageStyle: PageStyle? {
        guard slots.indices.contains(currentPageIndex) else { return nil }
        return slots[currentPageIndex].blankStyle
    }

    init() {
        loadSettings()
    }

    // MARK: - Persisted settings

    private func loadSettings() {
        let defaults = UserDefaults.standard
        // Deliberately not restoring the tool: always start in Pen mode.
        if defaults.object(forKey: Keys.colorRed) != nil {
            let restored = UIColor(
                red: defaults.double(forKey: Keys.colorRed),
                green: defaults.double(forKey: Keys.colorGreen),
                blue: defaults.double(forKey: Keys.colorBlue),
                alpha: defaults.double(forKey: Keys.colorAlpha)
            )
            inkColor = Color(restored)
        }
        if defaults.object(forKey: Keys.penWidth) != nil {
            let stored = defaults.double(forKey: Keys.penWidth)
            penWidth = min(18.0, max(0.8, stored))
        }
        if defaults.object(forKey: Keys.penOpacity) != nil {
            let stored = defaults.double(forKey: Keys.penOpacity)
            penOpacity = min(1.0, max(0.15, stored))
        }
        allowFingerDrawing = defaults.bool(forKey: Keys.allowFingerDrawing)
    }

    private func saveColor() {
        var r: CGFloat = 0, g: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 0
        UIColor(inkColor).getRed(&r, green: &g, blue: &b, alpha: &a)
        let defaults = UserDefaults.standard
        defaults.set(Double(r), forKey: Keys.colorRed)
        defaults.set(Double(g), forKey: Keys.colorGreen)
        defaults.set(Double(b), forKey: Keys.colorBlue)
        defaults.set(Double(a), forKey: Keys.colorAlpha)
    }

    func applyPreset(_ preset: InkPreset) {
        inkColor = preset.color
        penWidth = preset.width
        penOpacity = preset.opacity
        tool = .pen
    }

    func updateCurrentPage(index: Int, total: Int) {
        DispatchQueue.main.async {
            if self.currentPageIndex != index { self.currentPageIndex = index }
            if self.totalPages != total { self.totalPages = total }
        }
    }

    // MARK: - Document wiring

    /// Point the coordinator at a new document: flushes any pending save from
    /// the previous document, then loads the new ink sidecar and page manifest.
    func prepareDocument(pdfURL: URL?, sidecarURL: URL, manifestURL: URL,
                         title: String, initialSlots: [PageSlot] = []) {
        flushSave()
        self.sidecarURL = sidecarURL
        self.manifestURL = manifestURL
        self.sourcePDFURL = pdfURL
        self.documentTitle = title

        if FileManager.default.fileExists(atPath: sidecarURL.path),
           let loaded = RustInkDocument(path: sidecarURL.path) {
            ink = loaded
        } else {
            ink = RustInkDocument()
        }

        if let data = try? Data(contentsOf: manifestURL),
           let manifest = try? JSONDecoder().decode(NotebookManifest.self, from: data) {
            slots = manifest.slots
            nextBlankKey = max(manifest.nextBlankKey, PageSlot.firstBlankKey)
            documentTitle = manifest.title
        } else if !initialSlots.isEmpty {
            slots = initialSlots
            nextBlankKey = PageSlot.firstBlankKey + UInt32(initialSlots.count)
            saveManifest()
        } else if let pdfURL, let doc = PDFDocument(url: pdfURL) {
            slots = (0..<doc.pageCount).map { .pdf(index: $0) }
            nextBlankKey = PageSlot.firstBlankKey
            saveManifest()
        } else {
            slots = []
            nextBlankKey = PageSlot.firstBlankKey
        }
        currentPageIndex = 0
        totalPages = slots.count
        documentID = UUID()
        bump()
    }

    /// Flush pending ink and return to the library cleanly.
    func closeDocument() {
        flushSave()
        clearDocumentState()
    }

    /// Forget the current document without saving (used after deleting a notebook).
    func clearDocument() {
        pendingSave?.cancel()
        pendingSave = nil
        hasUnsavedChanges = false
        clearDocumentState()
    }

    private func clearDocumentState() {
        slots = []
        documentTitle = nil
        manifestURL = nil
        sourcePDFURL = nil
        sidecarURL = nil
        currentPageIndex = 0
        totalPages = 0
        nextBlankKey = PageSlot.firstBlankKey
        ink = RustInkDocument()
        documentID = UUID()
        bump()
    }

    func renameCurrentDocument(to newTitle: String) {
        let trimmed = newTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        documentTitle = trimmed
        saveManifest()
        bump()
    }

    /// Renames any notebook or imported PDF in the library by updating (or
    /// creating) its `.pages.json` manifest without touching its ink file.
    static func renameManifest(at manifestURL: URL, pdfURL: URL?, to newTitle: String) {
        let trimmed = newTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        var manifest: NotebookManifest
        if let data = try? Data(contentsOf: manifestURL),
           let decoded = try? JSONDecoder().decode(NotebookManifest.self, from: data) {
            manifest = decoded
            manifest.title = trimmed
        } else if let pdfURL, let doc = PDFDocument(url: pdfURL) {
            let slots = (0..<doc.pageCount).map { PageSlot.pdf(index: $0) }
            manifest = NotebookManifest(title: trimmed, slots: slots, nextBlankKey: PageSlot.firstBlankKey)
        } else {
            return
        }
        guard let data = try? JSONEncoder().encode(manifest) else { return }
        let tmp = manifestURL.appendingPathExtension("tmp")
        do {
            try data.write(to: tmp, options: .atomic)
            if FileManager.default.fileExists(atPath: manifestURL.path) {
                try FileManager.default.removeItem(at: manifestURL)
            }
            try FileManager.default.moveItem(at: tmp, to: manifestURL)
        } catch {
            print("[prink] library rename failed: \(error)")
        }
    }

    /// Change the template style of the current blank page without disturbing
    /// any ink already drawn on it.
    func changeCurrentBlankPageStyle(_ newStyle: PageStyle) {
        guard let idx = readerView?.currentPageIndex,
              slots.indices.contains(idx),
              case .blank(let key, _, let width, let height) = slots[idx] else { return }
        slots[idx] = .blank(key: key, style: newStyle, width: width, height: height)
        saveManifest()
        readerView?.updatePageTemplate(at: idx, style: newStyle)
        bump()
    }

    func scrollToPage(_ index: Int) {
        readerView?.scrollToPage(index, animated: true)
    }

    private func saveManifest() {
        guard let manifestURL, let documentTitle else { return }
        let manifest = NotebookManifest(title: documentTitle, slots: slots, nextBlankKey: nextBlankKey)
        guard let data = try? JSONEncoder().encode(manifest) else { return }
        let tmp = manifestURL.appendingPathExtension("tmp")
        do {
            try data.write(to: tmp, options: .atomic)
            if FileManager.default.fileExists(atPath: manifestURL.path) {
                try FileManager.default.removeItem(at: manifestURL)
            }
            try FileManager.default.moveItem(at: tmp, to: manifestURL)
        } catch {
            print("[prink] manifest save failed: \(error)")
        }
    }

    /// Insert a blank page before/after the page currently on screen and jump
    /// directly to the newly added page.
    func insertBlankPage(style: PageStyle, size: PageSizeOption, before: Bool) {
        let key = nextBlankKey
        nextBlankKey += 1
        let slot = PageSlot.blank(key: key, style: style,
                                  width: Double(size.size.width), height: Double(size.size.height))
        let current = readerView?.currentPageIndex ?? (before ? 0 : slots.count)
        let insertAt = min(max(before ? current : current + 1, 0), slots.count)
        slots.insert(slot, at: insertAt)
        totalPages = slots.count
        saveManifest()
        readerView?.applySlots(slots, focusIndex: insertAt)
        bump()
    }

    /// Remove the page currently on screen (with its notes). The last
    /// remaining page cannot be deleted.
    func deleteCurrentPage() {
        guard slots.count > 1, let idx = readerView?.currentPageIndex, slots.indices.contains(idx) else { return }
        let removed = slots.remove(at: idx)
        _ = ink.clearPage(removed.rustKey)
        totalPages = slots.count
        saveManifest()
        readerView?.applySlots(slots)
        bump()
        saveSoon()
    }

    func bump() {
        DispatchQueue.main.async { self.revision &+= 1 }
    }

    /// Debounced autosave: the (single, lock-protected) Rust save runs off
    /// the drawing path, ~0.6 s after the last edit settles.
    func saveSoon() {
        pendingSave?.cancel()
        guard let url = sidecarURL else { return }
        hasUnsavedChanges = true
        let doc = ink
        let work = DispatchWorkItem { [weak self, doc] in
            if !doc.save(to: url.path) {
                print("[prink] save failed: \(doc.lastError())")
            } else {
                DispatchQueue.main.async {
                    if self?.ink === doc { self?.hasUnsavedChanges = false }
                }
            }
        }
        pendingSave = work
        saveQueue.asyncAfter(deadline: .now() + 0.6, execute: work)
    }

    /// Immediately writes any pending ink changes to disk synchronously on
    /// `saveQueue`. Call before switching documents, returning to the library,
    /// exporting, or entering the background.
    func flushSave() {
        pendingSave?.cancel()
        pendingSave = nil
        guard hasUnsavedChanges, let url = sidecarURL else { return }
        let doc = ink
        hasUnsavedChanges = false
        saveQueue.sync {
            if !doc.save(to: url.path) {
                print("[prink] flush save failed: \(doc.lastError())")
            }
        }
    }

    func undo() {
        guard ink.undo() != 0 else { return }
        readerView?.reloadVisiblePages()
        bump()
        saveSoon()
    }

    func redo() {
        guard ink.redo() != 0 else { return }
        readerView?.reloadVisiblePages()
        bump()
        saveSoon()
    }

    func clearCurrentPage() {
        guard let slotIndex = readerView?.currentPageIndex,
              let key = readerView?.currentRustPageKey() else { return }
        guard ink.clearPage(key) > 0 else { return }
        readerView?.reloadPage(slotIndex)
        bump()
        saveSoon()
    }
}
