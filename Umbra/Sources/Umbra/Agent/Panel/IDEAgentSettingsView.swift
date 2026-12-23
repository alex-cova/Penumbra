import AgentKit
import AgentKitApple
import AgentKitMLX
import AppKit
import LocalModelStore
import SwiftUI

// swiftlint:disable file_length

/// Agent configuration from the chat, as a window sheet. Changes apply as they are edited.
/// Done and Escape close it.
struct IDEAgentSettingsSheet: View {
    let settings: IDEAgentSettings
    var agent: IDEAgentController?
    @Environment(\.dismiss) private var dismiss
    @State private var isModelsPresented = false

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text("Agent Settings")
                    .font(IDEAppearance.Typography.titlebarTitle)
                    .foregroundStyle(IDEAppearance.ColorToken.foreground)
                Spacer()
                Button("Done") { dismiss() }
                    .keyboardShortcut(.defaultAction)
            }
                .padding(IDEAppearance.Spacing.md)
            Divider().overlay(IDEAppearance.ColorToken.border)
            IDEAgentSettingsView(settings: settings, agent: agent, width: nil) { isModelsPresented = true }
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        }
            .frame(minWidth: 780, idealWidth: 1_000, minHeight: 520, idealHeight: 700)
            .background(IDEAppearance.ColorToken.panel)
            .preferredColorScheme(IDEAppearance.preferredColorScheme)
            .onExitCommand { dismiss() }
            .sheet(isPresented: $isModelsPresented) {
            IDELocalModelsView(store: .shared, settings: settings)
                .preferredColorScheme(IDEAppearance.preferredColorScheme)
        }
    }
}

/// The agent's settings, in the panel's sheet (provider and behavior) and in Settings ▸ Agent
/// (also steps, context, environment, protected files and history).
struct IDEAgentSettingsView: View {
// swiftlint:disable:previous type_body_length
    let settings: IDEAgentSettings
    var agent: IDEAgentController?
    var isFullPane = false
    var width: CGFloat? = 380
    let manageModels: () -> Void
    @State private var category: Category = .models
    @State private var keyDraft = ""
    @State private var webSearchKeyDraft = ""
    @State private var isConfirmingClear = false

    private enum Category: String, CaseIterable, Identifiable {
        case models = "Providers & Models", integrations = "Agents & Integrations"
        case behavior = "Behavior & Skills", tools = "Tools & Permissions"
        case memory = "Memory & Context", advanced = "Limits & Advanced"
        var id: String { rawValue }
        var symbol: String {
            switch self {
            case .models:
                "cpu"
            case .integrations:
                "puzzlepiece.extension"
            case .behavior:
                "slider.horizontal.3"
            case .tools:
                "lock.shield"
            case .memory:
                "brain"
            case .advanced:
                "gearshape.2"
            }
        }
    }

