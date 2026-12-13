import SwiftUI
import UniformTypeIdentifiers
import UIKit

struct LibraryNotebook: Identifiable {
    let url: URL            // manifest URL inside the notebook folder
    let title: String
    var id: URL { url }
}

struct ExportedPDF: Identifiable {
    let id = UUID()
    let url: URL
}

struct ContentView: View {
    @Environment(\.scenePhase) private var scenePhase
    @StateObject private var coordinator = InkCoordinator()
    @State private var documentURL: URL?
    @State private var notebookFolder: URL?
    @State private var libraryItems: [URL] = []
    @State private var libraryNotebooks: [LibraryNotebook] = []
    @State private var showImporter = false
    @State private var showPenSettings = false
    @State private var showRenameAlert = false
    @State private var renameDraft = ""
    @State private var activeTemplateTarget: TemplateTarget?
    @State private var exportedPDF: ExportedPDF?
    @State private var isExporting = false
    @State private var alertTitle = "Error"
    @State private var alertMessage: String?

    private var hasDocument: Bool { documentURL != nil || notebookFolder != nil }

    var body: some View {
        let _ = coordinator.revision  // refresh undo/redo enable-state
        NavigationStack {
            VStack(spacing: 0) {
                topMenuBar
                Divider()
                Group {
                    if hasDocument {
                        ReaderView(
                            documentID: coordinator.documentID,
                            documentURL: documentURL,
                            coordinator: coordinator
                        )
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
                    presentError(title: "Import failed", message: error.localizedDescription)
                }
            }
            .onOpenURL { url in
                if url.pathExtension.lowercased() == "pdf" {
                    importPDF(url)
                }
            }
            .onChange(of: scenePhase) { _, newPhase in
                if newPhase == .inactive || newPhase == .background {
                    coordinator.flushSave()
                }
            }
            .sheet(item: $exportedPDF) { item in
                ShareSheet(activityItems: [item.url])
            }
            .sheet(item: $activeTemplateTarget) { target in
                TemplatePickerView(title: target.sheetTitle) { style, size in
                    handleTemplate(target: target, style: style, size: size)
                }
            }
            .alert(alertTitle, isPresented: Binding(
                get: { alertMessage != nil },
                set: { if !$0 { alertMessage = nil } }
            )) {
                Button("OK", role: .cancel) { alertMessage = nil }
            } message: {
                Text(alertMessage ?? "")
            }
            .alert("Rename Notebook", isPresented: $showRenameAlert) {
                TextField("Title", text: $renameDraft)
                Button("Cancel", role: .cancel) {}
                Button("Save") {
                    coordinator.renameCurrentDocument(to: renameDraft)
                    refreshLibrary()
                }
            }
            .onAppear { refreshLibrary() }
        }
    }

    private func presentError(title: String, message: String) {
        alertTitle = title
        alertMessage = message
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
        HStack(spacing: 8) {
            Button { returnToLibrary() } label: {
                Label("Library", systemImage: "chevron.left")
            }
            .buttonStyle(.bordered)
            .help("Back to Library")

            VStack(alignment: .leading, spacing: 1) {
                Text(coordinator.documentTitle ?? "")
                    .font(.subheadline.weight(.semibold))
                    .lineLimit(1)
                if coordinator.totalPages > 0 {
                    Text("Page \(coordinator.currentPageIndex + 1) of \(coordinator.totalPages)")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .monospacedDigit()
                }
            }
            .frame(maxWidth: 155, alignment: .leading)

            toolPicker
            quickSwatches
            ColorPicker("Ink color", selection: $coordinator.inkColor, supportsOpacity: false)
                .labelsHidden()
            penSettingsButton
            fingerToggle
            pageMenu

            Spacer(minLength: 6)

            undoRedoButtons
            zoomButtons
            moreMenu

            Button { exportPDF() } label: {
                if isExporting {
                    ProgressView()
                        .controlSize(.small)
                } else {
                    Label("Export", systemImage: "square.and.arrow.up")
                }
            }
            .buttonStyle(.borderedProminent)
            .disabled(isExporting)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
    }

    private var topMenuCompact: some View {
        HStack(spacing: 6) {
            Button { returnToLibrary() } label: {
                Image(systemName: "chevron.left")
            }
            .buttonStyle(.bordered)
            .help("Back to Library")
            .accessibilityLabel("Back to Library")

            toolPicker
            ColorPicker("Ink color", selection: $coordinator.inkColor, supportsOpacity: false)
                .labelsHidden()
            penSettingsButton
            pageMenu

            if coordinator.totalPages > 0 {
                Text("\(coordinator.currentPageIndex + 1)/\(coordinator.totalPages)")
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
            }

            Spacer(minLength: 4)

            undoRedoButtons
            moreMenu

            Button { exportPDF() } label: {
                if isExporting {
                    ProgressView()
                        .controlSize(.small)
                } else {
                    Image(systemName: "square.and.arrow.up")
                }
            }
            .buttonStyle(.borderedProminent)
            .disabled(isExporting)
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
        .frame(width: 210)
    }

    private var quickSwatches: some View {
        HStack(spacing: 5) {
            ForEach(InkPreset.defaults) { preset in
                Button {
                    coordinator.applyPreset(preset)
                } label: {
                    ZStack {
                        Circle()
                            .fill(preset.color.opacity(preset.isHighlighter ? 0.55 : 1.0))
                            .frame(width: 22, height: 22)
                            .overlay(
                                Circle()
                                    .strokeBorder(Color.primary.opacity(0.25), lineWidth: 1)
                            )
                        if preset.isHighlighter {
                            Image(systemName: "highlighter")
                                .font(.system(size: 10, weight: .bold))
                                .foregroundStyle(.black.opacity(0.75))
                        }
                    }
                }
                .buttonStyle(.plain)
                .help(preset.name)
                .accessibilityLabel(preset.name)
            }
        }
    }

    private var penSettingsButton: some View {
        Button { showPenSettings = true } label: {
            Image(systemName: "slider.horizontal.3")
        }
        .buttonStyle(.bordered)
        .help("Pen width, presets, and opacity")
        .accessibilityLabel("Pen settings")
        .popover(isPresented: $showPenSettings) {
            VStack(alignment: .leading, spacing: 14) {
                Text("Pen & Highlighter")
                    .font(.headline)

                HStack(spacing: 10) {
                    ForEach(InkPreset.defaults) { preset in
                        Button {
                            coordinator.applyPreset(preset)
                        } label: {
                            VStack(spacing: 4) {
                                ZStack {
                                    Circle()
                                        .fill(preset.color.opacity(preset.isHighlighter ? 0.55 : 1.0))
                                        .frame(width: 28, height: 28)
                                        .overlay(Circle().strokeBorder(Color.primary.opacity(0.25), lineWidth: 1))
                                    if preset.isHighlighter {
                                        Image(systemName: "highlighter")
                                            .font(.caption2.bold())
                                            .foregroundStyle(.black.opacity(0.8))
                                    }
                                }
                                Text(preset.name)
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                            }
                        }
                        .buttonStyle(.plain)
                    }
                }

                Divider()

                LabeledContent("Width (\(String(format: "%.1f", coordinator.penWidth)) pt)") {
                    Slider(value: $coordinator.penWidth, in: 0.8...18.0)
                        .frame(width: 160)
                }
                LabeledContent("Opacity (\(Int((coordinator.penOpacity * 100).rounded()))%)") {
                    Slider(value: $coordinator.penOpacity, in: 0.15...1.0)
                        .frame(width: 160)
                }
                Toggle(isOn: $coordinator.allowFingerDrawing) {
                    Label("Draw with finger (2 fingers scroll)", systemImage: "hand.draw")
                }
                Text("Apple Pencil writes in Pen mode while 1 finger scrolls. Double-tap Pencil to toggle Pen/Eraser.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
            .padding(16)
            .frame(width: 330)
        }
    }

    private var fingerToggle: some View {
        Toggle(isOn: $coordinator.allowFingerDrawing) {
            Image(systemName: "hand.draw")
        }
        .toggleStyle(.switch)
        .labelsHidden()
        .accessibilityLabel("Draw with finger")
        .help("Draw with finger (off: 1 finger scrolls; on: 1 finger draws, 2 fingers scroll)")
    }

    private var pageMenu: some View {
        Menu {
            Button {
                activeTemplateTarget = .beforeCurrent
            } label: {
                Label("Insert page before current", systemImage: "arrow.up.to.line")
            }
            Button {
                activeTemplateTarget = .afterCurrent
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

    private var moreMenu: some View {
        Menu {
            Button { showImporter = true } label: {
                Label("Import another PDF…", systemImage: "folder")
            }
            Divider()
            Button { coordinator.readerView?.zoom(by: 1.3) } label: {
                Label("Zoom in", systemImage: "plus.magnifyingglass")
            }
            Button { coordinator.readerView?.zoom(by: 1 / 1.3) } label: {
                Label("Zoom out", systemImage: "minus.magnifyingglass")
            }
            Button { coordinator.readerView?.zoomToFit() } label: {
                Label("Fit page width", systemImage: "arrow.up.left.and.arrow.down.right")
            }
            if notebookFolder != nil {
                Divider()
                Button {
                    renameDraft = coordinator.documentTitle ?? ""
                    showRenameAlert = true
                } label: {
                    Label("Rename notebook…", systemImage: "pencil")
                }
            }
            Divider()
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
        .accessibilityLabel("More actions")
    }

    private var undoRedoButtons: some View {
        HStack(spacing: 6) {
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
        HStack(spacing: 6) {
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
            HStack(spacing: 12) {
                Button { showImporter = true } label: {
                    Label("Open PDF", systemImage: "folder")
                }
                .buttonStyle(.borderedProminent)
                Button {
                    activeTemplateTarget = .newNotebook
                } label: {
                    Label("New Blank Notebook", systemImage: "doc.plaintext")
                }
                .buttonStyle(.bordered)
            }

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

    private func returnToLibrary() {
        coordinator.closeDocument()
        documentURL = nil
        notebookFolder = nil
        refreshLibrary()
    }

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
        libraryItems = found.sorted { $0.lastPathComponent.localizedCaseInsensitiveCompare($1.lastPathComponent) == .orderedAscending }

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
        libraryNotebooks = notebooks.sorted { $0.title.localizedCaseInsensitiveCompare($1.title) == .orderedAscending }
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
            presentError(title: "Import failed", message: error.localizedDescription)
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

    private func defaultNotebookTitle() -> String {
        let formatter = DateFormatter()
        formatter.dateFormat = "MMM d, HH:mm"
        return "Notebook — \(formatter.string(from: Date()))"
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
                title: defaultNotebookTitle(),
                initialSlots: [first]
            )
            documentURL = nil
            notebookFolder = folder
            refreshLibrary()
        } catch {
            presentError(title: "Could not create notebook", message: error.localizedDescription)
        }
    }

    private func handleTemplate(target: TemplateTarget, style: PageStyle, size: PageSizeOption) {
        switch target {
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
        guard hasDocument, !isExporting else { return }
        isExporting = true
        coordinator.flushSave()
        let ink = coordinator.ink
        let source = documentURL
        let title = coordinator.documentTitle
        let slots = coordinator.slots
        // Flattening large files happens off the main thread; the Rust
        // document is mutex-protected so concurrent reads are safe.
        DispatchQueue.global(qos: .userInitiated).async {
            do {
                let out = try PDFExporter.export(source: source, title: title, slots: slots, ink: ink)
                DispatchQueue.main.async {
                    isExporting = false
                    exportedPDF = ExportedPDF(url: out)
                }
            } catch {
                DispatchQueue.main.async {
                    isExporting = false
                    presentError(title: "Export failed", message: error.localizedDescription)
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
