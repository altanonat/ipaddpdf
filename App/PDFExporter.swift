import Foundation
import PDFKit
import UIKit

enum PDFExportError: LocalizedError {
    case cannotOpenSource
    case noPages
    case cannotCreateContext
    case emptyOutput

    var errorDescription: String? {
        switch self {
        case .cannotOpenSource: return "The source PDF could not be opened."
        case .noPages: return "There are no pages to export."
        case .cannotCreateContext: return "A PDF context could not be created for the export."
        case .emptyOutput: return "The export produced an empty file."
        }
    }
}

/// Flattens a document (PDF pages and/or blank pages) into a brand-new PDF:
/// every page is redrawn with CoreGraphics (`PDFPage.draw` for PDF pages,
/// the template paths for blank pages), then each stroke is filled as a
/// variable-width outline.
///
/// Note on PDFKit coordinates: `PDFPage.draw(with: .cropBox, to:)` already
/// applies both `-cropBox.origin` and `page.rotation`, painting the upright
/// displayed page into `(0, 0, displaySize.width, displaySize.height)` in
/// Quartz bottom-left user space (and includes existing annotations when
/// `displaysAnnotations` is true). Ink is stored in upright display points
/// (origin top-left, y down), so flipping y via `displayToPDF(..., rotation: 0)`
/// aligns strokes identically across 0/90/180/270° pages and non-zero crop boxes.
enum PDFExporter {
    static func export(source: URL?, title: String? = nil, slots: [PageSlot], ink: RustInkDocument) throws -> URL {
        guard !slots.isEmpty else { throw PDFExportError.noPages }
        let document: PDFDocument?
        if let source {
            guard let opened = PDFDocument(url: source) else {
                throw PDFExportError.cannotOpenSource
            }
            document = opened
        } else {
            document = nil
        }

        let fileManager = FileManager.default
        let exportsDir = fileManager.urls(for: .documentDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Exports", isDirectory: true)
        try fileManager.createDirectory(at: exportsDir, withIntermediateDirectories: true)

        let rawBaseName: String
        if let source {
            rawBaseName = source.deletingPathExtension().lastPathComponent
        } else if let title, !title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            rawBaseName = title
        } else {
            rawBaseName = "Notebook"
        }
        let safeBaseName = sanitizeFilename(rawBaseName)
        let outputURL = exportsDir.appendingPathComponent("\(safeBaseName)_annotated.pdf")
        if fileManager.fileExists(atPath: outputURL.path) {
            try fileManager.removeItem(at: outputURL)
        }

        guard let consumer = CGDataConsumer(url: outputURL as CFURL) else {
            throw PDFExportError.cannotCreateContext
        }
        var initialMediaBox = CGRect(origin: .zero, size: displayedSize(for: slots[0], document: document))
        let docInfo: [String: Any] = [
            kCGPDFContextTitle as String: "\(rawBaseName) — annotated",
            kCGPDFContextCreator as String: "Prink"
        ]
        guard let context = CGContext(consumer: consumer, mediaBox: &initialMediaBox, docInfo as CFDictionary) else {
            throw PDFExportError.cannotCreateContext
        }

        for slot in slots {
            switch slot {
            case .pdf(let pdfIndex):
                guard let document, let page = document.page(at: pdfIndex) else { continue }
                let size = displayedSize(for: page)
                var pageRect = CGRect(origin: .zero, size: size)
                let boxData = Data(bytes: &pageRect, count: MemoryLayout<CGRect>.size) as CFData
                let info: [String: Any] = [
                    kCGPDFContextMediaBox as String: boxData
                ]
                context.beginPDFPage(info as CFDictionary)
                context.saveGState()
                context.setFillColor(UIColor.white.cgColor)
                context.fill(pageRect)
                // `PDFPage.draw(with: .cropBox, to:)` applies page rotation,
                // cropBox translation, and renders page annotations automatically.
                page.draw(with: .cropBox, to: context)
                context.restoreGState()
                drawInk(pageKey: UInt32(pdfIndex), ink: ink, displaySize: size, into: context)
                context.endPDFPage()

            case .blank(let key, let style, let width, let height):
                let size = CGSize(width: width, height: height)
                var pageRect = CGRect(origin: .zero, size: size)
                let boxData = Data(bytes: &pageRect, count: MemoryLayout<CGRect>.size) as CFData
                let info: [String: Any] = [
                    kCGPDFContextMediaBox as String: boxData
                ]
                context.beginPDFPage(info as CFDictionary)
                context.setFillColor(UIColor.white.cgColor)
                context.fill(pageRect)
                drawTemplate(style: style, size: size, into: context)
                drawInk(pageKey: key, ink: ink, displaySize: size, into: context)
                context.endPDFPage()
            }
        }
        context.closePDF()

        guard let values = try? outputURL.resourceValues(forKeys: [.fileSizeKey]),
              (values.fileSize ?? 0) > 0 else {
            throw PDFExportError.emptyOutput
        }
        return outputURL
    }

