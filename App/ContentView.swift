import SwiftUI
import UniformTypeIdentifiers
import UIKit

struct LibraryNotebook: Identifiable {
    let url: URL            // manifest URL inside the notebook folder
    let title: String
    var id: URL { url }
}

struct ContentView: View {
    @StateObject private var coordinator = InkCoordinator()
    @State private var documentURL: URL?
    @State private var notebookFolder: URL?
    @State private var libraryItems: [URL] = []
    @State private var libraryNotebooks: [LibraryNotebook] = []
    @State private var showImporter = false
    @State private var showTemplatePicker = false
    @State private var showPenSettings = false
    @State private var templateTarget: TemplateTarget = .newNotebook
    @State private var exportURL: URL?
    @State private var showShare = false
    @State private var exportError: String?

    private var hasDocument: Bool { documentURL != nil || notebookFolder != nil }

    private var templateTitle: String {
        switch templateTarget {
        case .newNotebook: return "New Blank Notebook"
        case .beforeCurrent: return "Insert Page Before"
        case .afterCurrent: return "Insert Page After"
        }
    }

    var body: some View {
        let _ = coordinator.revision  // refresh undo/redo enable-state
        NavigationStack {
            VStack(spacing: 0) {
                topMenuBar
                Divider()
                Group {
                    if hasDocument {
                        ReaderView(documentURL: documentURL, coordinator: coordinator)
                    } else {
                        libraryView
                    }
                }
            }
            .toolbar(.hidden, for: .navigationBar)
            .fileImporter(isPresented: $showImporter, allowedContentTypes: [.pdf], allowsMultipleSelection: false) { result in
                switch result {
                case .success(let urls):
                    if let url = urls.first { importPDF(url) }
                case .failure(let error):
                    exportError = error.localizedDescription
                }
            }
            .sheet(isPresented: $showShare) {
                if let exportURL {
                    ShareSheet(activityItems: [exportURL])
                }
            }
            .sheet(isPresented: $showTemplatePicker) {
                TemplatePickerView(title: templateTitle) { style, size in
                    handleTemplate(style, size)
                }
            }
            .alert("Export failed", isPresented: Binding(
                get: { exportError != nil },
                set: { if !$0 { exportError = nil } }
            )) {
                Button("OK", role: .cancel) { exportError = nil }
            } message: {
                Text(exportError ?? "")
            }
            .onAppear { refreshLibrary() }
        }
    }

    // MARK: - Top menu bar (always visible, part of the layout — not an overlay)

    private var topMenuBar: some View {
        Group {
            if hasDocument {
                ViewThatFits(in: .horizontal) {
                    topMenuFull
                    topMenuCompact
                }
            } else {
                topMenuSimple
            }
        }
        .background(Color(uiColor: .systemBackground))
    }

