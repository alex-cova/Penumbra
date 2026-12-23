import SwiftUI

/// One-line debugger state for the toolbar: idle, launching, running,
/// the stop location, or the failure message.
struct IDEDebugStatusView: View {
    let session: JavaDebugSession

    var body: some View {
        switch session.state {
        case .idle:
            Text("Not debugging")
        case .launching:
            HStack(spacing: 4) {
                ProgressView().controlSize(.mini)
                Text("Launching…")
            }
        case .running:
            Text("Running")
        case let .stopped(file, line, _):
            Text("Paused at \(file.lastPathComponent):\(line)")
        case .terminated:
            Text("Debug session ended")
        case .failed(let message):
            Text(message).foregroundStyle(IDEAppearance.ColorToken.error)
        }
    }
}

/// Why the program stopped, when there is more to say than the line: an exception, a
/// condition that failed, or a stop that holds only one thread. Empty when there is nothing.
struct IDEDebugStopBanner: View {
    let session: JavaDebugSession

    @ViewBuilder
    var body: some View {
        if session.isStopped, let info = session.stopInfo, let text = bannerText(for: info) {
            Text(text)
                .font(IDEAppearance.Typography.caption)
                .foregroundStyle(bannerColor(for: info))
                .lineLimit(2)
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, IDEAppearance.Spacing.sm)
                .padding(.bottom, IDEAppearance.Spacing.xs)
        }
    }

    private func bannerText(for info: JavaDebugStopInfo) -> String? {
        var text: String?
        switch info.reason {
        case "exception":
            text = "Exception: \(info.message ?? "")"
        case "conditionError":
            text = info.message
        case "watchpoint":
            text = "Field watchpoint"
        case "method":
            text = "Method breakpoint"
        default:
            break
        }
        if !info.suspendsAll {
            let thread = "Only thread ‘\(info.threadName)’ is suspended."
            text = text.map { "\($0) · \(thread)" } ?? thread
        }
        return text
    }

    private func bannerColor(for info: JavaDebugStopInfo) -> Color {
        switch info.reason {
        case "exception", "conditionError":
            return IDEAppearance.ColorToken.error
        default:
            return IDEAppearance.ColorToken.muted
        }
    }
}
