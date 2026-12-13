import PDFKit
import SwiftUI
import UniformTypeIdentifiers
import UIKit

struct LibraryNotebook: Identifiable {
    let url: URL            // manifest URL inside the notebook folder
    let title: String
    let pageCount: Int
    let modifiedDate: Date
    var id: URL { url }
}

struct LibraryPDF: Identifiable {
    let url: URL            // imported PDF file URL
    let manifestURL: URL    // companion .pages.json manifest
    let title: String
    let pageCount: Int?
    let modifiedDate: Date
    var id: URL { url }
}

struct ExportedPDF: Identifiable {
    let id = UUID()
    let url: URL
}

enum RenameTarget {
    case currentDocument
    case libraryNotebook(LibraryNotebook)
    case libraryPDF(LibraryPDF)

    var alertTitle: String {
        switch self {
        case .currentDocument: return "Rename"
        case .libraryNotebook: return "Rename Notebook"
        case .libraryPDF: return "Rename PDF"
        }
    }

    var currentTitle: String {
        switch self {
        case .currentDocument: return ""
        case .libraryNotebook(let item): return item.title
        case .libraryPDF(let item): return item.title
        }
    }
}

struct ContentView: View {
    @Environment(\.scenePhase) private var scenePhase
    @StateObject private var coordinator = InkCoordinator()
    @State private var documentURL: URL?
    @State private var notebookFolder: URL?
    @State private var libraryPDFs: [LibraryPDF] = []
    @State private var libraryNotebooks: [LibraryNotebook] = []
    @State private var librarySearch = ""
    @State private var showImporter = false
    @State private var showPenSettings = false
    @State private var showPageJump = false
    @State private var pageJumpInput = ""
    @State private var renameTarget: RenameTarget?
    @State private var renameDraft = ""
    @State private var activeTemplateTarget: TemplateTarget?
    @State private var exportedPDF: ExportedPDF?
    @State private var isExporting = false
    @State private var alertTitle = "Error"
    @State private var alertMessage: String?

    private var hasDocument: Bool { documentURL != nil || notebookFolder != nil }

    private var filteredNotebooks: [LibraryNotebook] {
        let q = librarySearch.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty else { return libraryNotebooks }
        return libraryNotebooks.filter { $0.title.localizedCaseInsensitiveContains(q) }
    }

