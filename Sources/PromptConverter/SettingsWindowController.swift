import AppKit
import SwiftUI

@MainActor
final class SettingsWindowController: NSWindowController {
    private let settingsModel: SettingsViewModel

    init(onSettingsChanged: @escaping @MainActor () -> Void = {}) {
        let model = SettingsViewModel(onSettingsChanged: onSettingsChanged)
        settingsModel = model

        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 820, height: 680),
            styleMask: [.titled, .closable, .miniaturizable],
            backing: .buffered,
            defer: false
        )
        window.title = "PromptConverter"
        window.minSize = NSSize(width: 760, height: 620)
        window.center()
        window.isReleasedWhenClosed = false
        window.level = .floating
        window.collectionBehavior = [.moveToActiveSpace, .fullScreenAuxiliary]

        super.init(window: window)
        window.contentView = NSHostingView(rootView: SettingsView(
            model: model,
            onCancel: { [weak self] in self?.window?.close() },
            onSaved: { [weak self] in self?.window?.close() }
        ))
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    override func showWindow(_ sender: Any?) {
        settingsModel.reloadPermissionState()
        settingsModel.loadModels()
        super.showWindow(sender)
        window?.makeKeyAndOrderFront(sender)
        window?.orderFrontRegardless()
    }
}

@MainActor
private final class SettingsViewModel: ObservableObject {
    enum Page: String, CaseIterable { case general = "General"; case prompt = "Prompt" }

    @Published var page: Page = .general
    @Published var provider: AIProvider
    @Published var endpoint: String
    @Published var model: String
    @Published var apiKey: String
    @Published var timeout: String
    @Published var tripleSpaceEnabled: Bool
    @Published var shortcutEnabled: Bool
    @Published var triggerWindow: String
    @Published var fidelityReviewEnabled: Bool
    @Published var profileID: String
    @Published var prompt: String
    @Published var accessibilityGranted = false
    @Published var inputMonitoringGranted = false
    @Published var connectionState: ConnectionState = .idle
    @Published var models: [String] = []
    @Published var validationMessage: String?

    enum ConnectionState: Equatable {
        case idle
        case testing
        case success(String)
        case failure(String)
    }

    private var customPromptDraft: String
    private let onSettingsChanged: @MainActor () -> Void
    private let client = AIClient()

    init(onSettingsChanged: @escaping @MainActor () -> Void) {
        self.onSettingsChanged = onSettingsChanged
        provider = AppSettings.provider
        endpoint = AppSettings.baseURL.absoluteString
        model = AppSettings.model
        apiKey = AppSettings.apiKey
        timeout = String(Int(AppSettings.requestTimeout))
        tripleSpaceEnabled = AppSettings.tripleSpaceEnabled
        shortcutEnabled = AppSettings.keyboardShortcutEnabled
        triggerWindow = String(format: "%.2f", AppSettings.triggerWindow)
        fidelityReviewEnabled = AppSettings.fidelityReviewEnabled
        profileID = AppSettings.selectedPromptProfileID
        prompt = AppSettings.systemPrompt
        customPromptDraft = AppSettings.customSystemPrompt
        reloadPermissionState()
    }

    var selectedProfileName: String {
        if profileID == AppSettings.customPromptProfileID { return "Custom" }
        return AppSettings.promptProfiles.first(where: { $0.id == profileID })?.name ?? "Custom"
    }

    func selectProvider(_ value: AIProvider) {
        guard value != provider else { return }
        provider = value
        endpoint = value == AppSettings.provider
            ? AppSettings.baseURL.absoluteString
            : (value == .ollama ? AppSettings.ollamaURL : AppSettings.openAIURL).absoluteString
        connectionState = .idle
        models = []
        loadModels()
    }

    func selectProfile(_ id: String) {
        preservePromptDraft()
        profileID = id
        if id == AppSettings.customPromptProfileID {
            prompt = customPromptDraft
        } else if let profile = AppSettings.promptProfiles.first(where: { $0.id == id }) {
            prompt = profile.systemPrompt
        }
    }

