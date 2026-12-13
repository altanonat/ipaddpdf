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
        case .noPages: return "The source PDF has no pages."
        case .cannotCreateContext: return "A PDF context could not be created for the export."
        case .emptyOutput: return "The export produced an empty file."
        }
    }
}

/// Flattens the Rust ink into a brand-new PDF: every page is redrawn with
/// CoreGraphics (`PDFPage.draw`), original annotations are repainted, then
/// each stroke is filled as a variable-width outline — converted from
/// display coordinates to native PDF space by the Rust core
/// (`prink_display_to_pdf`), which handles 0/90/180/270° page rotation.
///
/// The result is a self-contained PDF that renders identically in any
/// viewer (no annotation-object compatibility surprises).
enum PDFExporter {
    static func export(source: URL, ink: RustInkDocument) throws -> URL {
        guard let document = PDFDocument(url: source) else {
            throw PDFExportError.cannotOpenSource
        }
        guard document.pageCount > 0, let firstPage = document.page(at: 0) else {
            throw PDFExportError.noPages
        }

        let fileManager = FileManager.default
        let exportsDir = fileManager.urls(for: .documentDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Exports", isDirectory: true)
        try fileManager.createDirectory(at: exportsDir, withIntermediateDirectories: true)
        let baseName = source.deletingPathExtension().lastPathComponent
        let outputURL = exportsDir.appendingPathComponent("\(baseName)_annotated.pdf")
        if fileManager.fileExists(atPath: outputURL.path) {
            try fileManager.removeItem(at: outputURL)
        }

        guard let consumer = CGDataConsumer(url: outputURL as CFURL) else {
            throw PDFExportError.cannotCreateContext
        }
        var mediaBox = firstPage.bounds(for: .cropBox)
        guard let context = CGContext(consumer: consumer, mediaBox: &mediaBox, nil) else {
            throw PDFExportError.cannotCreateContext
        }

        for index in 0..<document.pageCount {
            guard let page = document.page(at: index) else { continue }
            let displayBox = page.bounds(for: .cropBox)          // size = displayed size
            let rotation = page.rotation                        // clockwise display rotation
            let nativeSize = nativeSize(displaySize: displayBox.size, rotation: rotation)
            // Native (un-rotated) crop origin. For the overwhelmingly common
            // case this is (0,0); the min values are taken from the crop box.
            let originX = displayBox.minX
            let originY = displayBox.minY
            let media = CGRect(x: originX, y: originY, width: nativeSize.width, height: nativeSize.height)

            let info: [String: Any] = [
                kCGPDFContextMediaBox as String: [NSNumber(value: Double(originX)), NSNumber(value: Double(originY)), NSNumber(value: Double(originX + nativeSize.width)), NSNumber(value: Double(originY + nativeSize.height))] as CFArray,
                kCGPDFContextTitle as String: (index == 0 ? "\(baseName) — annotated" : "")
            ]
            context.beginPDFPage(info as CFDictionary)

            // Original page content (transform is identity here: a fresh
            // PDF page context uses Quartz bottom-left coordinates).
            page.draw(with: .cropBox, to: context)

            // Repaint any pre-existing annotations so they are flattened too.
            for annotation in page.annotations {
                annotation.draw(with: .cropBox, to: context)
            }

            drawInk(pageIndex: index, ink: ink, nativeSize: nativeSize,
                    originX: originX, originY: originY, rotation: rotation, into: context)

            context.endPDFPage()
            _ = media
        }
        context.closePDF()

        guard let values = try? outputURL.resourceValues(forKeys: [.fileSizeKey]),
              (values.fileSize ?? 0) > 0 else {
            throw PDFExportError.emptyOutput
        }
        return outputURL
    }

    private static func nativeSize(displaySize: CGSize, rotation: Int) -> CGSize {
        let r = ((rotation % 360) + 360) % 360
        if r == 90 || r == 270 {
            return CGSize(width: displaySize.height, height: displaySize.width)
        }
        return displaySize
    }

    private static func drawInk(pageIndex: Int, ink: RustInkDocument, nativeSize: CGSize,
                                originX: CGFloat, originY: CGFloat, rotation: Int, into context: CGContext) {
        let ids = ink.pageStrokeIDs(page: UInt32(pageIndex))
        guard !ids.isEmpty else { return }
        let pageRect = CGRect(x: originX, y: originY, width: nativeSize.width, height: nativeSize.height)

        for id in ids {
            guard let data = ink.strokeData(id: id) else { continue }
            var xs = data.xs
            var ys = data.ys
            // Display (top-left, post-rotation) -> native PDF (bottom-left).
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