    private var filteredPDFs: [LibraryPDF] {
        let q = librarySearch.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty else { return libraryPDFs }
        return libraryPDFs.filter { $0.title.localizedCaseInsensitiveContains(q) }
    }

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
                TemplatePickerView(title: target.sheetTitle, showsNameField: target.showsNameField) { name, style, size in
                    handleTemplate(target: target, name: name, style: style, size: size)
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
            .alert(renameTarget?.alertTitle ?? "Rename", isPresented: Binding(
                get: { renameTarget != nil },
                set: { if !$0 { renameTarget = nil } }
            )) {
                TextField("Title", text: $renameDraft)
                Button("Cancel", role: .cancel) { renameTarget = nil }
                Button("Save") { applyRename() }
            }
            .onAppear { refreshLibrary() }
        }
    }

    private func presentError(title: String, message: String) {
        alertTitle = title
        alertMessage = message
    }

    private func beginRename(_ target: RenameTarget) {
        switch target {
        case .currentDocument:
            renameDraft = coordinator.documentTitle ?? ""
        case .libraryNotebook(let item):
            renameDraft = item.title
        case .libraryPDF(let item):
            renameDraft = item.title
        }
        renameTarget = target
    }

    private func applyRename() {
        guard let target = renameTarget else { return }
        let trimmed = renameDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        renameTarget = nil
        guard !trimmed.isEmpty else { return }
        switch target {
        case .currentDocument:
            coordinator.renameCurrentDocument(to: trimmed)
        case .libraryNotebook(let item):
            InkCoordinator.renameManifest(at: item.url, pdfURL: nil, to: trimmed)
        case .libraryPDF(let item):
            InkCoordinator.renameManifest(at: item.manifestURL, pdfURL: item.url, to: trimmed)
        }
        refreshLibrary()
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
            Text("Prink")
                .font(.headline)
            Spacer()
            Button {
                activeTemplateTarget = .newNotebook
            } label: {
                Label("New Notebook", systemImage: "note.text.badge.plus")
            }
            .buttonStyle(.bordered)
            Button { showImporter = true } label: {
                Label("Open PDF", systemImage: "folder")
            }
            .buttonStyle(.borderedProminent)
        }
        .padding(.horizontal, 14)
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
                Button { beginRename(.currentDocument) } label: {
                    HStack(spacing: 4) {
                        Text(coordinator.documentTitle ?? "")
                            .font(.subheadline.weight(.semibold))
                            .lineLimit(1)
                        Image(systemName: "pencil")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                }
                .buttonStyle(.plain)
                .help("Tap to rename")

                if coordinator.totalPages > 0 {
                    pageJumpButton(compact: false)
                }
            }
            .frame(maxWidth: 170, alignment: .leading)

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
                pageJumpButton(compact: true)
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

    private func pageJumpButton(compact: Bool) -> some View {
        Button {
            pageJumpInput = "\(coordinator.currentPageIndex + 1)"
            showPageJump = true
        } label: {
            if compact {
                Text("\(coordinator.currentPageIndex + 1)/\(coordinator.totalPages)")
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
            } else {
                Text("Page \(coordinator.currentPageIndex + 1) of \(coordinator.totalPages)")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
            }
        }
        .buttonStyle(.plain)
        .help("Jump to page")
        .popover(isPresented: $showPageJump) {
            VStack(alignment: .leading, spacing: 12) {
                Text("Go to Page")
                    .font(.headline)

                HStack(spacing: 8) {
                    Button {
                        let target = max(0, coordinator.currentPageIndex - 1)
                        coordinator.scrollToPage(target)
                        pageJumpInput = "\(target + 1)"
                    } label: {
                        Image(systemName: "chevron.up")
                    }
                    .buttonStyle(.bordered)
                    .disabled(coordinator.currentPageIndex <= 0)

                    TextField("Page", text: $pageJumpInput)
                        .textFieldStyle(.roundedBorder)
                        .keyboardType(.numberPad)
                        .frame(width: 72)
                        .multilineTextAlignment(.center)
                        .onSubmit { jumpToInputPage() }

                    Text("of \(coordinator.totalPages)")
                        .foregroundStyle(.secondary)
                        .monospacedDigit()

                    Button("Go") { jumpToInputPage() }
                        .buttonStyle(.borderedProminent)

                    Button {
                        let target = min(coordinator.totalPages - 1, coordinator.currentPageIndex + 1)
                        coordinator.scrollToPage(target)
                        pageJumpInput = "\(target + 1)"
                    } label: {
                        Image(systemName: "chevron.down")
                    }
                    .buttonStyle(.bordered)
                    .disabled(coordinator.currentPageIndex >= coordinator.totalPages - 1)
                }

                if coordinator.totalPages > 1 {
                    Slider(
                        value: Binding(
                            get: { Double(coordinator.currentPageIndex + 1) },
                            set: { newValue in
                                let target = max(0, min(coordinator.totalPages - 1, Int(newValue.rounded()) - 1))
                                pageJumpInput = "\(target + 1)"
                                coordinator.scrollToPage(target)
                            }
                        ),
                        in: 1...Double(coordinator.totalPages),
                        step: 1
                    )
                }
            }
            .padding(16)
            .frame(width: 280)
        }
    }

    private func jumpToInputPage() {
        guard let num = Int(pageJumpInput.trimmingCharacters(in: .whitespacesAndNewlines)),
              coordinator.totalPages > 0 else { return }
        let clamped = max(1, min(coordinator.totalPages, num))
        coordinator.scrollToPage(clamped - 1)
        showPageJump = false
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
                Text("Tip: Hold Apple Pencil still at the end of a line to snap it straight. Double-tap Pencil to toggle Pen/Eraser.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
            .padding(16)
            .frame(width: 340)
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
            if let currentStyle = coordinator.currentBlankPageStyle {
                Divider()
                Menu {
                    ForEach(PageStyle.allCases) { style in
                        Button {
                            coordinator.changeCurrentBlankPageStyle(style)
                        } label: {
                            if style == currentStyle {
                                Label(style.displayName, systemImage: "checkmark")
                            } else {
                                Label(style.displayName, systemImage: style.symbolName)
                            }
                        }
                    }
                } label: {
                    Label("Change page style", systemImage: "rectangle.grid.2x2")
                }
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
        .help("Add, style, or delete pages")
        .accessibilityLabel("Pages menu")
    }

    private var moreMenu: some View {
        Menu {
            Button { beginRename(.currentDocument) } label: {
                Label(notebookFolder != nil ? "Rename notebook…" : "Rename document…", systemImage: "pencil")
            }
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
                .keyboardShortcut("z", modifiers: .command)
                .help("Undo (⌘Z)")
            Button { coordinator.redo() } label: { Image(systemName: "arrow.uturn.forward") }
                .disabled(!coordinator.canRedo)
                .keyboardShortcut("z", modifiers: [.command, .shift])
                .help("Redo (⇧⌘Z)")
        }
        .buttonStyle(.bordered)
    }

    private var zoomButtons: some View {
        HStack(spacing: 6) {
            Button { coordinator.readerView?.zoom(by: 1.3) } label: { Image(systemName: "plus.magnifyingglass") }
                .keyboardShortcut("=", modifiers: .command)
                .help("Zoom in (⌘+)")
            Button { coordinator.readerView?.zoom(by: 1 / 1.3) } label: { Image(systemName: "minus.magnifyingglass") }
                .keyboardShortcut("-", modifiers: .command)
                .help("Zoom out (⌘-)")
            Button { coordinator.readerView?.zoomToFit() } label: { Image(systemName: "arrow.up.left.and.arrow.down.right") }
                .keyboardShortcut("0", modifiers: .command)
                .help("Fit page width (⌘0)")
        }
        .buttonStyle(.bordered)
    }

    // MARK: - Library

    private var libraryView: some View {
        Group {
            if libraryNotebooks.isEmpty && libraryPDFs.isEmpty {
                emptyLibraryView
            } else {
                populatedLibraryView
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color(uiColor: .systemGroupedBackground))
    }

    private var emptyLibraryView: some View {
        VStack(spacing: 22) {
            Image(systemName: "doc.richtext")
                .font(.system(size: 72))
                .foregroundStyle(.secondary)
            Text("Open a PDF or start a blank notebook to take notes with Apple Pencil.")
                .multilineTextAlignment(.center)
                .foregroundStyle(.secondary)
                .frame(maxWidth: 460)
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
        }
        .padding()
    }

    private var populatedLibraryView: some View {
        VStack(spacing: 0) {
            if libraryNotebooks.count + libraryPDFs.count >= 2 {
                HStack(spacing: 8) {
                    Image(systemName: "magnifyingglass")
                        .foregroundStyle(.secondary)
                    TextField("Search notebooks and PDFs", text: $librarySearch)
                        .textFieldStyle(.plain)
                    if !librarySearch.isEmpty {
                        Button { librarySearch = "" } label: {
                            Image(systemName: "xmark.circle.fill")
                                .foregroundStyle(.secondary)
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
                .background(Color(uiColor: .secondarySystemGroupedBackground))
                .clipShape(RoundedRectangle(cornerRadius: 10))
                .frame(maxWidth: 680)
                .padding(.horizontal, 20)
                .padding(.top, 14)
                .padding(.bottom, 4)
            }

            List {
                if !filteredNotebooks.isEmpty {
                    Section("Notebooks") {
                        ForEach(filteredNotebooks) { item in
                            Button {
                                openNotebook(manifestURL: item.url)
                            } label: {
                                HStack(spacing: 12) {
                                    Image(systemName: "note.text")
                                        .font(.title3)
                                        .foregroundStyle(Color.accentColor)
                                        .frame(width: 28)
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(item.title)
                                            .font(.body.weight(.medium))
                                            .foregroundStyle(.primary)
                                        Text("\(pageCountLabel(item.pageCount)) · \(formattedDate(item.modifiedDate))")
                                            .font(.caption)
                                            .foregroundStyle(.secondary)
                                    }
                                    Spacer()
                                    Image(systemName: "chevron.right")
                                        .font(.caption.weight(.semibold))
                                        .foregroundStyle(.tertiary)
                                }
                                .padding(.vertical, 2)
                            }
                            .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                                Button(role: .destructive) { deleteNotebook(item) } label: {
                                    Label("Delete", systemImage: "trash")
                                }
                                Button { beginRename(.libraryNotebook(item)) } label: {
                                    Label("Rename", systemImage: "pencil")
                                }
                                .tint(.blue)
                            }
                            .contextMenu {
                                Button { beginRename(.libraryNotebook(item)) } label: {
                                    Label("Rename notebook…", systemImage: "pencil")
                                }
                                Button(role: .destructive) { deleteNotebook(item) } label: {
                                    Label("Delete notebook", systemImage: "trash")
                                }
                            }
                        }
                    }
                }

                if !filteredPDFs.isEmpty {
                    Section("PDFs") {
                        ForEach(filteredPDFs) { item in
                            Button {
                                openExisting(item.url)
                            } label: {
                                HStack(spacing: 12) {
                                    Image(systemName: "doc.text.fill")
                                        .font(.title3)
                                        .foregroundStyle(.red.opacity(0.85))
                                        .frame(width: 28)
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(item.title)
                                            .font(.body.weight(.medium))
                                            .foregroundStyle(.primary)
                                        let meta = item.pageCount.map { "\(pageCountLabel($0)) · " } ?? ""
                                        Text("\(meta)\(formattedDate(item.modifiedDate))")
                                            .font(.caption)
                                            .foregroundStyle(.secondary)
                                    }
                                    Spacer()
                                    Image(systemName: "chevron.right")
                                        .font(.caption.weight(.semibold))
                                        .foregroundStyle(.tertiary)
                                }
                                .padding(.vertical, 2)
                            }
                            .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                                Button(role: .destructive) { deleteImportedPDF(item.url) } label: {
                                    Label("Delete", systemImage: "trash")
                                }
                                Button { beginRename(.libraryPDF(item)) } label: {
                                    Label("Rename", systemImage: "pencil")
                                }
                                .tint(.blue)
                            }
                            .contextMenu {
                                Button { beginRename(.libraryPDF(item)) } label: {
                                    Label("Rename PDF…", systemImage: "pencil")
                                }
                                Button(role: .destructive) { deleteImportedPDF(item.url) } label: {
                                    Label("Delete PDF and its notes", systemImage: "trash")
                                }
                            }
                        }
                    }
                }

                if filteredNotebooks.isEmpty && filteredPDFs.isEmpty && !librarySearch.isEmpty {
                    Section {
                        Text("No matches for \"\(librarySearch)\"")
                            .foregroundStyle(.secondary)
                    }
                }
            }
            .listStyle(.insetGrouped)
            .frame(maxWidth: 720)
        }
    }

    private func pageCountLabel(_ count: Int) -> String {
        count == 1 ? "1 page" : "\(count) pages"
    }

    private func formattedDate(_ date: Date) -> String {
        let formatter = RelativeDateTimeFormatter()
        formatter.unitsStyle = .short
        return formatter.localizedString(for: date, relativeTo: Date())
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

    private func latestModifiedDate(for urls: [URL]) -> Date {
        var latest = Date.distantPast
        for u in urls {
            if let values = try? u.resourceValues(forKeys: [.contentModificationDateKey]),
               let date = values.contentModificationDate,
               date > latest {
                latest = date
            }
        }
        return latest == .distantPast ? Date() : latest
    }

    private func refreshLibrary() {
        var foundPDFs: [LibraryPDF] = []
        if let enumerator = FileManager.default.enumerator(at: libraryDirectory(), includingPropertiesForKeys: [.contentModificationDateKey]) {
            for case let url as URL in enumerator where url.pathExtension.lowercased() == "pdf" {
                let manifestURL = pdfManifestURL(for: url)
                let inkURL = sidecarURL(for: url)
                var title = url.deletingPathExtension().lastPathComponent
                var pageCount: Int?
                if let data = try? Data(contentsOf: manifestURL),
                   let manifest = try? JSONDecoder().decode(NotebookManifest.self, from: data) {
                    title = manifest.title
                    pageCount = manifest.slots.count
                }
                let modified = latestModifiedDate(for: [url, manifestURL, inkURL])
                foundPDFs.append(LibraryPDF(url: url, manifestURL: manifestURL, title: title,
                                            pageCount: pageCount, modifiedDate: modified))
            }
        }
        libraryPDFs = foundPDFs.sorted { $0.modifiedDate > $1.modifiedDate }

        var notebooks: [LibraryNotebook] = []
        if let enumerator = FileManager.default.enumerator(at: notebooksDirectory(), includingPropertiesForKeys: [.contentModificationDateKey]) {
            for case let url as URL in enumerator where url.lastPathComponent == "notebook.pages.json" {
                var title = "Notebook"
                var pageCount = 1
                if let data = try? Data(contentsOf: url),
                   let manifest = try? JSONDecoder().decode(NotebookManifest.self, from: data) {
                    title = manifest.title
                    pageCount = max(1, manifest.slots.count)
                }
                let inkURL = url.deletingLastPathComponent().appendingPathComponent("notebook.ink")
                let modified = latestModifiedDate(for: [url, inkURL])
                notebooks.append(LibraryNotebook(url: url, title: title, pageCount: pageCount, modifiedDate: modified))
            }
        }
        libraryNotebooks = notebooks.sorted { $0.modifiedDate > $1.modifiedDate }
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
            title: url.deletingPathExtension().lastPathComponent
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

    private func createNotebook(name: String, style: PageStyle, size: PageSizeOption) {
        do {
            let fm = FileManager.default
            let folder = notebooksDirectory().appendingPathComponent(UUID().uuidString, isDirectory: true)
            try fm.createDirectory(at: folder, withIntermediateDirectories: true)
            let first = PageSlot.blank(key: PageSlot.firstBlankKey, style: style,
                                       width: Double(size.size.width), height: Double(size.size.height))
            let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
            let finalTitle = trimmed.isEmpty ? defaultNotebookTitle() : trimmed
            coordinator.prepareDocument(
                pdfURL: nil,
                sidecarURL: folder.appendingPathComponent("notebook.ink"),
                manifestURL: folder.appendingPathComponent("notebook.pages.json"),
                title: finalTitle,
                initialSlots: [first]
            )
            documentURL = nil
            notebookFolder = folder
            refreshLibrary()
        } catch {
            presentError(title: "Could not create notebook", message: error.localizedDescription)
        }
    }

    private func handleTemplate(target: TemplateTarget, name: String, style: PageStyle, size: PageSizeOption) {
        switch target {
        case .newNotebook:
            createNotebook(name: name, style: style, size: size)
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
