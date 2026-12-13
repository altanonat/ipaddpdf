import SwiftUI
import UniformTypeIdentifiers
import UIKit

struct ContentView: View {
    @StateObject private var coordinator = InkCoordinator()
    @State private var documentURL: URL?
    @State private var libraryItems: [URL] = []
    @State private var showImporter = false
    @State private var exportURL: URL?
    @State private var showShare = false
    @State private var exportError: String?

    var body: some View {
        let _ = coordinator.revision  // refresh undo/redo enable-state
        NavigationStack {
            Group {
                if let documentURL {
                    ReaderView(documentURL: documentURL, coordinator: coordinator)
                        .ignoresSafeArea(edges: .bottom)
                } else {
                    libraryView
                }
            }
            .navigationTitle(documentURL?.lastPathComponent ?? "PDF Reader")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { toolbarContent }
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

    // MARK: - Toolbar

    @ToolbarContentBuilder
    private var toolbarContent: some ToolbarContent {
        ToolbarItemGroup(placement: .topBarLeading) {
            Button { showImporter = true } label: {
                Label("Open PDF", systemImage: "folder")
            }
            if documentURL != nil {
                Picker("Tool", selection: $coordinator.tool) {
                    ForEach(InkTool.allCases, id: \.self) { tool in
                        Text(tool.rawValue).tag(tool)
                    }
                }
                .pickerStyle(.segmented)
                .frame(width: 270)

                ColorPicker("Ink color", selection: $coordinator.inkColor, supportsOpacity: false)
                    .labelsHidden()

                Slider(value: $coordinator.penWidth, in: 0.8...10.0)
                    .frame(width: 100)
                    .disabled(coordinator.tool != .pen)
                    .accessibilityLabel("Pen width")

                Slider(value: $coordinator.penOpacity, in: 0.15...1.0)
                    .frame(width: 80)
                    .disabled(coordinator.tool != .pen)
                    .accessibilityLabel("Pen opacity")

                Toggle(isOn: $coordinator.allowFingerDrawing) {
                    Image(systemName: "hand.draw")
                }
                .toggleStyle(.button)
                .help("Draw with finger (when off: finger scrolls, pencil draws)")
                .accessibilityLabel("Draw with finger")
            }
        }
        ToolbarItemGroup(placement: .topBarTrailing) {
            if documentURL != nil {
                Button { coordinator.undo() } label: { Image(systemName: "arrow.uturn.backward") }
                    .disabled(!coordinator.canUndo)
                Button { coordinator.redo() } label: { Image(systemName: "arrow.uturn.forward") }
                    .disabled(!coordinator.canRedo)
                Button { coordinator.readerView?.zoom(by: 1.3) } label: { Image(systemName: "plus.magnifyingglass") }
                Button { coordinator.readerView?.zoom(by: 1 / 1.3) } label: { Image(systemName: "minus.magnifyingglass") }
                Button { coordinator.readerView?.zoomToFit() } label: { Image(systemName: "arrow.up.left.and.arrow.down.right") }
                Menu {
                    Button(role: .destructive) { coordinator.clearCurrentPage() } label: {
                        Label("Clear notes on current page", systemImage: "trash")
                    }
                    Button { exportPDF() } label: {
                        Label("Export PDF with notes", systemImage: "square.and.arrow.up")
                    }
                } label: {
                    Image(systemName: "ellipsis.circle")
                } primaryAction: { exportPDF() }
            }
        }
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

            if !libraryItems.isEmpty {
                Divider().frame(maxWidth: 520)
                Text("Library").font(.headline)
                List(libraryItems, id: \.self) { url in
                    Button {
                        openExisting(url)
                    } label: {
                        Label(url.lastPathComponent, systemImage: "doc.text")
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

    private func sidecarURL(for pdfURL: URL) -> URL {
        pdfURL.deletingPathExtension().appendingPathExtension("ink")
    }

    private func refreshLibrary() {
        let dir = libraryDirectory()
        guard let enumerator = FileManager.default.enumerator(at: dir, includingPropertiesForKeys: nil) else {
            libraryItems = []
            return
        }
        var found: [URL] = []
        for case let url as URL in enumerator {
            if url.pathExtension.lowercased() == "pdf" { found.append(url) }
        }
        libraryItems = found.sorted { $0.lastPathComponent < $1.lastPathComponent }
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
        coordinator.prepareInk(sidecarURL: sidecarURL(for: url))
        documentURL = url
    }

    // MARK: - Export

    private func exportPDF() {
        guard let documentURL else { return }
        let ink = coordinator.ink
        let source = documentURL
        // Flattening large files happens off the main thread; the Rust
        // document is mutex-protected so concurrent reads are safe.
        DispatchQueue.global(qos: .userInitiated).async {
            do {
                let out = try PDFExporter.export(source: source, ink: ink)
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
