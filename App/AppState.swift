import SwiftUI

enum InkTool: String, CaseIterable {
    case navigate = "Navigate"
    case pen = "Pen"
    case eraser = "Eraser"
}

/// Owns the Rust ink document and all drawing settings. The reader view
/// registers itself here so toolbar actions (undo, clear, zoom) can reach it.
final class InkCoordinator: ObservableObject {
    @Published var tool: InkTool = .pen {
        didSet { readerView?.applyTool(tool) }
    }
    @Published var inkColor: Color = .red
    @Published var penWidth: Double = 3.0
    @Published var allowFingerDrawing = false
    /// Bumped after every mutation so toolbar enable-state refreshes.
    @Published var revision = 0

    /// The Rust document. Replaced wholesale when another PDF is opened.
    var ink = RustInkDocument()
    private(set) var sidecarURL: URL?

    weak var readerView: FastReaderScrollView?

    private let saveQueue = DispatchQueue(label: "prink.save", qos: .utility)
    private var pendingSave: DispatchWorkItem?

    var canUndo: Bool { ink.canUndo }
    var canRedo: Bool { ink.canRedo }

    /// Point the coordinator at a new document's sidecar (loading existing
    /// notes when the file is present and valid).
    func prepareInk(sidecarURL: URL) {
        self.sidecarURL = sidecarURL
        pendingSave?.cancel()
        if FileManager.default.fileExists(atPath: sidecarURL.path),
           let loaded = RustInkDocument(path: sidecarURL.path) {
            ink = loaded
        } else {
            ink = RustInkDocument()
        }
        bump()
        readerView?.reloadVisiblePages()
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
        guard let page = readerView?.currentPageIndex else { return }
        guard ink.clearPage(UInt32(page)) > 0 else { return }
        readerView?.reloadPage(page)
        bump()
        saveSoon()
    }
}