    var body: some View {
        @Bindable var settings = settings
        HStack(spacing: 0) {
            ScrollView {
                VStack(alignment: .leading, spacing: IDEAppearance.Spacing.xxs) {
                    ForEach(Category.allCases) { item in
                        Button { category = item } label: {
                            HStack(spacing: IDEAppearance.Spacing.sm) {
                                Image(systemName: item.symbol)
                                    .frame(width: 18)
                                    .foregroundStyle(category == item ? IDEAppearance.ColorToken.accent : IDEAppearance.ColorToken.muted)
                                    .accessibilityHidden(true)
                                Text(item.rawValue)
                                    .foregroundStyle(category == item ? IDEAppearance.ColorToken.foreground : IDEAppearance.ColorToken.muted)
                                Spacer(minLength: 0)
                            }
                            .font(IDEAppearance.Typography.body)
                            .padding(.horizontal, IDEAppearance.Spacing.sm)
                            .frame(minHeight: 30)
                            .background(category == item ? IDEAppearance.ColorToken.tabActive : .clear,
                                        in: RoundedRectangle(cornerRadius: IDEAppearance.Radius.control))
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityIdentifier(item == .integrations ? IDEACPAccessibility.agentIntegrations : "")
                        .accessibilityAddTraits(category == item ? .isSelected : [])
                    }
                }
                .padding(IDEAppearance.Spacing.sm)
            }
            .ideSettingsScrollSurface()
            .frame(minWidth: 180, idealWidth: 210, maxWidth: 230)
            Divider().overlay(IDEAppearance.ColorToken.border)
            VStack(alignment: .leading, spacing: 0) {
                Text(category.rawValue)
                    .font(.title2.weight(.semibold))
                    .foregroundStyle(IDEAppearance.ColorToken.foreground)
                    .accessibilityAddTraits(.isHeader)
                    .padding()
        Form {
            if category == .models {
            Picker("Provider", selection: $settings.provider) {
                ForEach(IDEAgentProvider.allCases) { Text($0.title).tag($0) }
            }
            if settings.provider.hasEndpoint {
                IDETextField(
                    text: $settings.baseURL,
                    placeholder: "Base URL",
                    font: IDEAppearance.Typography.monoSmall
                ) {
                    Task { await refreshModelsIfOllama() }
                }

                Section(settings.requiresAPIKey ? "API key for \(settings.endpointHost)" : "API key (optional)") {
                    IDETextField(
                        text: $keyDraft,
                        placeholder: settings.hasAPIKey ? "Saved in the Keychain" : "Paste a key",
                        isSecure: true,
                        onSubmit: saveKey
                    )
                    HStack {
                        Button("Save Key", action: saveKey).disabled(keyDraft.trimmingCharacters(in: .whitespaces).isEmpty)
                        Button("Remove Key") { settings.removeAPIKey() }.disabled(!settings.hasAPIKey)
                    }
                    if let error = settings.keyError {
                        Text(error).font(IDEAppearance.Typography.caption).foregroundStyle(IDEAppearance.ColorToken.error)
                    }
                    if settings.isLocalEndpoint {
                        Label("This server runs on this Mac: nothing is sent elsewhere.", systemImage: "lock.shield")
                            .font(IDEAppearance.Typography.caption)
                            .foregroundStyle(IDEAppearance.ColorToken.muted)
                    }

                }
            }

            switch settings.provider {
            case .ollama:
                    IDEAgentOllamaSection(settings: settings)
            case .mlx:
                    IDEAgentMLXSection(settings: settings, manageModels: manageModels)
            case .apple, .applePCC:
                    appleSection(settings)
            case .openAIResponses, .chatCompletions, .anthropic, .meta:
                    IDETextField(text: $settings.model, placeholder: "Model", font: IDEAppearance.Typography.monoSmall)
            }

            if settings.provider.appleKind == nil {
                Picker("Reasoning", selection: $settings.reasoningEffort) {
                    ForEach(settings.provider.reasoningEfforts, id: \.self) { Text($0.capitalized).tag($0) }
                }
                Text(settings.provider == .anthropic
                    ? "Off leaves the model's own default: current Claude models always think, and the effort sets how much."
                    : settings.provider == .openAIResponses || settings.provider == .chatCompletions || settings.provider == .meta
                    ? "Use Off for models without reasoning; they reject the setting."
                    : "Thinking makes each step slower. It applies to models that support it.")
                    .font(IDEAppearance.Typography.caption)
                    .foregroundStyle(IDEAppearance.ColorToken.muted)
            }

            Section("Helper model") {
                @Bindable var settings = settings
                Toggle("Use a helper model for chores", isOn: $settings.helperEnabled)
                if settings.helperChoice != nil {
                    Picker("Provider", selection: $settings.helperProvider) {
                        ForEach(IDEAgentProvider.allCases) { Text($0.title).tag($0) }
                    }
                    switch settings.helperProvider {
                    case .ollama:
                            HStack {
                            Picker("Model", selection: $settings.helperModelName) {
                            if settings.helperModelName.isEmpty { Text("Choose…").tag("") }
                            ForEach(settings.ollamaModels) { model in
                            Text(IDEAgentOllamaLabel.title(model)).tag(model.name).disabled(!model.supportsTools)
                                }
                            if !settings.helperModelName.isEmpty, settings.selectedOllamaModel(named: settings.helperModelName) == nil {
                            Text(settings.helperModelName).tag(settings.helperModelName)
                                }
                            }
                            IDEIconButton(systemImage: "arrow.clockwise", help: "Reload the installed models") {
                                Task { await settings.refreshOllamaModels(adjustSelection: false) }
                            }
                            .ideIconButtonSize(.compact)
                        }
                    case .mlx:
                            Picker("Model", selection: $settings.helperModelName) {
                            if settings.helperModelName.isEmpty { Text("Choose…").tag("") }
                            ForEach(IDELocalModelsStore.shared.installed) { model in
                            let info = IDELocalModelsStore.shared.info(for: model)
                            Text(LocalModelFormat.shortName(model.id) + (info.hasChatTemplate && !info.supportsTools ? " (no tool support)" : ""))
                                .tag(model.id)
                                .disabled(info.hasChatTemplate && !info.supportsTools)
                            }
                            if !settings.helperModelName.isEmpty, settings.selectedMLXModel(id: settings.helperModelName) == nil {
                            Text(settings.helperModelName).tag(settings.helperModelName)
                            }
                        }
                    case .apple, .applePCC:
                            EmptyView()
                    case .openAIResponses, .chatCompletions, .anthropic, .meta:
                            IDETextField(text: $settings.helperModelName, placeholder: "Model", font: IDEAppearance.Typography.monoSmall)
                    }
                }
                if let issue = settings.helperIssue {
                    Text(issue)
                        .font(IDEAppearance.Typography.caption)
                        .foregroundStyle(IDEAppearance.ColorToken.error)
                }
                Text("Read-only research, summaries, and agents that say model: helper run on this model instead of the chat's. Pick a cheaper or " +
                    "local one.")
                    .font(IDEAppearance.Typography.caption)
                    .foregroundStyle(IDEAppearance.ColorToken.muted)
            }

            }
            if category == .integrations {
            IDEACPAdaptersSection(settings: settings, agent: agent)

            IDEACPSettingsSection(settings: settings, agent: agent, projectRoot: agent?.projectRoot)

            IDEMCPSettingsSection(store: settings.mcp, manager: agent?.mcp, projectRoot: agent?.projectRoot)

            IDEMCPServerSettingsSection()

            }
            if category == .behavior {
            IDEAgentSkillsSection(settings: settings, agent: agent)

            Section("Behavior") {
                Picker("Mode for new chats", selection: $settings.mode) {
                    ForEach(PermissionMode.allCases, id: \.self) { Text($0.title).tag($0) }
                }
                Text(settings.mode.detail)
                    .font(IDEAppearance.Typography.caption)
                    .foregroundStyle(IDEAppearance.ColorToken.muted)
                Text("Each chat can change its own with the chip under the message field, or ⇧Tab.")
                    .font(IDEAppearance.Typography.caption)
                    .foregroundStyle(IDEAppearance.ColorToken.muted)
                Toggle("Offer commands and skills from ~/.claude and ~/.agents", isOn: $settings.loadsUserSkills)
                Text("Commands (/name) and skills are also read from the project (.umbra, .claude, and .agents for skills) and from Umbra's own " +
                    "folder. Turn this off if a sandboxed build cannot read your home folder. The list is under Skills below.")
                    .font(IDEAppearance.Typography.caption)
                    .foregroundStyle(IDEAppearance.ColorToken.muted)
                Toggle("Load instructions from ~/.claude and Umbra's folder", isOn: $settings.loadsUserInstructions)
                Text("Puts ~/.claude/CLAUDE.md and Umbra's own AGENTS.md ahead of the project's, which still wins. Off until you turn it on.")
                    .font(IDEAppearance.Typography.caption)
                    .foregroundStyle(IDEAppearance.ColorToken.muted)
            }
            }
            if category == .tools {
            Section("Web tools") {
                Toggle("Web search", isOn: $settings.webSearchEnabled)
                Text("Queries are sent to api.search.brave.com, including while the model runs on this Mac. Nothing is sent until the agent calls " +
                    "the tool.")
                    .font(IDEAppearance.Typography.caption)
                    .foregroundStyle(IDEAppearance.ColorToken.muted)
                if settings.webSearchEnabled {
                    IDETextField(
                        text: $webSearchKeyDraft,
                        placeholder: settings.hasWebSearchKey ? "Saved in the Keychain" : "Brave Search API key",
                        isSecure: true,
                        onSubmit: saveWebSearchKey
                    )
                    HStack {
                        Button("Save Key", action: saveWebSearchKey)
                            .disabled(webSearchKeyDraft.trimmingCharacters(in: .whitespaces).isEmpty)
                        Button("Remove Key") { settings.removeWebSearchKey() }
                            .disabled(!settings.hasWebSearchKey)
                    }
                    if !settings.hasWebSearchKey {
                        Text("Add a Brave Search API key to turn this on.")
                            .font(IDEAppearance.Typography.caption)
                            .foregroundStyle(IDEAppearance.ColorToken.muted)
                    }
                }
                Toggle("Web pages", isOn: $settings.webFetchEnabled)
                Text("Lets the agent read a web page (documentation, release notes). The address is sent to that site, so each site asks the first " +
                    "time; Always allow adds a rule such as web_fetch(https://docs.swift.org/*). It cannot reach this Mac or a private network, and " +
                    "it does not follow a redirect to another site. Off until you turn it on.")
                    .font(IDEAppearance.Typography.caption)
                    .foregroundStyle(IDEAppearance.ColorToken.muted)
                Toggle("Browser tab tools", isOn: $settings.browserToolsEnabled)
                Text("Lets the agent look at the page in AI mode's Browser tab (its structure and text, console errors, failed requests), read the " +
                    "notes you pin on elements, and, each time you allow it, click, type and navigate there while you watch (Stop ends it). What it " +
                    "reads goes to the model provider. Pages on this Mac (localhost) are readable at once; any other site asks the first time, and " +
                    "Always allow adds a rule such as browser_inspect(https://example.com/*). Input values are never read, and password fields are " +
                    "never typed into.")
                    .font(IDEAppearance.Typography.caption)
                    .foregroundStyle(IDEAppearance.ColorToken.muted)
            }
            }
            if category == .behavior {
            Section("Execution") {
                Toggle("Run tests before finishing", isOn: $settings.runTestsBeforeFinishing)
                Text("In a Gradle project, a run that changed files must pass the tests before it may end. Off until you turn it on; turning it on " +
                    "is the consent to run them.")
                    .font(IDEAppearance.Typography.caption)
                    .foregroundStyle(IDEAppearance.ColorToken.muted)
            }
            }
            if category == .tools {
            Section("Command sandbox") {
                if IDEAgentSandbox.isAvailable {
                    Toggle("Run commands in a sandbox", isOn: $settings.sandboxCommands)
                    Text("Commands run under a workspace Seatbelt profile: reads stay out of credentials, writes stay in the project, temp and " +
                        "build caches, and .git stays read-only. Off until you turn it on; the first run asks. Direct builds only.")
                        .font(IDEAppearance.Typography.caption)
                        .foregroundStyle(IDEAppearance.ColorToken.muted)
                    if settings.sandboxCommands {
                        Toggle("Block network in the sandbox", isOn: $settings.sandboxBlockNetwork)
                    }
                }
            }

            }
            if category == .memory {
            Section("Memory") {
                Toggle("Remember across chats", isOn: $settings.memoryEnabled)
                Text("The agent can save durable facts to a memory file beside the project's saved chats, outside the repo, and reads them back in " +
                    "later chats. Off until you turn it on.")
                    .font(IDEAppearance.Typography.caption)
                    .foregroundStyle(IDEAppearance.ColorToken.muted)
                if settings.memoryEnabled {
                    Toggle("Save memories without asking", isOn: $settings.saveMemoriesWithoutAsking)
                    Text("Even then, a run that used web search or read untrusted content still asks before saving.")
                        .font(IDEAppearance.Typography.caption)
                        .foregroundStyle(IDEAppearance.ColorToken.muted)
                    HStack {
                        Button("Open File") {
                            if let url = agent?.memoryFile { NSWorkspace.shared.open(url) }
                        }
                            .disabled(agent?.memoryFile == nil)
                        Button("Delete Memories") { agent?.deleteMemories() }
                            .disabled(agent?.memoryFile == nil)
                    }
                }
            }
            }
            advancedSections(settings)
        }
            .formStyle(.grouped)
            .ideSettingsScrollSurface()
            .accessibilityIdentifier(IDEACPAccessibility.settingsDetail)
            }
        }
            .background(IDEAppearance.ColorToken.workbench)
            .foregroundStyle(IDEAppearance.ColorToken.foreground)
            .tint(IDEAppearance.ColorToken.accent)
            .onChange(of: settings.baseURL) { settings.refreshKeyState() }
            .onChange(of: settings.provider) { Task { await refreshModelsIfOllama() } }
            .task { await refreshModelsIfOllama() }
    }

    // swiftlint:disable:next function_body_length
    @ViewBuilder private func advancedSections(_ settings: IDEAgentSettings) -> some View {
        @Bindable var settings = settings
        if category == .advanced {
        Section("Limits") {
            let iterationCaps = Set(IDEAgentSettings.iterationCapChoices + [settings.iterationCap]).sorted()
            Picker("Steps per message", selection: $settings.iterationCap) {
                ForEach(iterationCaps, id: \.self) { Text("\($0)").tag($0) }
            }
            Text("After this many model turns the run pauses; sending “continue” goes on.")
                .font(IDEAppearance.Typography.caption)
                .foregroundStyle(IDEAppearance.ColorToken.muted)
            Picker("Token budget", selection: $settings.maxRunTokens) {
                Text("Off").tag(0)
                ForEach([50_000, 100_000, 250_000, 1_000_000], id: \.self) { Text(IDEAgentFormat.tokens($0)).tag($0) }
            }
            Picker("Time budget", selection: $settings.maxRunSeconds) {
                Text("Off").tag(0)
                Text("2 min").tag(120)
                Text("5 min").tag(300)
                Text("10 min").tag(600)
                Text("30 min").tag(1_800)
            }
            Picker("Spend limit", selection: $settings.maxRunCostCents) {
                Text("Off").tag(0)
                Text("$1").tag(100)
                Text("$5").tag(500)
                Text("$20").tag(2_000)
            }
            Text("A run pauses when it reaches one of these. The spend limit uses the price table and only applies to a model listed there. Sending " +
                "“continue” starts again with a fresh allowance.")
                .font(IDEAppearance.Typography.caption)
                .foregroundStyle(IDEAppearance.ColorToken.muted)
            if settings.provider == .openAIResponses || settings.provider == .chatCompletions || settings.provider == .meta {
                Picker("Context window", selection: $settings.contextWindowOverride) {
                    Text("Automatic").tag(0)
                    ForEach([32_768, 65_536, 131_072, 200_000, 400_000, 1_000_000], id: \.self) { Text(IDEAgentFormat.tokens($0)).tag($0) }
                }
                Text("Older tool output is cleared, then older messages summarized, as the conversation nears this size. Automatic knows common " +
                    "OpenAI and Muse models; for other models compaction starts when the server reports an overflow.")
                    .font(IDEAppearance.Typography.caption)
                    .foregroundStyle(IDEAppearance.ColorToken.muted)
            }
        }
        if settings.provider == .openAIResponses || settings.provider == .chatCompletions || settings.provider == .meta {
            Section("Prices") {
                TextEditor(text: $settings.priceTableText)
                    .font(IDEAppearance.Typography.monoSmall)
                    .frame(minHeight: 70, maxHeight: 130)
                HStack {
                    Button("Reset to Defaults") { settings.priceTableText = IDEAgentPrices.defaultText }
                        .disabled(settings.priceTableText == IDEAgentPrices.defaultText)
                }
                Text("US dollars per million tokens: model prefix, input, cached input, output. The panel shows an estimate for models listed here; " +
                    "the built-in rows are not checked against current prices. Local models show no cost.")
                    .font(IDEAppearance.Typography.caption)
                    .foregroundStyle(IDEAppearance.ColorToken.muted)
            }
        }
        }
        if category == .tools {
        if let agent {
            IDEAgentPermissionsSection(agent: agent)
        }
        Section("Protected files") {
            TextEditor(text: $settings.secretFilePatternsText)
                .font(IDEAppearance.Typography.monoSmall)
                .frame(minHeight: 60, maxHeight: 120)
            Text("One glob per line, such as config/*.yaml or **/secrets/**. The agent will not read these or search inside them, in addition to " +
                ".env files, private keys and keystores.")
                .font(IDEAppearance.Typography.caption)
                .foregroundStyle(IDEAppearance.ColorToken.muted)
        }
        }
        if category == .advanced {
        Section("Command environment") {
            TextEditor(text: $settings.commandEnvironmentText)
                .font(IDEAppearance.Typography.monoSmall)
                .frame(minHeight: 60, maxHeight: 120)
            Text("One KEY=VALUE per line, added to the environment of commands the agent runs. A PATH entry goes in front of the usual path. " +
                "Commands never inherit the app's environment.")
                .font(IDEAppearance.Typography.caption)
                .foregroundStyle(IDEAppearance.ColorToken.muted)
        }
        }
        if category == .memory, let agent {
            Section("History") {
                Button("Clear History for This Project…", role: .destructive) { isConfirmingClear = true }
                    .confirmationDialog("Delete every saved agent conversation for this project?", isPresented: $isConfirmingClear) {
                    Button("Delete Conversations", role: .destructive) { agent.clearHistory() }
                }
                Text("Conversations are saved on this Mac, in Application Support, so they can be resumed.")
                    .font(IDEAppearance.Typography.caption)
                    .foregroundStyle(IDEAppearance.ColorToken.muted)
            }
        }
    }

    @ViewBuilder private func appleSection(_ settings: IDEAgentSettings) -> some View {
        let kind = settings.provider.appleKind ?? .onDevice
        if let message = AppleModelAvailability.message(for: settings.appleStatus(kind), kind: kind) {
            Text(message).font(IDEAppearance.Typography.caption).foregroundStyle(IDEAppearance.ColorToken.error)
        }
        if let size = settings.appleContextSize(for: kind) {
            LabeledContent("Context", value: IDEAgentFormat.tokens(size))
        }
        if kind == .onDevice {
            Label("Runs on this Mac. Nothing is sent anywhere.", systemImage: "lock.shield")
                .font(IDEAppearance.Typography.caption)
                .foregroundStyle(IDEAppearance.ColorToken.muted)
            if let hint = settings.codeHint(for: settings.currentChoice) {
                Text(hint).font(IDEAppearance.Typography.caption).foregroundStyle(IDEAppearance.ColorToken.muted)
            }
        } else {
            Label("Requests are processed on Apple's Private Cloud Compute servers.", systemImage: "icloud")
                .font(IDEAppearance.Typography.caption)
                .foregroundStyle(IDEAppearance.ColorToken.muted)
            if let quota = AppleModelAvailability.quotaDescription() {
                Text(quota).font(IDEAppearance.Typography.caption).foregroundStyle(IDEAppearance.ColorToken.muted)
            }
        }
    }

    private func refreshModelsIfOllama() async {
        if settings.provider == .ollama { await settings.refreshOllamaModels() }
    }

    private func saveKey() {
        settings.saveAPIKey(keyDraft)
        keyDraft = ""
    }

    private func saveWebSearchKey() {
        settings.saveWebSearchKey(webSearchKeyDraft)
        webSearchKeyDraft = ""
    }
}
