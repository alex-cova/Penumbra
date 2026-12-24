import SwiftUI

/// Go to Offset. Accepts `0x1F40`, decimal, `+`/`-` relative to the caret, and `end`.
struct IDEHexGoToOffsetSheet: View {
    @Bindable var session: IDEHexSession
    @State private var text = ""
    @State private var failed = false

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Go to Offset")
                .font(.headline)
            IDETextField(text: $text, placeholder: "0x1F40", font: .system(.body, design: .monospaced), onSubmit: go)
            if failed {
                Text("That offset is not a number, a relative jump, or end.")
                    .font(IDEAppearance.Typography.caption)
                    .foregroundStyle(IDEAppearance.ColorToken.error)
            }
            HStack {
                Spacer()
                Button("Cancel") { session.showsGoToOffset = false }
                    .keyboardShortcut(.cancelAction)
                Button("Go") { go() }
                    .keyboardShortcut(.defaultAction)
            }
        }
        .padding(IDEAppearance.Spacing.lg)
        .frame(width: 320)
    }

    private func go() {
        failed = !session.goTo(text)
    }
}
