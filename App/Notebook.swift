import UIKit

// MARK: - Page styles

/// Visual structure of a blank page, OneNote-style.
enum PageStyle: String, Codable, CaseIterable, Identifiable {
    case blank
    case ruled
    case grid
    case dotted
    case cornell

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .blank: return "Blank"
        case .ruled: return "Ruled"
        case .grid: return "Squared"
        case .dotted: return "Dotted"
        case .cornell: return "Cornell"
        }
    }

    var symbolName: String {
        switch self {
        case .blank: return "rectangle"
        case .ruled: return "list.bullet"
        case .grid: return "square.grid.3x3"
        case .dotted: return "circle.grid.3x3"
        case .cornell: return "rectangle.split.2x1"
        }
    }
}

enum PageSizeOption: String, Codable, CaseIterable, Identifiable {
    case a4 = "A4"
    case letter = "Letter"

    var id: String { rawValue }

    var size: CGSize {
        switch self {
        case .a4: return CGSize(width: 595.28, height: 841.89)
        case .letter: return CGSize(width: 612, height: 792)
        }
    }
}

// MARK: - Page slots

/// One page of the current document: either a page of the underlying PDF
/// (identified by its index in that PDF) or a blank page (identified by a
/// stable, never-reused key so inserting/deleting pages never shifts the
/// ink of other pages).
enum PageSlot: Codable, Equatable {
    case pdf(index: Int)
    case blank(key: UInt32, style: PageStyle, width: Double, height: Double)

    /// First key handed out to blank pages. PDF page keys are their index
    /// (0-based) for compatibility with existing sidecar files.
    static let firstBlankKey: UInt32 = 1_000_000

    /// Key under which this page's ink is stored in the Rust core.
    var rustKey: UInt32 {
        switch self {
        case .pdf(let index): return UInt32(index)
        case .blank(let key, _, _, _): return key
        }
    }

    var blankStyle: PageStyle? {
        switch self {
        case .pdf: return nil
        case .blank(_, let style, _, _): return style
        }
    }

    var blankSize: CGSize? {
        switch self {
        case .pdf: return nil
        case .blank(_, _, let width, let height): return CGSize(width: width, height: height)
        }
    }

    var isBlank: Bool { blankStyle != nil }
}

/// Persisted document structure (JSON sidecar next to the PDF / in the
/// notebook folder). Ink itself stays in the Rust `.ink` sidecar.
struct NotebookManifest: Codable {
    var title: String
    var slots: [PageSlot]
    var nextBlankKey: UInt32
}

// MARK: - Template drawing

/// Vector paths for blank-page styles, in display points (origin top-left).
/// The same paths are drawn on screen (as shape layers) and into exported
/// PDFs (under a flipped context), so templates look identical everywhere.
enum TemplateRenderer {
    static func drawing(style: PageStyle, size: CGSize) -> (stroke: CGPath, fill: CGPath) {
        let stroke = CGMutablePath()
        let fill = CGMutablePath()
        let w = size.width
        let h = size.height
        let margin: CGFloat = 24

        func hLine(_ y: CGFloat, from x0: CGFloat = margin, to x1: CGFloat? = nil) {
            stroke.move(to: CGPoint(x: x0, y: y))
            stroke.addLine(to: CGPoint(x: x1 ?? w - margin, y: y))
        }
        func vLine(_ x: CGFloat, from y0: CGFloat, to y1: CGFloat) {
            stroke.move(to: CGPoint(x: x, y: y0))
            stroke.addLine(to: CGPoint(x: x, y: y1))
        }

        switch style {
        case .blank:
            break
        case .ruled:
            var y: CGFloat = 56
            while y <= h - 24 {
                hLine(y)
                y += 28
            }
            vLine(56, from: 24, to: h - 24)  // margin line
        case .grid:
            var x: CGFloat = 24
            while x <= w - 24 {
                vLine(x, from: 24, to: h - 24)
                x += 24
            }
            var y: CGFloat = 24
            while y <= h - 24 {
                hLine(y)
                y += 24
            }
        case .dotted:
            let r: CGFloat = 1.6
            var y: CGFloat = 36
            while y <= h - 24 {
                var x: CGFloat = 36
                while x <= w - 24 {
                    fill.addEllipse(in: CGRect(x: x - r, y: y - r, width: 2 * r, height: 2 * r))
                    x += 24
                }
                y += 24
            }
        case .cornell:
            let summaryHeight: CGFloat = 150
            let dividerY = h - 24 - summaryHeight
            hLine(dividerY)                                   // summary divider
            vLine(150, from: 48, to: dividerY)                // cue column
            var y: CGFloat = 56                               // note lines
            while y <= dividerY - 14 {
                hLine(y)
                y += 28
            }
            var sy = dividerY + 30                            // summary lines
            while sy <= h - 32 {
                hLine(sy)
                sy += 28
            }
        }
        return (stroke, fill)
    }

    /// Colour shared by screen rendering and export.
    static var lineColor: UIColor {
        UIColor(red: 0.45, green: 0.58, blue: 0.78, alpha: 0.45)
    }
}
