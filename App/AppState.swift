import PDFKit
import SwiftUI
import UIKit

enum InkTool: String, CaseIterable {
    case navigate = "Navigate"
    case pen = "Pen"
    case eraser = "Eraser"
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
        didSet { UserDefaults.standard.set(allowFingerDrawing, forKey: Keys.allowFingerDrawing) }
    }
    /// Bumped after every mutation so toolbar enable-state refreshes.
    @Published var revision = 0

    /// The Rust document. Replaced wholesale when another PDF is opened.
    var ink = RustInkDocument()
    private(set) var sidecarURL: URL?

    // MARK: Notebook structure (PDF pages + blank pages)

    /// Ordered pages of the current document.
    @Published var slots: [PageSlot] = []
    @Published private(set) var documentTitle: String?
    private(set) var manifestURL: URL?
    private(set) var sourcePDFURL: URL?
    private var nextBlankKey: UInt32 = PageSlot.firstBlankKey

    weak var readerView: FastReaderScrollView?

    private let saveQueue = DispatchQueue(label: "prink.save", qos: .utility)
    private var pendingSave: DispatchWorkItem?

    var canUndo: Bool { ink.canUndo }
    var canRedo: Bool { ink.canRedo }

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
            penWidth = defaults.double(forKey: Keys.penWidth)
        }
        if defaults.object(forKey: Keys.penOpacity) != nil {
            penOpacity = defaults.double(forKey: Keys.penOpacity)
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

    // MARK: - Document wiring

    /// Point the coordinator at a new document: load its ink sidecar and
    /// its page manifest. Documents without a manifest yet (older PDFs)
    /// get a manifest derived from their PDF pages, so existing notes are
    /// preserved untouched. `initialSlots` is used for brand-new blank
    /// notebooks.
    func prepareDocument(pdfURL: URL?, sidecarURL: URL, manifestURL: URL,
                         title: String, initialSlots: [PageSlot] = []) {
        self.sidecarURL = sidecarURL
        self.manifestURL = manifestURL
        self.sourcePDFURL = pdfURL
        self.documentTitle = title
        pendingSave?.cancel()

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
        bump()
        readerView?.reloadVisiblePages()
    }

    /// Forget the current document entirely (used after deleting a notebook).
    func clearDocument() {
        slots = []
        documentTitle = nil
        manifestURL = nil
        sourcePDFURL = nil
        sidecarURL = nil
        nextBlankKey = PageSlot.firstBlankKey
        pendingSave?.cancel()
        ink = RustInkDocument()
        bump()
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

    /// Insert a blank page before/after the page currently on screen.
    func insertBlankPage(style: PageStyle, size: PageSizeOption, before: Bool) {
        let key = nextBlankKey
        nextBlankKey += 1
        let slot = PageSlot.blank(key: key, style: style,
                                  width: Double(size.size.width), height: Double(size.size.height))
        let current = readerView?.currentPageIndex ?? (before ? 0 : slots.count)
        let at = before ? current : current + 1
        slots.insert(slot, at: min(max(at, 0), slots.count))
        saveManifest()
        readerView?.applySlots(slots)
        bump()
    }

    /// Remove the page currently on screen (with its notes). The last
    /// remaining page cannot be deleted.
    func deleteCurrentPage() {
        guard slots.count > 1, let idx = readerView?.currentPageIndex, slots.indices.contains(idx) else { return }
        let removed = slots.remove(at: idx)
        _ = ink.clearPage(removed.rustKey)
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
        let doc = ink
        let work = DispatchWorkItem { [doc] in
            if !doc.save(to: url.path) {
                print("[prink] save failed: \(doc.lastError())")
            }
        }
        pendingSave = work
        saveQueue.asyncAfter(deadline: .now() + 0.6, execute: work)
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
