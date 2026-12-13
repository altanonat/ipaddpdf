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
/// the template paths for blank pages), original annotations are repainted,
/// then each stroke is filled as a variable-width outline — converted from
/// display coordinates to native PDF space by the Rust core
/// (`prink_display_to_pdf`), which handles 0/90/180/270° page rotation.
///
/// The result is a self-contained PDF that renders identically in any
/// viewer (no annotation-object compatibility surprises).
enum PDFExporter {
    static func export(source: URL?, slots: [PageSlot], ink: RustInkDocument) throws -> URL {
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
        let baseName = source?.deletingPathExtension().lastPathComponent ?? "Notebook"
        let outputURL = exportsDir.appendingPathComponent("\(baseName)_annotated.pdf")
        if fileManager.fileExists(atPath: outputURL.path) {
            try fileManager.removeItem(at: outputURL)
        }

        guard let consumer = CGDataConsumer(url: outputURL as CFURL) else {
            throw PDFExportError.cannotCreateContext
        }
        var mediaBox = CGRect(origin: .zero, size: nativeSize(for: slots[0], document: document))
        guard let context = CGContext(consumer: consumer, mediaBox: &mediaBox, nil) else {
            throw PDFExportError.cannotCreateContext
        }

        for (slotIndex, slot) in slots.enumerated() {
            switch slot {
            case .pdf(let pdfIndex):
                guard let document, let page = document.page(at: pdfIndex) else { continue }
                let displayBox = page.bounds(for: .cropBox)
                let rotation = page.rotation
                let native = nativeSize(displaySize: displayBox.size, rotation: rotation)
                let originX = displayBox.minX
                let originY = displayBox.minY

                let info: [String: Any] = [
                    kCGPDFContextMediaBox as String: [NSNumber(value: Double(originX)), NSNumber(value: Double(originY)), NSNumber(value: Double(originX + native.width)), NSNumber(value: Double(originY + native.height))] as CFArray,
                    kCGPDFContextTitle as String: (slotIndex == 0 ? "\(baseName) — annotated" : "")
                ]
                context.beginPDFPage(info as CFDictionary)
                page.draw(with: .cropBox, to: context)
                for annotation in page.annotations {
                    annotation.draw(with: .cropBox, in: context)
                }
                drawInk(pageKey: UInt32(pdfIndex), ink: ink, nativeSize: native,
                        originX: originX, originY: originY, rotation: rotation, into: context)
                context.endPDFPage()

            case .blank(let key, let style, let width, let height):
                let size = CGSize(width: width, height: height)
                let info: [String: Any] = [
                    kCGPDFContextMediaBox as String: [NSNumber(value: 0.0), NSNumber(value: 0.0), NSNumber(value: Double(width)), NSNumber(value: Double(height))] as CFArray,
                    kCGPDFContextTitle as String: (slotIndex == 0 ? "\(baseName) — annotated" : "")
                ]
                context.beginPDFPage(info as CFDictionary)
                context.setFillColor(UIColor.white.cgColor)
                context.fill(CGRect(origin: .zero, size: size))
                drawTemplate(style: style, size: size, into: context)
                drawInk(pageKey: key, ink: ink, nativeSize: size,
                        originX: 0, originY: 0, rotation: 0, into: context)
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

    private static func nativeSize(for slot: PageSlot, document: PDFDocument?) -> CGSize {
        switch slot {
        case .pdf(let index):
            guard let document, let page = document.page(at: index) else {
                return CGSize(width: 612, height: 792)
            }
            return nativeSize(displaySize: page.bounds(for: .cropBox).size, rotation: page.rotation)
        case .blank(_, _, let width, let height):
            return CGSize(width: width, height: height)
        }
    }

    private static func nativeSize(displaySize: CGSize, rotation: Int) -> CGSize {
        let r = ((rotation % 360) + 360) % 360
        if r == 90 || r == 270 {
            return CGSize(width: displaySize.height, height: displaySize.width)
        }
        return displaySize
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

    private static func drawInk(pageKey: UInt32, ink: RustInkDocument, nativeSize: CGSize,
                                originX: CGFloat, originY: CGFloat, rotation: Int, into context: CGContext) {
        let ids = ink.pageStrokeIDs(page: pageKey)
        guard !ids.isEmpty else { return }
        let pageRect = CGRect(x: originX, y: originY, width: nativeSize.width, height: nativeSize.height)

        for id in ids {
            guard let data = ink.strokeData(id: id) else { continue }
            var xs = data.xs
            var ys = data.ys
            RustInkDocument.displayToPDF(xs: &xs, ys: &ys,
                                         pageWidth: Float(nativeSize.width),
                                         pageHeight: Float(nativeSize.height),
                                         rotationDegrees: Int32(rotation))
            for i in xs.indices {
                xs[i] += Float(originX)
                ys[i] += Float(originY)
            }
            let path = InkCanvasView.variableWidthPath(xs: xs, ys: ys, widths: data.widths)
            context.saveGState()
            context.clip(to: pageRect)
            context.setFillColor(data.color.withAlphaComponent(CGFloat(data.opacity)).cgColor)
            context.addPath(path)
            context.fillPath()
            context.restoreGState()
        }
    }
}
