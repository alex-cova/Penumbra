import Penumbra
import SwiftUI
import PenumbraLanguages

struct IDEPreferencesTypePreview: View {
    let themeID: String
    let fontName: String
    let fontSize: Double
    let tabWidth: Int
    let useSpacesForTab: Bool

    let ligatures: Bool
    @State private var language = "swift"
    @State private var sample = AttributedString()

    private struct PreviewKey: Equatable {
        let palette: ThemePalette
        let language: String
        let fontName: String
        let size: Double
        let tabs: Int
        let spaces: Bool
        let ligatures: Bool
    }

    private var palette: ThemePalette {
        ThemeCatalog.palette(id: themeID, fallbackDark: true)
    }

    @AppStorage("preferencesTypePreviewCollapsed") private var isCollapsed = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        VStack(alignment: .leading, spacing: IDEAppearance.Spacing.xs) {
            Button {
                withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.15)) {
                    isCollapsed.toggle()
                }
            } label: {
                HStack(spacing: IDEAppearance.Spacing.xs) {
                    Label {
                        Text("Preview")
                            .font(IDEAppearance.Typography.sectionHeader)
                            .textCase(.uppercase)
                    } icon: {
                        IDEDisclosureChevron(isExpanded: !isCollapsed, size: 12)
                    }
                    Spacer(minLength: 0)
                }
                .foregroundStyle(IDEAppearance.ColorToken.muted)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Preview")
            .accessibilityValue(isCollapsed ? "Collapsed" : "Expanded")
            .accessibilityHint("Shows or hides the code preview")

            if !isCollapsed {
                Picker("Language", selection: $language) {
                    Text("Swift").tag("swift")
                    Text("Java").tag("java")
                    Text("Kotlin").tag("kotlin")
                    Text("TypeScript").tag("typescript")
                    Text("Python").tag("python")
                    Text("JSON").tag("json")
                }
                .fixedSize()
                Text(sample)
                    .task(id: PreviewKey(palette: palette, language: language, fontName: fontName,
                                         size: fontSize, tabs: tabWidth, spaces: useSpacesForTab, ligatures: ligatures)) {
                        updatePreview()
                    }
                    .font(Font(IDEEditorFonts.nsFont(familyName: fontName, size: CGFloat(fontSize))))
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(IDEAppearance.Spacing.md)
                    .background(Color(hex: palette.background))
                    .clipShape(.rect(cornerRadius: IDEAppearance.Radius.control))
                    .accessibilityLabel(accessibilityPreview)
            }
        }
        .padding(.horizontal, IDEAppearance.Spacing.lg)
        .padding(.vertical, IDEAppearance.Spacing.md)
        .overlay(alignment: .top) {
            Rectangle()
                .fill(IDEAppearance.ColorToken.border)
                .frame(height: 1)
        }
        .background(IDEAppearance.ColorToken.sidebar)
    }

    private func updatePreview() {
        let indent = useSpacesForTab ? String(repeating: " ", count: tabWidth) : "\t"
        let source: String
        switch language {
        case "java": source = "@Deprecated\nString greet(String name) {\n\(indent)return name.trim();\n}"
        case "kotlin": source = "enum class Mode { ACTIVE }\nfun greet(name: String) {\n\(indent)println(name)\n}"
        case "typescript": source = "function greet(name: string) {\n\(indent)return name.trim();\n}"
        case "python": source = "# Greeting\ndef greet(name: str):\n\(indent)print(name)"
        case "json": source = "{\n\(indent)\"name\": \"Hello\\n\",\n\(indent)\"count\": 42\n}"
        default: source = "// Greeting\nfunc greet(_ name: String) {\n\(indent)print(\"Hi\\n\" + name)\n}"
        }
        guard let grammar = TreeSitterLanguage.bundled(forIdentifier: language) else {
            sample = AttributedString(source)
            return
        }
        let font = IDEEditorFonts.nsFont(familyName: fontName, size: CGFloat(fontSize)).withLigatures(ligatures)
        let highlighter = StringSyntaxHighlighter(theme: PaletteTheme(palette: palette, font: font), language: grammar)
        highlighter.tabLength = tabWidth
        sample = (try? AttributedString(highlighter.syntaxHighlight(source), including: \.appKit)) ?? AttributedString(source)
    }

    private var accessibilityPreview: String {
        let indent = useSpacesForTab ? "spaces" : "tabs"
        let size = fontSize.formatted(.number.precision(.fractionLength(0)))
        let themeName = palette.name
        return "Preview using \(themeName) in \(fontName) at \(size) points, indenting with \(indent), tab width \(tabWidth)"
    }
}