    func resetPrompt() {
        guard let profile = AppSettings.promptProfiles.first(where: { $0.id == profileID }) else { return }
        prompt = profile.systemPrompt
    }

    func reloadPermissionState() {
        accessibilityGranted = PermissionManager.accessibilityGranted
        inputMonitoringGranted = PermissionManager.inputMonitoringGranted
    }

    func requestAccessibility() {
        PermissionManager.requestAccessibility()
        PermissionManager.openAccessibilitySettings()
        reloadPermissionState()
    }

    func requestInputMonitoring() {
        PermissionManager.requestInputMonitoring()
        PermissionManager.openInputMonitoringSettings()
        reloadPermissionState()
    }

    func loadModels() {
        // Listing models does not require a selected model, so this also works for
        // a fresh installation before the user has made a choice.
        guard let configuration = formConfiguration(requiringModel: false) else { return }
        connectionState = .testing
        validationMessage = nil
        let client = self.client
        Task {
            do {
                let foundModels = try await client.availableModels(configuration: configuration)
                models = foundModels
                if model.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                   let firstModel = foundModels.first {
                    model = firstModel
                }
                if foundModels.isEmpty {
                    connectionState = .success("Connected — no models were reported")
                } else if foundModels.contains(model) {
                    connectionState = .success("Connected — \(foundModels.count) model(s), selected model found")
                } else {
                    connectionState = .success("Connected — \(foundModels.count) model(s) available")
                }
            } catch {
                connectionState = .failure(error.localizedDescription)
            }
        }
    }

    func save() -> Bool {
        validationMessage = nil
        guard let configuration = formConfiguration() else { return false }
        guard let triggerSeconds = TimeInterval(triggerWindow), (0.25...2.5).contains(triggerSeconds) else {
            validationMessage = "The triple-space window must be between 0.25 and 2.5 seconds."
            return false
        }
        let cleanedPrompt = prompt.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanedPrompt.isEmpty else {
            validationMessage = "The system prompt cannot be empty."
            return false
        }

        AppSettings.provider = provider
        AppSettings.baseURL = configuration.baseURL
        AppSettings.model = configuration.model
        AppSettings.apiKey = apiKey
        AppSettings.requestTimeout = configuration.timeout
        AppSettings.tripleSpaceEnabled = tripleSpaceEnabled
        AppSettings.keyboardShortcutEnabled = shortcutEnabled
        AppSettings.triggerWindow = triggerSeconds
        AppSettings.fidelityReviewEnabled = fidelityReviewEnabled

        preservePromptDraft()
        if !customPromptDraft.isEmpty { AppSettings.customSystemPrompt = customPromptDraft }
        if let profile = AppSettings.promptProfiles.first(where: { $0.id == profileID }),
           cleanedPrompt == profile.systemPrompt.trimmingCharacters(in: .whitespacesAndNewlines) {
            AppSettings.selectedPromptProfileID = profile.id
        } else {
            AppSettings.customSystemPrompt = cleanedPrompt
            AppSettings.selectedPromptProfileID = AppSettings.customPromptProfileID
        }

        onSettingsChanged()
        return true
    }

    private func preservePromptDraft() {
        let cleaned = prompt.trimmingCharacters(in: .whitespacesAndNewlines)
        if profileID == AppSettings.customPromptProfileID {
            customPromptDraft = cleaned
        } else if let profile = AppSettings.promptProfiles.first(where: { $0.id == profileID }),
                  cleaned != profile.systemPrompt.trimmingCharacters(in: .whitespacesAndNewlines) {
            customPromptDraft = cleaned
        }
    }

