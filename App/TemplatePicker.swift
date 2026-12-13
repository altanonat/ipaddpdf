import SwiftUI

/// Where a chosen blank-page template ends up.
enum TemplateTarget: String, Identifiable {
    case newNotebook
    case beforeCurrent
    case afterCurrent

    var id: String { rawValue }

    var sheetTitle: String {
        switch self {
        case .newNotebook: return "New Blank Notebook"
        case .beforeCurrent: return "Insert Page Before"
        case .afterCurrent: return "Insert Page After"
        }
    }

    var showsNameField: Bool { self == .newNotebook }
}

/// Style + page-size picker (with optional notebook title field when creating
/// a new blank notebook).
struct TemplatePickerView: View {
    let title: String
    var showsNameField: Bool = false
    var onCreate: (String, PageStyle, PageSizeOption) -> Void

    @State private var notebookName: String = ""
    @State private var style: PageStyle = .ruled
    @State private var pageSize: PageSizeOption = .a4
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    if showsNameField {
                        VStack(alignment: .leading, spacing: 8) {
                            Text("Notebook name")
                                .font(.headline)
                            TextField("Optional (e.g. Lecture Notes)", text: $notebookName)
                                .textFieldStyle(.roundedBorder)
                                .submitLabel(.done)
                        }
                    }

                    Text("Page style")
                        .font(.headline)
                    LazyVGrid(columns: [GridItem(.flexible()), GridItem(.flexible())], spacing: 14) {
                        ForEach(PageStyle.allCases) { option in
                            styleCard(option)
                        }
                    }

                    Text("Page size")
                        .font(.headline)
                    Picker("Page size", selection: $pageSize) {
                        ForEach(PageSizeOption.allCases) { option in
                            Text(option.rawValue).tag(option)
                        }
                    }
                    .pickerStyle(.segmented)
                }
                .padding()
            }
            .navigationTitle(title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Create") {
                        onCreate(notebookName, style, pageSize)
                        dismiss()
                    }
                }
            }
        }
    }

    private func styleCard(_ option: PageStyle) -> some View {
        Button {
            style = option
        } label: {
            VStack(spacing: 8) {
                TemplatePreview(style: option)
                    .frame(height: 120)
                HStack(spacing: 6) {
                    Image(systemName: option.symbolName)
                    Text(option.displayName)
                    if style == option {
                        Image(systemName: "checkmark.circle.fill")
                            .foregroundStyle(Color.accentColor)
                    }
                }
                .font(.subheadline)
            }
            .padding(10)
            .frame(maxWidth: .infinity)
            .background(
                RoundedRectangle(cornerRadius: 12)
                    .fill(Color(uiColor: .secondarySystemBackground))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 12)
                    .strokeBorder(style == option ? Color.accentColor : Color.secondary.opacity(0.3),
                                  lineWidth: style == option ? 2 : 1)
            )
        }
        .buttonStyle(.plain)
    }
}

/// Miniature rendering of each style, drawn with SwiftUI Canvas.
struct TemplatePreview: View {
    let style: PageStyle

    var body: some View {
        Canvas { context, size in
            let w = size.width
            let h = size.height
            var lines = Path()
            var dots = Path()

            func hLine(_ y: CGFloat) {
                lines.move(to: CGPoint(x: 8, y: y))
                lines.addLine(to: CGPoint(x: w - 8, y: y))
            }
            func vLine(_ x: CGFloat, _ y0: CGFloat, _ y1: CGFloat) {
                lines.move(to: CGPoint(x: x, y: y0))
                lines.addLine(to: CGPoint(x: x, y: y1))
            }

            switch style {
            case .blank:
                break
            case .ruled:
                var y: CGFloat = 20
                while y < h - 8 {
                    hLine(y)
                    y += 14
                }
                vLine(22, 8, h - 8)
            case .grid:
                var x: CGFloat = 8
                while x < w - 4 {
                    vLine(x, 8, h - 8)
                    x += 14
                }
                var y: CGFloat = 8
                while y < h - 4 {
                    hLine(y)
                    y += 14
                }
            case .dotted:
                var y: CGFloat = 14
                while y < h - 8 {
                    var x: CGFloat = 14
                    while x < w - 8 {
                        dots.addEllipse(in: CGRect(x: x - 1.5, y: y - 1.5, width: 3, height: 3))
                        x += 14
                    }
                    y += 14
                }
            case .cornell:
                let dividerY = h - 34
                hLine(dividerY)
                vLine(w * 0.38, 12, dividerY)
                var y: CGFloat = 20
                while y < dividerY - 6 {
                    hLine(y)
                    y += 14
                }
                hLine(dividerY + 16)
            }
            context.stroke(lines, with: .color(.secondary.opacity(0.6)), lineWidth: 1)
            context.fill(dots, with: .color(.secondary.opacity(0.7)))
        }
        .background(Color.white)
        .clipShape(RoundedRectangle(cornerRadius: 6))
        .overlay(
            RoundedRectangle(cornerRadius: 6)
                .strokeBorder(Color.secondary.opacity(0.4), lineWidth: 1)
        )
    }
}
