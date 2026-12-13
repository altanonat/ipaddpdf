import SwiftUI
import UIKit

enum InkTool: String, CaseIterable {
    case navigate = "Navigate"
    case pen = "Pen"
    case eraser = "Eraser"
}

/// Owns the Rust ink document and all drawing settings. Pencil settings
/// (colour, width, opacity, tool, finger-drawing) persist in UserDefaults
/// and are restored on launch — the last colour you picked is the colour
/// you start with next time.
final class InkCoordinator: ObservableObject {
    private enum Keys {
        static let tool = "prink.tool"
        static let colorRed = "prink.color.red"
        static let colorGreen = "prink.color.green"
        static let colorBlue = "prink.color.blue"
        static let colorAlpha = "prink.color.alpha"
        static let penWidth = "prink.penWidth"
        static let penOpacity = "prink.penOpacity"
        static let allowFingerDrawing = "prink.allowFingerDrawing"
    }

    @Published var tool: InkTool = .pen {
        didSet {
            UserDefaults.standard.set(tool.rawValue, forKey: Keys.tool)
            readerView?.applyTool(tool)
        }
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
        if let raw = defaults.string(forKey: Keys.tool), let saved = InkTool(rawValue: raw) {
            tool = saved
        }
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