    private func formConfiguration(requiringModel: Bool = true) -> ConversionConfiguration? {
        let rawURL = endpoint.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let url = URL(string: rawURL),
              let scheme = url.scheme?.lowercased(),
              ["http", "https"].contains(scheme),
              url.host != nil else {
            validationMessage = "Enter a valid HTTP or HTTPS endpoint."
            return nil
        }
        let cleanedModel = model.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !requiringModel || !cleanedModel.isEmpty else {
            validationMessage = "Select a model."
            return nil
        }
        guard let timeoutSeconds = TimeInterval(timeout), (10...300).contains(timeoutSeconds) else {
            validationMessage = "The timeout must be between 10 and 300 seconds."
            return nil
        }

        let builtIn = AppSettings.promptProfiles.first(where: { $0.id == profileID })
        let cleanedPrompt = prompt.trimmingCharacters(in: .whitespacesAndNewlines)
        return ConversionConfiguration(
            provider: provider,
            baseURL: url,
            model: cleanedModel,
            apiKey: apiKey.trimmingCharacters(in: .whitespacesAndNewlines),
            timeout: timeoutSeconds,
            systemPrompt: cleanedPrompt,
            usesBuiltInPrompt: builtIn != nil && cleanedPrompt == builtIn?.systemPrompt.trimmingCharacters(in: .whitespacesAndNewlines),
            fidelityReviewEnabled: fidelityReviewEnabled
        )
    }
}

private struct SettingsView: View {
    @ObservedObject var model: SettingsViewModel
    let onCancel: () -> Void
    let onSaved: () -> Void

    var body: some View {
        HStack(spacing: 0) {
            sidebar
            Divider()
            VStack(spacing: 0) {
                Group {
                    if model.page == .general { generalPage } else { promptPage }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                Divider()
                actionBar
            }
        }
        .frame(minWidth: 760, minHeight: 620)
        .background(Color(nsColor: .windowBackgroundColor))
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            model.reloadPermissionState()
        }
    }