    private var topMenuSimple: some View {
        HStack(spacing: 10) {
            Button { showImporter = true } label: {
                Label("Open PDF", systemImage: "folder")
            }
            .buttonStyle(.bordered)
            Text("PDF Reader")
                .font(.headline)
            Spacer()
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
    }

    private var topMenuFull: some View {
        HStack(spacing: 10) {
            Button { showImporter = true } label: {
                Label("Open PDF", systemImage: "folder")
            }
            .buttonStyle(.bordered)

            Text(coordinator.documentTitle ?? "")
                .font(.headline)
                .lineLimit(1)
                .frame(maxWidth: 170, alignment: .leading)

            toolPicker
            ColorPicker("Ink color", selection: $coordinator.inkColor, supportsOpacity: false)
                .labelsHidden()
            penSettingsButton
            fingerToggle
            pageMenu

            Spacer(minLength: 8)

            undoRedoButtons
            zoomButtons

            Menu {
                Button(role: .destructive) { coordinator.clearCurrentPage() } label: {
                    Label("Clear notes on current page", systemImage: "trash")
                }
                if notebookFolder != nil {
                    Button(role: .destructive) { deleteCurrentNotebook() } label: {
                        Label("Delete this notebook", systemImage: "note.text.badge.minus")
                    }
                }
            } label: {
                Image(systemName: "ellipsis.circle")
            }
            .buttonStyle(.bordered)

            Button { exportPDF() } label: {
                Label("Export", systemImage: "square.and.arrow.up")
            }
            .buttonStyle(.borderedProminent)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
    }

    private var topMenuCompact: some View {
        HStack(spacing: 8) {
            Button { showImporter = true } label: {
                Image(systemName: "folder")
            }
            .buttonStyle(.bordered)
            .help("Open PDF")

            toolPicker
            ColorPicker("Ink color", selection: $coordinator.inkColor, supportsOpacity: false)
                .labelsHidden()
            penSettingsButton
            pageMenu

            Spacer(minLength: 4)

            undoRedoButtons

            Button { exportPDF() } label: {
                Image(systemName: "square.and.arrow.up")
            }
            .buttonStyle(.borderedProminent)
            .help("Export PDF with notes")
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
    }

    private var toolPicker: some View {
        Picker("Tool", selection: $coordinator.tool) {
            ForEach(InkTool.allCases, id: \.self) { tool in
                Text(tool.rawValue).tag(tool)
            }
        }
        .pickerStyle(.segmented)
        .frame(width: 215)
    }

    private var penSettingsButton: some View {
        Button { showPenSettings = true } label: {
            Image(systemName: "slider.horizontal.3")
        }
        .buttonStyle(.bordered)
        .help("Pen width and opacity")
        .accessibilityLabel("Pen settings")
        .popover(isPresented: $showPenSettings) {
            VStack(alignment: .leading, spacing: 14) {
                Text("Pen settings")
                    .font(.headline)
                LabeledContent("Width") {
                    Slider(value: $coordinator.penWidth, in: 0.8...10.0)
                        .frame(width: 180)
                        .disabled(coordinator.tool != .pen)
                }
                LabeledContent("Opacity") {
                    Slider(value: $coordinator.penOpacity, in: 0.15...1.0)
                        .frame(width: 180)
                        .disabled(coordinator.tool != .pen)
                }
                Toggle(isOn: $coordinator.allowFingerDrawing) {
                    Label("Draw with finger (off = finger scrolls)", systemImage: "hand.draw")
                }
                Text("The pencil always writes in Pen mode. Double-tap the pencil to switch pen/eraser.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
            .padding(16)
            .frame(width: 300)
        }
    }

    private var fingerToggle: some View {
        Toggle(isOn: $coordinator.allowFingerDrawing) {
            Image(systemName: "hand.draw")
        }
        .toggleStyle(.switch)
        .labelsHidden()
        .accessibilityLabel("Draw with finger")
        .help("Draw with finger (when off: finger scrolls, pencil draws)")
    }

    private var pageMenu: some View {
        Menu {
            Button {
                templateTarget = .beforeCurrent
                showTemplatePicker = true
            } label: {
                Label("Insert page before current", systemImage: "arrow.up.to.line")
            }
            Button {
                templateTarget = .afterCurrent
                showTemplatePicker = true
            } label: {
                Label("Insert page after current", systemImage: "arrow.down.to.line")
            }
            Divider()
            Button(role: .destructive) {
                coordinator.deleteCurrentPage()
            } label: {
                Label("Delete current page", systemImage: "trash")
            }
            .disabled(coordinator.slots.count <= 1)
        } label: {
            Image(systemName: "doc.badge.plus")
        }
        .buttonStyle(.bordered)
        .help("Add or delete pages")
        .accessibilityLabel("Pages menu")
    }

    private var undoRedoButtons: some View {
        HStack(spacing: 8) {
            Button { coordinator.undo() } label: { Image(systemName: "arrow.uturn.backward") }
                .disabled(!coordinator.canUndo)
                .help("Undo")
            Button { coordinator.redo() } label: { Image(systemName: "arrow.uturn.forward") }
                .disabled(!coordinator.canRedo)
                .help("Redo")
        }
        .buttonStyle(.bordered)
    }

    private var zoomButtons: some View {
        HStack(spacing: 8) {
            Button { coordinator.readerView?.zoom(by: 1.3) } label: { Image(systemName: "plus.magnifyingglass") }
                .help("Zoom in")
            Button { coordinator.readerView?.zoom(by: 1 / 1.3) } label: { Image(systemName: "minus.magnifyingglass") }
                .help("Zoom out")
            Button { coordinator.readerView?.zoomToFit() } label: { Image(systemName: "arrow.up.left.and.arrow.down.right") }
                .help("Fit page width")
        }
        .buttonStyle(.bordered)
    }

    // MARK: - Empty state / library

    private var libraryView: some View {
        VStack(spacing: 24) {
            Image(systemName: "doc.richtext")
                .font(.system(size: 72))
                .foregroundStyle(.secondary)
            Text("Open a PDF to start reading and annotating with Apple Pencil.")
                .multilineTextAlignment(.center)
                .foregroundStyle(.secondary)
                .frame(maxWidth: 480)
            Button { showImporter = true } label: {
                Label("Open PDF", systemImage: "folder")
            }
            .buttonStyle(.borderedProminent)
            Button {
                templateTarget = .newNotebook
                showTemplatePicker = true
            } label: {
                Label("Start with a blank page", systemImage: "doc.plaintext")
            }
            .buttonStyle(.bordered)

            if !libraryNotebooks.isEmpty {
                Divider().frame(maxWidth: 520)
                Text("Notebooks").font(.headline)
                List(libraryNotebooks) { item in
                    Button {
                        openNotebook(manifestURL: item.url)
                    } label: {
                        Label(item.title, systemImage: "note.text")
                    }
                    .swipeActions(edge: .trailing) {
                        Button(role: .destructive) { deleteNotebook(item) } label: {
                            Label("Delete", systemImage: "trash")
                        }
                    }
                    .contextMenu {
                        Button(role: .destructive) { deleteNotebook(item) } label: {
                            Label("Delete notebook", systemImage: "trash")
                        }
                    }
                }
                .frame(maxWidth: 560, maxHeight: 200)
                .listStyle(.insetGrouped)
            }

            if !libraryItems.isEmpty {
                Divider().frame(maxWidth: 520)
                Text("Library").font(.headline)
                List(libraryItems, id: \.self) { url in
                    Button {
                        openExisting(url)
                    } label: {
                        Label(url.lastPathComponent, systemImage: "doc.text")
                    }
                    .swipeActions(edge: .trailing) {
                        Button(role: .destructive) { deleteImportedPDF(url) } label: {
                            Label("Delete", systemImage: "trash")
                        }
                    }
                    .contextMenu {
                        Button(role: .destructive) { deleteImportedPDF(url) } label: {
                            Label("Delete PDF and its notes", systemImage: "trash")
                        }
                    }
                }
                .frame(maxWidth: 560, maxHeight: 320)
                .listStyle(.insetGrouped)
            }
        }
        .padding()
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    // MARK: - Library handling

    private func libraryDirectory() -> URL {
        let base = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        return base.appendingPathComponent("PDFs", isDirectory: true)
    }

    private func notebooksDirectory() -> URL {
        let base = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        return base.appendingPathComponent("Notebooks", isDirectory: true)
    }

    private func sidecarURL(for pdfURL: URL) -> URL {
        pdfURL.deletingPathExtension().appendingPathExtension("ink")
    }

    private func pdfManifestURL(for pdfURL: URL) -> URL {
        pdfURL.deletingPathExtension().appendingPathExtension("pages.json")
    }

    private func refreshLibrary() {
        var found: [URL] = []
        if let enumerator = FileManager.default.enumerator(at: libraryDirectory(), includingPropertiesForKeys: nil) {
            for case let url as URL in enumerator {
                if url.pathExtension.lowercased() == "pdf" { found.append(url) }
            }
        }
        libraryItems = found.sorted { $0.lastPathComponent < $1.lastPathComponent }

        var notebooks: [LibraryNotebook] = []
        if let enumerator = FileManager.default.enumerator(at: notebooksDirectory(), includingPropertiesForKeys: nil) {
            for case let url as URL in enumerator where url.lastPathComponent == "notebook.pages.json" {
                var title = "Notebook"
                if let data = try? Data(contentsOf: url),
                   let manifest = try? JSONDecoder().decode(NotebookManifest.self, from: data) {
                    title = manifest.title
                }
                notebooks.append(LibraryNotebook(url: url, title: title))
            }
        }
        libraryNotebooks = notebooks.sorted { $0.title < $1.title }
    }

    private func importPDF(_ source: URL) {
        let scoped = source.startAccessingSecurityScopedResource()
        defer { if scoped { source.stopAccessingSecurityScopedResource() } }
        do {
            let fm = FileManager.default
            let folder = libraryDirectory().appendingPathComponent(UUID().uuidString, isDirectory: true)
            try fm.createDirectory(at: folder, withIntermediateDirectories: true)
            let destination = folder.appendingPathComponent(source.lastPathComponent)
            if fm.fileExists(atPath: destination.path) {
                try fm.removeItem(at: destination)
            }
            try fm.copyItem(at: source, to: destination)
            openExisting(destination)
            refreshLibrary()
        } catch {
            exportError = error.localizedDescription
        }
    }

    private func openExisting(_ url: URL) {
        coordinator.prepareDocument(
            pdfURL: url,
            sidecarURL: sidecarURL(for: url),
            manifestURL: pdfManifestURL(for: url),
            title: url.lastPathComponent
        )
        documentURL = url
        notebookFolder = nil
    }

    private func openNotebook(manifestURL: URL) {
        let folder = manifestURL.deletingLastPathComponent()
        coordinator.prepareDocument(
            pdfURL: nil,
            sidecarURL: folder.appendingPathComponent("notebook.ink"),
            manifestURL: manifestURL,
            title: "Notebook"
        )
        documentURL = nil
        notebookFolder = folder
    }

    private func createNotebook(style: PageStyle, size: PageSizeOption) {
        do {
            let fm = FileManager.default
            let folder = notebooksDirectory().appendingPathComponent(UUID().uuidString, isDirectory: true)
            try fm.createDirectory(at: folder, withIntermediateDirectories: true)
            let first = PageSlot.blank(key: PageSlot.firstBlankKey, style: style,
                                       width: Double(size.size.width), height: Double(size.size.height))
            coordinator.prepareDocument(
                pdfURL: nil,
                sidecarURL: folder.appendingPathComponent("notebook.ink"),
                manifestURL: folder.appendingPathComponent("notebook.pages.json"),
                title: "Untitled notebook",
                initialSlots: [first]
            )
            documentURL = nil
            notebookFolder = folder
            refreshLibrary()
        } catch {
            exportError = error.localizedDescription
        }
    }

    private func handleTemplate(_ style: PageStyle, _ size: PageSizeOption) {
        switch templateTarget {
        case .newNotebook:
            createNotebook(style: style, size: size)
        case .beforeCurrent:
            coordinator.insertBlankPage(style: style, size: size, before: true)
        case .afterCurrent:
            coordinator.insertBlankPage(style: style, size: size, before: false)
        }
    }

    private func deleteNotebook(_ item: LibraryNotebook) {
        let folder = item.url.deletingLastPathComponent()
        try? FileManager.default.removeItem(at: folder)
        refreshLibrary()
    }

    private func deleteImportedPDF(_ url: URL) {
        // Imported PDFs live alone in a per-import folder (with sidecars).
        try? FileManager.default.removeItem(at: url.deletingLastPathComponent())
        refreshLibrary()
    }

    private func deleteCurrentNotebook() {
        guard let folder = notebookFolder else { return }
        try? FileManager.default.removeItem(at: folder)
        coordinator.clearDocument()
        documentURL = nil
        notebookFolder = nil
        refreshLibrary()
    }

    // MARK: - Export

    private func exportPDF() {
        guard hasDocument else { return }
        let ink = coordinator.ink
        let source = documentURL
        let slots = coordinator.slots
        // Flattening large files happens off the main thread; the Rust
        // document is mutex-protected so concurrent reads are safe.
        DispatchQueue.global(qos: .userInitiated).async {
            do {
                let out = try PDFExporter.export(source: source, slots: slots, ink: ink)
                DispatchQueue.main.async {
                    exportURL = out
                    showShare = true
                }
            } catch {
                DispatchQueue.main.async {
                    exportError = error.localizedDescription
                }
            }
        }
    }
}

/// Thin wrapper so SwiftUI can present a share sheet for the exported PDF.
struct ShareSheet: UIViewControllerRepresentable {
    let activityItems: [Any]

    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: activityItems, applicationActivities: nil)
    }

    func updateUIViewController(_ uiViewController: UIActivityViewController, context: Context) {}
}
