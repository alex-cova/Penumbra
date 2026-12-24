import SwiftUI

/// Settings ▸ Privacy: the two PostHog switches (both off by default), the project key and host,
/// and what each switch sends. See `Telemetry/CLAUDE.md`.
struct IDEPreferencesPrivacyPane: View {
    @Bindable var settings: IDETelemetrySettings

    var body: some View {
        IDESettingsSection(
            "Usage Data",
            footer: "Both are off until you turn them on. Nothing is collected or sent while a switch is off. Events never include file contents, file names, paths, project names or code."
        ) {
            IDESettingsToggle(
                "Send error reports",
                isOn: $settings.errorTrackingEnabled,
                detail: "Crashes, uncaught exceptions and errors Umbra shows, with the type of error, a short description with paths and quoted text removed, and the app's own stack frames."
            )
            IDESettingsToggle(
                "Send usage analytics",
                isOn: $settings.analyticsEnabled,
                detail: "Anonymous events: app launched (with a few settings such as the keymap and whether Vim mode is on), project opened (only its build system, such as Gradle) and app quit (session length)."
            )
            statusLine
        }

        IDESettingsSection(
            "PostHog",
            footer: settings.bundledAPIKey == nil
                ? "Events go to the PostHog project whose project API key is set here."
                : "Umbra already has a project API key. A key you enter here replaces it."
        ) {
            VStack(alignment: .leading, spacing: IDEAppearance.Spacing.xs) {
                Text("Project API Key")
                IDETextField(
                    text: $settings.apiKeyOverride,
                    placeholder: settings.bundledAPIKey == nil ? "phc_…" : "Using the key bundled with Umbra",
                    font: IDEAppearance.Typography.monoSmall,
                    invalid: settings.apiKeyProblem != nil
                )
                if let problem = settings.apiKeyProblem {
                    message(problem, isError: true)
                }
            }
            VStack(alignment: .leading, spacing: IDEAppearance.Spacing.xs) {
                Text("Host")
                IDETextField(
                    text: $settings.hostOverride,
                    placeholder: settings.bundledHost?.absoluteString ?? IDETelemetrySettings.defaultHost,
                    font: IDEAppearance.Typography.monoSmall,
                    invalid: settings.hostProblem != nil
                )
                if let problem = settings.hostProblem {
                    message(problem, isError: true)
                } else {
                    message("PostHog US Cloud by default. Use https://eu.i.posthog.com for EU Cloud, or your own proxy.", isError: false)
                }
            }
        }

        IDESettingsSection(
            "Anonymous ID",
            footer: "Events are sent under a random ID made the first time a switch is turned on. It names no person, Mac or account."
        ) {
            Button("Reset Anonymous ID") {
                settings.resetAnonymousID()
            }
            .disabled(!settings.hasAnonymousID)
        }
    }

    private var statusLine: some View {
        message(status, isError: false)
    }

    private var status: String {
        guard settings.isAnyEnabled else { return "Nothing is sent." }
        guard let configuration = settings.configuration else {
            return "Nothing is sent until a valid project API key and host are set below."
        }
        return "Sending to \(configuration.host.host() ?? configuration.host.absoluteString)."
    }

    private func message(_ text: String, isError: Bool) -> some View {
        Text(text)
            .font(IDEAppearance.Typography.caption)
            .foregroundStyle(isError ? IDEAppearance.ColorToken.error : IDEAppearance.ColorToken.muted)
            .fixedSize(horizontal: false, vertical: true)
    }
}