    private var sidebar: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 10) {
                ZStack {
                    RoundedRectangle(cornerRadius: 10)
                        .fill(LinearGradient(
                            colors: [.accentColor, .purple],
                            startPoint: .topLeading,
                            endPoint: .bottomTrailing
                        ))
                    Image(systemName: "wand.and.stars")
                        .font(.system(size: 19, weight: .semibold))
                        .foregroundColor(.white)
                }
                .frame(width: 38, height: 38)
                VStack(alignment: .leading, spacing: 1) {
                    Text("PromptConverter").font(.headline)
                    Text("Write naturally, anywhere").font(.caption).foregroundColor(.secondary)
                }
            }
            .padding(.bottom, 18)

            ForEach(SettingsViewModel.Page.allCases, id: \.self) { page in
                Button {
                    model.page = page
                } label: {
                    HStack(spacing: 10) {
                        Image(systemName: page == .general ? "gearshape" : "text.quote")
                            .frame(width: 18)
                        Text(page.rawValue)
                        Spacer()
                    }
                    .padding(.horizontal, 10)
                    .frame(height: 36)
                    .contentShape(Rectangle())
                    .background(
                        RoundedRectangle(cornerRadius: 8)
                            .fill(model.page == page ? Color.accentColor.opacity(0.14) : .clear)
                    )
                }
                .buttonStyle(.plain)
            }

            Spacer()
            Text("⌃⌥Space converts focused text\nClipboard mode works everywhere")
                .font(.caption)
                .foregroundColor(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(20)
        .frame(width: 220)
        .background(Color(nsColor: .underPageBackgroundColor))
    }

    private var generalPage: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 22) {
                pageTitle("General", subtitle: "Connect a model and choose how conversion is triggered.")

                settingsCard(title: "AI provider", icon: "sparkles") {
                    formRow("Provider") {
                        Picker("", selection: Binding(
                            get: { model.provider },
                            set: { model.selectProvider($0) }
                        )) {
                            ForEach(AIProvider.allCases) { provider in
                                Text(provider.displayName).tag(provider)
                            }
                        }
                        .labelsHidden()
                        .pickerStyle(.segmented)
                    }
                    formRow("Endpoint") {
                        TextField("https://…", text: $model.endpoint)
                            .textFieldStyle(.roundedBorder)
                            .onChange(of: model.endpoint) { _ in
                                model.models = []
                                model.connectionState = .idle
                            }
                    }
                    formRow("Model") {
                        if model.provider == .ollama {
                            Picker("Model", selection: $model.model) {
                                if !model.models.contains(model.model), !model.model.isEmpty {
                                    Text(model.model).tag(model.model)
                                }
                                if model.models.isEmpty {
                                    Text("No models loaded").tag("")
                                } else {
                                    ForEach(model.models, id: \.self) { name in
                                        Text(name).tag(name)
                                    }
                                }
                            }
                            .labelsHidden()
                            .pickerStyle(.menu)
                        } else {
                            TextField("Model name", text: $model.model)
                                .textFieldStyle(.roundedBorder)
                        }
                    }
                    if model.provider == .openAICompatible {
                        formRow("API key") {
                            SecureField("Optional for local servers", text: $model.apiKey)
                                .textFieldStyle(.roundedBorder)
                        }
                    }
                    formRow("Timeout") {
                        HStack {
                            TextField("60", text: $model.timeout)
                                .textFieldStyle(.roundedBorder)
                                .frame(width: 80)
                            Text("seconds").foregroundColor(.secondary)
                            Spacer()
                            Button(connectionButtonTitle) { model.loadModels() }
                                .disabled(model.connectionState == .testing)
                        }
                    }
                    connectionStatus
                }

                settingsCard(title: "Triggers", icon: "keyboard") {
                    Toggle(isOn: $model.shortcutEnabled) {
                        VStack(alignment: .leading, spacing: 3) {
                            HStack {
                                Text("Universal shortcut")
                                Spacer()
                                shortcutBadge("⌃⌥Space")
                            }
                            Text("Converts selected text, or the entire focused composer.")
                                .font(.caption).foregroundColor(.secondary)
                        }
                    }
                    Divider()
                    Toggle(isOn: $model.tripleSpaceEnabled) {
                        VStack(alignment: .leading, spacing: 3) {
                            Text("Triple-space while typing")
                            Text("Fast for prompt composers; the shortcut is safer for ordinary prose.")
                                .font(.caption).foregroundColor(.secondary)
                        }
                    }
                    if model.tripleSpaceEnabled {
                        formRow("Timing window") {
                            HStack {
                                TextField("0.75", text: $model.triggerWindow)
                                    .textFieldStyle(.roundedBorder)
                                    .frame(width: 80)
                                Text("seconds").foregroundColor(.secondary)
                                Spacer()
                            }
                        }
                    }
                }

                settingsCard(title: "System access", icon: "lock.shield") {
                    permissionRow(
                        title: "Accessibility",
                        detail: "Read and replace focused text",
                        granted: model.accessibilityGranted,
                        action: model.requestAccessibility
                    )
                    Divider()
                    permissionRow(
                        title: "Input Monitoring",
                        detail: "Detect global triggers",
                        granted: model.inputMonitoringGranted,
                        action: model.requestInputMonitoring
                    )
                }
            }
            .padding(28)
            .frame(maxWidth: 680)
        }
    }

    private var promptPage: some View {
        VStack(alignment: .leading, spacing: 20) {
            pageTitle("Prompt", subtitle: "Choose how your text should be rewritten.")

            settingsCard(title: "Conversion profile", icon: "text.quote") {
                HStack {
                    Picker("Profile", selection: Binding(
                        get: { model.profileID },
                        set: { model.selectProfile($0) }
                    )) {
                        ForEach(AppSettings.promptProfiles, id: \.id) { profile in
                            Text(profile.name).tag(profile.id)
                        }
                        Text("Custom").tag(AppSettings.customPromptProfileID)
                    }
                    .labelsHidden()
                    .frame(maxWidth: 280)
                    Spacer()
                    Button("Restore Default") { model.resetPrompt() }
                        .disabled(model.profileID == AppSettings.customPromptProfileID)
                }

                Text("The editor is always editable. Changing a built-in profile saves your version as Custom.")
                    .font(.caption)
                    .foregroundColor(.secondary)

                TextEditor(text: $model.prompt)
                    .font(.system(.body, design: .monospaced))
                    .disabled(false)
                    .padding(6)
                    .scrollContentBackground(.hidden)
                    .background(Color(nsColor: .textBackgroundColor))
                    .clipShape(RoundedRectangle(cornerRadius: 8))
                    .overlay {
                        RoundedRectangle(cornerRadius: 8)
                            .stroke(Color.secondary.opacity(0.25))
                            .allowsHitTesting(false)
                    }
                    .frame(maxHeight: .infinity)

                Toggle("Run an optional second-pass fidelity review", isOn: $model.fidelityReviewEnabled)
                Text("More accurate with strong models, but slower. If review fails, the first draft is still used.")
                    .font(.caption).foregroundColor(.secondary)
            }
            .frame(maxHeight: .infinity)
        }
        .padding(28)
        .frame(maxWidth: 680, maxHeight: .infinity)
    }

    private var actionBar: some View {
        HStack {
            if let message = model.validationMessage {
                Label(message, systemImage: "exclamationmark.triangle.fill")
                    .font(.caption)
                    .foregroundColor(.orange)
                    .lineLimit(2)
            }
            Spacer()
            Button("Cancel", action: onCancel)
                .keyboardShortcut(.cancelAction)
            Button("Save") {
                if model.save() { onSaved() }
            }
            .buttonStyle(.borderedProminent)
            .keyboardShortcut(.defaultAction)
        }
        .padding(.horizontal, 22)
        .frame(height: 58)
    }

    private func pageTitle(_ title: String, subtitle: String) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title).font(.system(size: 26, weight: .bold))
            Text(subtitle).foregroundColor(.secondary)
        }
    }

    private func settingsCard<Content: View>(
        title: String,
        icon: String,
        @ViewBuilder content: () -> Content
    ) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            Label(title, systemImage: icon).font(.headline)
            content()
        }
        .padding(18)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color(nsColor: .controlBackgroundColor))
        .clipShape(RoundedRectangle(cornerRadius: 12))
        .overlay {
            RoundedRectangle(cornerRadius: 12)
                .stroke(Color.secondary.opacity(0.16))
                .allowsHitTesting(false)
        }
    }

    private func formRow<Content: View>(_ label: String, @ViewBuilder content: () -> Content) -> some View {
        HStack(alignment: .center, spacing: 14) {
            Text(label)
                .foregroundColor(.secondary)
                .frame(width: 92, alignment: .trailing)
            content()
                .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private func permissionRow(
        title: String,
        detail: String,
        granted: Bool,
        action: @escaping () -> Void
    ) -> some View {
        HStack(spacing: 12) {
            Circle()
                .fill(granted ? Color.green : Color.orange)
                .frame(width: 9, height: 9)
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                Text(detail).font(.caption).foregroundColor(.secondary)
            }
            Spacer()
            Text(granted ? "Granted" : "Required")
                .font(.caption.weight(.semibold))
                .foregroundColor(granted ? .green : .orange)
            if !granted { Button("Open Settings", action: action) }
        }
    }

    private func shortcutBadge(_ text: String) -> some View {
        Text(text)
            .font(.system(.body, design: .rounded).weight(.semibold))
            .padding(.horizontal, 9)
            .padding(.vertical, 4)
            .background(Color.secondary.opacity(0.13))
            .clipShape(RoundedRectangle(cornerRadius: 6))
    }

    private var connectionButtonTitle: String {
        model.connectionState == .testing ? "Testing…" : "Test & Load Models"
    }

    @ViewBuilder
    private var connectionStatus: some View {
        switch model.connectionState {
        case .idle:
            EmptyView()
        case .testing:
            HStack { ProgressView().controlSize(.small); Text("Connecting…") }
                .font(.caption).foregroundColor(.secondary)
        case let .success(message):
            Label(message, systemImage: "checkmark.circle.fill")
                .font(.caption).foregroundColor(.green)
        case let .failure(message):
            Label(message, systemImage: "xmark.circle.fill")
                .font(.caption).foregroundColor(.red)
                .textSelection(.enabled)
        }
    }
}