    static func displayedSize(for page: PDFPage) -> CGSize {
        let box = page.bounds(for: .cropBox)
        let r = ((page.rotation % 360) + 360) % 360
        if r == 90 || r == 270 {
            return CGSize(width: box.height, height: box.width)
        }
        return box.size
    }

    private static func displayedSize(for slot: PageSlot, document: PDFDocument?) -> CGSize {
        switch slot {
        case .pdf(let index):
            guard let document, let page = document.page(at: index) else {
                return CGSize(width: 612, height: 792)
            }
            return displayedSize(for: page)
        case .blank(_, _, let width, let height):
            return CGSize(width: width, height: height)
        }
    }

    private static func sanitizeFilename(_ name: String) -> String {
        let invalid = CharacterSet(charactersIn: "/:\\?%*|\"<>")
        let cleaned = name
            .components(separatedBy: invalid)
            .joined(separator: "_")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return cleaned.isEmpty ? "Notebook" : cleaned
    }

    /// Draws a blank-page template. Template paths live in display
    /// coordinates (origin top-left); flip the context so they land
    /// correctly in Quartz's bottom-left user space.
    private static func drawTemplate(style: PageStyle, size: CGSize, into context: CGContext) {
        let drawing = TemplateRenderer.drawing(style: style, size: size)
        context.saveGState()
        context.translateBy(x: 0, y: size.height)
        context.scaleBy(x: 1, y: -1)
        context.setStrokeColor(TemplateRenderer.lineColor.cgColor)
        context.setLineWidth(0.75)
        context.addPath(drawing.stroke)
        context.strokePath()
        context.setFillColor(TemplateRenderer.lineColor.cgColor)
        context.addPath(drawing.fill)
        context.fillPath()
        context.restoreGState()
    }

    private static func drawInk(pageKey: UInt32, ink: RustInkDocument, displaySize: CGSize, into context: CGContext) {
        let ids = ink.pageStrokeIDs(page: pageKey)
        guard !ids.isEmpty else { return }
        let pageRect = CGRect(origin: .zero, size: displaySize)

        for id in ids {
            guard let data = ink.strokeData(id: id) else { continue }
            var xs = data.xs
            var ys = data.ys
            // Both PDF pages (via `page.draw`) and blank pages are upright in
            // `(0, 0, displaySize.width, displaySize.height)` with y pointing up.
            RustInkDocument.displayToPDF(xs: &xs, ys: &ys,
                                         pageWidth: Float(displaySize.width),
                                         pageHeight: Float(displaySize.height),
                                         rotationDegrees: 0)
            let path = InkCanvasView.variableWidthPath(xs: xs, ys: ys, widths: data.widths)
            context.saveGState()
            context.clip(to: pageRect)
            if data.opacity < 0.999 {
                // Transparency layer prevents double-blending where a
                // semi-transparent highlighter stroke crosses itself or joins.
                context.setAlpha(CGFloat(data.opacity))
                context.beginTransparencyLayer(in: pageRect, auxiliaryInfo: nil)
                context.setFillColor(data.color.withAlphaComponent(1.0).cgColor)
                context.addPath(path)
                context.fillPath()
                context.endTransparencyLayer()
            } else {
                context.setFillColor(data.color.withAlphaComponent(1.0).cgColor)
                context.addPath(path)
                context.fillPath()
            }
            context.restoreGState()
        }
    }
}
