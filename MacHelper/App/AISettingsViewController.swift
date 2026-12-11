import AppKit
import MacHelper

@MainActor
final class AISettingsViewController: NSViewController, NSTextFieldDelegate {
    private let store = HelperSettingsStore()
    private let assistants = AssistantListView(frame: .zero)
    private var entry = AssistantDirectory.entries[0]
    private var selectedProvider: AIProvider? = .chatGPT
    private let methodPicker = NSSegmentedControl()
    private let methodLabel = NSTextField(labelWithString: "")
    private let entryTitle = NSTextField(labelWithString: "")
    private let activeBadge = NSTextField(labelWithString: "")
    private let routeName = NSTextField(wrappingLabelWithString: "")
    private var form = NSStackView()
    private struct Draft: Equatable { var model: String; var address: String; var key: String }
    private var drafts: [AIProvider: Draft] = [:]
    private func initialDraft(for p: AIProvider) -> Draft {
        let model = p == settings.provider ? settings.model : (p == .deepseekAccount ? "deepseek-flash" : p.usesPoe ? "GPT-5.4" : "")
        return Draft(model: model, address: p == settings.provider ? settings.baseURL : p.defaultBaseURL, key: "")
    }

    private let explanation = NSTextField(wrappingLabelWithString: "")
    private let addressField = NSTextField()
    private let keyField = NSSecureTextField()
    private let manualModel = NSTextField()
    private let providerNote = NSTextField(wrappingLabelWithString: "")
    private var creditsButton: NSButton!
    private var signInButton: NSButton!
    private var cancelSignInButton: NSButton!
    private var forgetAccountButton: NSButton!
    private var accountRow: NSStackView!
    private var signInTask: Task<Void, Never>?
    private var keyRow: NSStackView!
    private var manualModelRow: NSStackView!
    private var catalogRow: NSStackView!
    private var forgetButton: NSButton!
    private let credentials = CloudProviderKeychain()
    // Availability only. Browsing settings never loads a secret.
    var hasPoeGrant: () -> Bool = { (try? CloudProviderKeychain().hasKey(for: .poeAccount)) == true }
    private let modelPicker = NSPopUpButton()
    private let status = NSTextField(wrappingLabelWithString: "")
    private let spinner = NSProgressIndicator()
    private var addressRow: NSStackView!
    private var refreshButton: NSButton!
    private var testButton: NSButton!
    private var saveButton: NSButton!
    private var revertButton: NSButton!
    private var modelIDs = [""]
    private var settings = HelperSettings()
    private var isLoading = false
    private let websiteStatus = NSTextField(wrappingLabelWithString: "")
    private var websiteRestartButton: NSButton!
    var onRestartWebsiteConnection: (() -> Void)?
    var websiteConnectionEnabled = true {
        didSet { if isViewLoaded { updateWebsiteConnectionStatus() } }
    }
    var websiteConnectionState: MarketplaceLocalService.State = .stopped {
        didSet { if isViewLoaded { updateWebsiteConnectionStatus() } }
    }

    var hasPendingChanges: Bool {
        guard isViewLoaded else { return false }
        if isLoading { return true }
        if let p = selectedProvider, visibleDraft(for: p) != initialDraft(for: p) { return true }
        return drafts.contains { $0.key != selectedProvider && $0.value != initialDraft(for: $0.key) }
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        do { settings = try store.load() }
        catch { setStatus(L("Settings could not be loaded: %@", error.localizedDescription), error: true) }
        if let savedEntry = AssistantDirectory.entry(for: settings.provider) {
            display(savedEntry, method: settings.provider)
        }
    }

    override func loadView() {
        view = NSView()
        let scroll = NSScrollView()
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(scroll)
        assistants.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(assistants)
        assistants.choose = { [weak self] entry in self?.selectEntry(entry) }
        let divider = NSBox(); divider.boxType = .separator; divider.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(divider)
        NSLayoutConstraint.activate([
            assistants.leadingAnchor.constraint(equalTo: view.leadingAnchor), assistants.topAnchor.constraint(equalTo: view.topAnchor),
            assistants.bottomAnchor.constraint(equalTo: view.bottomAnchor), assistants.widthAnchor.constraint(equalToConstant: 178),
            divider.leadingAnchor.constraint(equalTo: assistants.trailingAnchor), divider.widthAnchor.constraint(equalToConstant: 1),
            divider.topAnchor.constraint(equalTo: view.topAnchor), divider.bottomAnchor.constraint(equalTo: view.bottomAnchor)
        ])
        let document = AISettingsDocumentView()
        document.translatesAutoresizingMaskIntoConstraints = false
        scroll.documentView = document
        let container = NSStackView()
        container.orientation = .vertical
        container.alignment = .leading
        container.spacing = 16
        container.translatesAutoresizingMaskIntoConstraints = false
        document.addSubview(container)
        let preferredWidth = container.widthAnchor.constraint(equalTo: document.widthAnchor, constant: -36)
        // Keep the 720-point form cap from resizing the settings window.
        preferredWidth.priority = .dragThatCannotResizeWindow
        NSLayoutConstraint.activate([
            scroll.leadingAnchor.constraint(equalTo: divider.trailingAnchor),
            scroll.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            scroll.topAnchor.constraint(equalTo: view.topAnchor),
            scroll.bottomAnchor.constraint(equalTo: view.bottomAnchor),
            document.widthAnchor.constraint(equalTo: scroll.contentView.widthAnchor),
            document.leadingAnchor.constraint(equalTo: scroll.contentView.leadingAnchor),
            document.topAnchor.constraint(equalTo: scroll.contentView.topAnchor),
            container.leadingAnchor.constraint(equalTo: document.leadingAnchor, constant: 18),
            container.trailingAnchor.constraint(lessThanOrEqualTo: document.trailingAnchor, constant: -18),
            container.widthAnchor.constraint(lessThanOrEqualToConstant: 720),
            preferredWidth,
            container.topAnchor.constraint(equalTo: document.topAnchor, constant: 18),
            container.bottomAnchor.constraint(equalTo: document.bottomAnchor, constant: -18)
        ])

        entryTitle.font = .systemFont(ofSize: 23, weight: .semibold)
        activeBadge.font = .systemFont(ofSize: 11, weight: .semibold)
        activeBadge.textColor = .secondaryLabelColor
        let heading = NSStackView(views: [entryTitle, NSView(), activeBadge])
        container.addArrangedSubview(heading)
        heading.widthAnchor.constraint(equalTo: container.widthAnchor).isActive = true
        let setup = NSButton(title: L("Setup Guide"), target: self, action: #selector(openSetupGuide))
        setup.identifier = .init("ai-service-setup-guide")
        let vendor = NSButton(title: L("Provider Instructions"), target: self, action: #selector(openProviderInstructions))
        container.addArrangedSubview(NSStackView(views: [setup, vendor]))
        methodLabel.font = .systemFont(ofSize: 14, weight: .semibold)
        methodLabel.stringValue = L("Connection method")
        container.addArrangedSubview(methodLabel)
        methodPicker.target = self
        methodPicker.action = #selector(methodChanged(_:))
        methodPicker.setAccessibilityLabel(L("Connection method"))
        container.addArrangedSubview(methodPicker)
        routeName.font = .systemFont(ofSize: 13, weight: .medium)
        container.addArrangedSubview(routeName)
        explanation.font = .systemFont(ofSize: 12)
        explanation.textColor = .secondaryLabelColor
        container.addArrangedSubview(explanation)
        explanation.widthAnchor.constraint(equalTo: container.widthAnchor).isActive = true

        form.orientation = .vertical; form.alignment = .leading; form.spacing = 12
        container.addArrangedSubview(form)
        form.widthAnchor.constraint(equalTo: container.widthAnchor).isActive = true

        creditsButton = NSButton(title: L("How to use plan credits"), target: self, action: #selector(openPlanCredits))
        form.addArrangedSubview(creditsButton)
        signInButton = NSButton(title: "", target: self, action: #selector(startSignIn))
        forgetAccountButton = NSButton(title: L("Disconnect Poe"), target: self, action: #selector(removeSavedKey))
        cancelSignInButton = NSButton(title: L("Cancel"), target: self, action: #selector(cancelSignIn))
        cancelSignInButton.isHidden = true
        accountRow = NSStackView(views: [signInButton, forgetAccountButton, cancelSignInButton])
        form.addArrangedSubview(accountRow)

        keyField.placeholderString = L("Leave blank to use the saved key.")
        keyField.setAccessibilityLabel(L("API key"))
        forgetButton = NSButton(title: L("Remove Key"), target: self, action: #selector(removeSavedKey))
        let credentialControls = NSStackView(views: [keyField, forgetButton])
        keyField.widthAnchor.constraint(greaterThanOrEqualToConstant: 85).isActive = true
        keyRow = addRow(label: L("API key"), control: credentialControls, in: form)
        manualModel.setAccessibilityLabel(L("Model ID"))
        manualModelRow = addRow(label: L("Model ID"), control: manualModel, in: form)
        addressField.placeholderString = "http://127.0.0.1:11434"
        addressField.setAccessibilityLabel(L("Local service address"))
        addressRow = addRow(label: "Address", control: addressField, in: form)

        for field in [keyField, manualModel, addressField] { field.delegate = self }
        modelPicker.target = self
        modelPicker.action = #selector(clearTestResult)
        modelPicker.setAccessibilityLabel(L("AI model"))
        refreshButton = NSButton(title: L("Refresh"), target: self, action: #selector(refreshModels(_:)))
        let modelControls = NSStackView(views: [modelPicker, refreshButton])
        modelControls.spacing = 8
        modelControls.distribution = .fill
        modelPicker.widthAnchor.constraint(greaterThanOrEqualToConstant: 105).isActive = true
        modelPicker.setContentHuggingPriority(.defaultLow, for: .horizontal)
        modelPicker.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        refreshButton.setContentHuggingPriority(.required, for: .horizontal)
        refreshButton.setContentCompressionResistancePriority(.required, for: .horizontal)
        catalogRow = addRow(label: "Model", control: modelControls, in: form)

        let note = providerNote
        note.font = .systemFont(ofSize: 12)
        note.textColor = .secondaryLabelColor
        form.addArrangedSubview(note)
        note.widthAnchor.constraint(equalTo: form.widthAnchor).isActive = true

        spinner.style = .spinning
        spinner.controlSize = .small
        spinner.isDisplayedWhenStopped = false
        spinner.widthAnchor.constraint(equalToConstant: 16).isActive = true
        spinner.heightAnchor.constraint(equalToConstant: 16).isActive = true
        status.font = .systemFont(ofSize: 12)
        status.maximumNumberOfLines = 0
        status.setContentHuggingPriority(.defaultLow, for: .horizontal)
        status.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        let statusRow = NSStackView(views: [spinner, status])
        statusRow.spacing = 8
        form.addArrangedSubview(statusRow)
        statusRow.widthAnchor.constraint(equalTo: form.widthAnchor).isActive = true

        testButton = NSButton(title: L("Test Connection"), target: self, action: #selector(testConnection(_:)))
        saveButton = NSButton(title: L("Save"), target: self, action: #selector(save(_:)))
        saveButton.keyEquivalent = "\r"
        let buttons = NSStackView(views: [testButton, saveButton])
        buttons.spacing = 12
        form.addArrangedSubview(buttons)

        revertButton = NSButton(title: L("Revert"), target: self, action: #selector(revertDrafts))
        container.addArrangedSubview(revertButton)
        let websiteTitle = NSTextField(labelWithString: L("Website connection"))
        websiteTitle.font = .systemFont(ofSize: 16, weight: .semibold)
        container.addArrangedSubview(websiteTitle)
        websiteStatus.font = .systemFont(ofSize: 12)
        container.addArrangedSubview(websiteStatus)
        websiteStatus.widthAnchor.constraint(equalTo: container.widthAnchor).isActive = true
        let websiteNote = NSTextField(wrappingLabelWithString: L("Click Find with AI on the Extension Market. MacHelper connects automatically. A new or reinstalled browser may ask you to allow local access."))
        websiteNote.font = .systemFont(ofSize: 12)
        websiteNote.textColor = .secondaryLabelColor
        container.addArrangedSubview(websiteNote)
        websiteNote.widthAnchor.constraint(equalTo: container.widthAnchor).isActive = true
        websiteRestartButton = NSButton(title: L("Restart Connection"), target: self, action: #selector(restartWebsiteConnection(_:)))
        container.addArrangedSubview(websiteRestartButton)
        updateWebsiteConnectionStatus()
    }

    @objc private func openPlanCredits() {
        guard let provider = selectedProvider, [.claude, .gemini, .mistral].contains(provider),
              let file = Bundle.main.url(forResource: "AI-Service-Setup", withExtension: "html", subdirectory: "docs"),
              var url = URLComponents(url: file, resolvingAgainstBaseURL: false) else { return }
        let language = AppLocalization.shared.resolvedLanguage.hasPrefix("zh") ? "zh" : "en"
        url.fragment = provider.rawValue + "-credits-" + language
        if let destination = url.url { NSWorkspace.shared.open(destination) }
    }

    @objc private func cancelSignIn() { signInTask?.cancel() }

    @objc private func startSignIn() {
        guard !isLoading, let provider = selectedProvider else { return }
        if provider == .githubCopilot { connectAccount(provider); return }
        guard provider == .poeAccount else { return }
        if let id = Bundle.main.object(forInfoDictionaryKey: "PoeOAuthClientID") as? String, !id.isEmpty {
            connectAccount(provider, clientID: id)
        } else if let id = UserDefaults.standard.string(forKey: "PoeOAuthClientID"), !id.isEmpty {
            connectAccount(provider, clientID: id)
        } else {
            requestPoeClientID()
        }
    }

    private func requestPoeClientID() {
        guard let window = view.window else { return }
        let alert = NSAlert()
        alert.messageText = L("Poe app registration")
        alert.informativeText = L("This build needs MacHelper’s public Client ID. Register MacHelper on Poe, then enter the Client ID here.")
        let field = NSTextField(frame: .init(x: 0, y: 0, width: 340, height: 24))
        field.placeholderString = L("Public Client ID")
        field.setAccessibilityLabel(L("Public Client ID"))
        alert.accessoryView = field
        alert.addButton(withTitle: L("Sign in with Poe"))
        alert.addButton(withTitle: L("Open Poe registration"))
        alert.addButton(withTitle: L("Cancel"))
        alert.window.initialFirstResponder = field
        alert.beginSheetModal(for: window) { [weak self] response in
            guard let self, self.selectedProvider == .poeAccount else { return }
            if response == .alertSecondButtonReturn {
                NSWorkspace.shared.open(URL(string: "https://poe.com/api/clients")!)
            } else if response == .alertFirstButtonReturn {
                let id = field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
                self.connectAccount(.poeAccount, clientID: id)
            }
        }
    }

    private func connectAccount(_ provider: AIProvider, clientID: String? = nil) {
        guard !isLoading else { return }
        setLoading(true)
        cancelSignInButton.isHidden = false
        setStatus(L("Complete sign-in in your browser."))
        signInTask = Task { [weak self] in
            guard let self else { return }
            defer {
                self.signInTask = nil
                self.cancelSignInButton.isHidden = true
                self.setLoading(false)
            }
            do {
                if provider == .poeAccount, let clientID {
                    let key = try await PoeSignIn.connect(clientID: clientID) { NSWorkspace.shared.open($0) }
                    try Task.checkCancellation()
                    try self.credentials.setKey(key, for: provider)
                    self.forgetAccountButton.isHidden = false
                    if Bundle.main.object(forInfoDictionaryKey: "PoeOAuthClientID") == nil {
                        UserDefaults.standard.set(clientID, forKey: "PoeOAuthClientID")
                    }
                } else if provider == .githubCopilot {
                    try await GitHubCopilotClient.signIn()
                    try Task.checkCancellation()
                }
                self.setStatus(provider == .githubCopilot ? L("Signed in. Refresh to choose a model.") : L("Signed in. Test the connection, then save."))
            } catch {
                self.setStatus(Task.isCancelled ? "" : error.localizedDescription, error: !Task.isCancelled)
            }
        }
    }

    @objc private func openSetupGuide() {
        guard let url = Bundle.main.url(forResource: "AI-Service-Setup", withExtension: "html", subdirectory: "docs") else { NSSound.beep(); return }
        NSWorkspace.shared.open(url)
    }

    @objc private func openProviderInstructions() {
        NSWorkspace.shared.open(selectedProvider?.setupURL ?? entry.informationURL)
    }

    @objc private func removeSavedKey() {
        guard let provider = selectedProvider, provider.isCloud, let window = view.window else { return }
        let alert = NSAlert()
        let poeAccount = provider == .poeAccount
        alert.messageText = poeAccount ? L("Disconnect Poe on this Mac?") : L("Remove the saved key for %@?", L(provider.displayName))
        alert.addButton(withTitle: L("Cancel"))
        alert.addButton(withTitle: poeAccount ? L("Disconnect Poe") : L("Remove Key"))
        alert.beginSheetModal(for: window) { [weak self] response in
            guard let self, response == .alertSecondButtonReturn, self.selectedProvider == provider else { return }
            do {
                try self.credentials.removeKey(for: provider)
                if poeAccount {
                    self.forgetAccountButton.isHidden = true
                    UserDefaults.standard.removeObject(forKey: "PoeOAuthClientID")
                }
                self.keyField.stringValue = ""
                self.updateRevert()
                self.setStatus(L("Key removed from Keychain."))
            } catch { self.setStatus(error.localizedDescription, error: true) }
        }
    }

    private func updateWebsiteConnectionStatus() {
        websiteRestartButton.isEnabled = websiteConnectionEnabled
        websiteStatus.textColor = .secondaryLabelColor
        guard websiteConnectionEnabled else {
            websiteStatus.stringValue = L("MacHelper is paused. Resume it in General.")
            return
        }
        switch websiteConnectionState {
        case .ready: websiteStatus.stringValue = L("Ready — no browser extension needed.")
        case .starting: websiteStatus.stringValue = L("Starting website connection…")
        case .stopped: websiteStatus.stringValue = L("Website connection is stopped.")
        case .failed:
            websiteStatus.stringValue = L("Website connection could not start. Quit other copies of MacHelper and try again.")
            websiteStatus.textColor = .systemRed
        }
    }

    @objc private func restartWebsiteConnection(_ sender: Any?) { onRestartWebsiteConnection?() }

    @discardableResult
    private func addRow(label: String, control: NSView, in container: NSStackView) -> NSStackView {
        let title = NSTextField(labelWithString: L(label))
        title.lineBreakMode = .byWordWrapping; title.maximumNumberOfLines = 2
        title.widthAnchor.constraint(lessThanOrEqualToConstant: 96).isActive = true
        let row = NSStackView(views: [title, control])
        row.spacing = 12
        row.alignment = .centerY
        row.distribution = .fill
        container.addArrangedSubview(row)
        row.widthAnchor.constraint(equalTo: container.widthAnchor).isActive = true
        control.setContentHuggingPriority(.defaultLow, for: .horizontal)
        return row
    }

    private func currentSettings() throws -> HelperSettings {
        guard let p = selectedProvider else { throw HelperSettingsError.invalidModel }
        let i = modelPicker.indexOfSelectedItem
        let model = p.isCloud ? manualModel.stringValue : (modelIDs.indices.contains(i) ? modelIDs[i] : "")
        return try HelperSettings(provider: p, model: model, baseURL: addressField.stringValue).validated()
    }

    private func visibleDraft(for p: AIProvider) -> Draft {
        let i = modelPicker.indexOfSelectedItem
        let model = p.isCloud ? manualModel.stringValue : (modelIDs.indices.contains(i) ? modelIDs[i] : "")
        return Draft(model: model, address: addressField.stringValue, key: keyField.stringValue)
    }

    private func keepDraft() {
        guard let p = selectedProvider else { return }
        let draft = visibleDraft(for: p)
        drafts[p] = draft == initialDraft(for: p) ? nil : draft
    }

    @objc private func revertDrafts() {
        guard !isLoading, let saved = AssistantDirectory.entry(for: settings.provider) else { return }
        drafts.removeAll()
        display(saved, method: settings.provider)
    }

    func controlTextDidChange(_ obj: Notification) { clearTestResult() }

    @objc private func clearTestResult() {
        setStatus("")
        updateRevert()
    }

    private func updateRevert() {
        revertButton.isHidden = !hasPendingChanges
        revertButton.isEnabled = !isLoading
    }

    private func selectEntry(_ newEntry: AssistantEntry) {
        guard !isLoading else { return }
        keepDraft()
        display(newEntry, method: newEntry.methods.contains(settings.provider) ? settings.provider : newEntry.methods.first)
    }

    @objc private func methodChanged(_ sender: Any?) {
        guard !isLoading, entry.methods.indices.contains(methodPicker.selectedSegment) else { return }
        keepDraft()
        display(entry, method: entry.methods[methodPicker.selectedSegment])
    }

    private func display(_ newEntry: AssistantEntry, method: AIProvider?) {
        entry = newEntry; selectedProvider = method
        assistants.display(entry, saved: settings.provider)
        entryTitle.stringValue = L(entry.name)
        activeBadge.stringValue = method == settings.provider ? "✓ " + L("In use") : ""
        methodPicker.segmentCount = entry.methods.count
        for (i, route) in entry.methods.enumerated() {
            let label: String
            switch route {
            case .githubCopilot: label = L("Copilot subscription")
            case .poeAccount: label = L("Signed-in account")
            default: label = route.isCloud ? L("API key") : (route.usesLocalAddress ? L("Local models") : L("Signed-in account"))
            }
            methodPicker.setLabel(label, forSegment: i)
        }
        if let method, let i = entry.methods.firstIndex(of: method) { methodPicker.selectedSegment = i }
        methodPicker.isHidden = entry.methods.isEmpty
        methodLabel.isHidden = entry.methods.isEmpty
        keyField.stringValue = ""
        guard let p = method else {
            form.isHidden = true
            routeName.stringValue = L("No MacHelper connection")
            explanation.stringValue = entry.note.map { L($0) } ?? ""
            updateRevert()
            return
        }
        form.isHidden = false
        routeName.stringValue = L(p.displayName)
        explanation.stringValue = entry.note.map { L($0) } ?? L(p.explanation)
        addressRow.isHidden = !p.usesLocalAddress
        creditsButton.isHidden = ![.claude, .gemini, .mistral].contains(p)
        accountRow.isHidden = p != .poeAccount && p != .githubCopilot
        signInButton.title = p == .githubCopilot ? L("Sign in with GitHub") : L("Sign in with Poe")
        forgetAccountButton.isHidden = p != .poeAccount || !hasPoeGrant()
        keyRow.isHidden = !p.usesManualKey
        manualModelRow.isHidden = !p.isCloud
        catalogRow.isHidden = p.isCloud
        let draft = drafts[p] ?? initialDraft(for: p)
        let model = draft.model
        addressField.stringValue = draft.address
        keyField.stringValue = draft.key
        manualModel.stringValue = model
        manualModel.isEditable = p != .poeAccount
        manualModel.placeholderString = L("Model ID from your provider")
        providerNote.stringValue = p == .poeAccount
            ? L("Test Connection uses Poe points. Save selects this account for your tools.")
            : p.isCloud
            ? L("Test Connection sends a short sample to %@. Save stores the key in Keychain and selects this service.", p.defaultBaseURL)
            : L("Refresh lists models. Test Connection sends a short sample using this connection.")
        addressField.placeholderString = p.defaultBaseURL
        showCurrentModel(model); setStatus(""); updateRevert()
    }

    private func showCurrentModel(_ model: String) {
        modelPicker.removeAllItems()
        modelPicker.addItem(withTitle: selectedProvider == .chatGPT ? L("Automatic (service default)") : L("Choose a model…"))
        modelIDs = [""]
        if !model.isEmpty {
            modelIDs.append(model)
            modelPicker.addItem(withTitle: model)
            modelPicker.selectItem(at: 1)
        }
    }

    @objc private func refreshModels(_ sender: Any?) { loadModels(isTest: false) }
    @objc private func testConnection(_ sender: Any?) { loadModels(isTest: true) }

    private func loadModels(isTest: Bool) {
        guard !isLoading else { return }
        let chosen: HelperSettings
        do { chosen = try currentSettings() }
        catch { setStatus(error.localizedDescription, error: true); return }
        setLoading(true)
        setStatus(isTest ? L("Checking connection…") : L("Loading models…"))
        Task { [weak self] in
            guard let self else { return }
            defer { self.setLoading(false) }
            do {
                if isTest {
                    let directory = FileManager.default.temporaryDirectory.appendingPathComponent("MacHelper-Connection-" + UUID().uuidString, isDirectory: true)
                    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
                    defer { try? FileManager.default.removeItem(at: directory) }
                    try await AIProviderClient.testConnection(settings: chosen, unsavedKey: self.keyField.stringValue.isEmpty ? nil : self.keyField.stringValue, workingDirectory: directory)
                    self.setStatus(L("Test passed. The provider returned a text answer."))
                    return
                }
                guard !chosen.provider.isCloud else { return }
                let catalog = try await SettingsHostClient.listModels(settings: chosen)
                self.showCurrentModel("")
                for model in catalog.models {
                    guard !self.modelIDs.contains(model.model) else { continue }
                    self.modelIDs.append(model.model)
                    self.modelPicker.addItem(withTitle: model.displayName)
                }
                if !chosen.model.isEmpty {
                    if let index = self.modelIDs.firstIndex(of: chosen.model) {
                        self.modelPicker.selectItem(at: index)
                    } else {
                        self.modelIDs.append(chosen.model)
                        self.modelPicker.addItem(withTitle: L("%@ (unavailable)", chosen.model))
                        self.modelPicker.selectItem(at: self.modelIDs.count - 1)
                    }
                } else if chosen.provider != .chatGPT, self.modelIDs.count > 1 {
                    self.modelPicker.selectItem(at: 1)
                }
                let count = catalog.models.count
                if chosen.provider == .deepseekAccount {
                    self.setStatus(catalog.models.map(\.displayName).joined(separator: ", "))
                } else if count == 0 {
                    self.setStatus(L("Connected. No models are available; load or download a model in %@.", L(chosen.provider.displayName)))
                } else {
                    self.setStatus(count == 1 ? L("Connected to %@. %ld model available.", L(chosen.provider.displayName), count) : L("Connected to %@. %ld models available.", L(chosen.provider.displayName), count))
                }
            } catch { self.setStatus(error.localizedDescription, error: true) }
        }
    }

    @objc private func save(_ sender: Any?) {
        do {
            let draft = try currentSettings()
            if draft.provider.isCloud && draft.model.isEmpty {
                setStatus(L("Enter the model ID from your provider’s console."), error: true)
                return
            }
            guard draft.provider == .chatGPT || !draft.model.isEmpty else {
                setStatus(L("Choose a model before saving. Refresh the list after starting your AI service."), error: true)
                return
            }
            if draft.provider == .poeAccount {
                guard try credentials.hasKey(for: .poeAccount) else {
                    setStatus(L("Sign in with Poe to connect this account."), error: true)
                    return
                }
            } else if draft.provider.usesManualKey {
                if !keyField.stringValue.isEmpty {
                    try credentials.setKey(keyField.stringValue, for: draft.provider)
                    keyField.stringValue = ""
                } else if try !credentials.hasKey(for: draft.provider) {
                    setStatus(L("Enter an API key for this provider in AI Connection."), error: true)
                    return
                }
            }
            try store.save(draft)
            settings = draft
            drafts[draft.provider] = nil
            assistants.display(entry, saved: draft.provider)
            activeBadge.stringValue = "✓ " + L("In use")
            addressField.stringValue = settings.baseURL
            updateRevert()
            setStatus(L("Saved. Your tools will use these settings for their next request."))
        } catch { setStatus(error.localizedDescription, error: true) }
    }

    private func setLoading(_ loading: Bool) {
        isLoading = loading
        assistants.setEnabled(!loading)
        methodPicker.isEnabled = !loading
        signInButton.isEnabled = !loading
        forgetAccountButton.isEnabled = !loading
        addressField.isEnabled = !loading
        manualModel.isEnabled = !loading
        keyField.isEnabled = !loading
        forgetButton.isEnabled = !loading
        modelPicker.isEnabled = !loading
        refreshButton.isEnabled = !loading
        testButton.isEnabled = !loading
        saveButton.isEnabled = !loading
        updateRevert()
        loading ? spinner.startAnimation(nil) : spinner.stopAnimation(nil)
    }

    private func setStatus(_ message: String, error: Bool = false) {
        status.stringValue = error ? L("Connection error: %@", L(message)) : L(message)
        status.textColor = error ? .systemRed : .secondaryLabelColor
    }
}

private final class AISettingsDocumentView: NSView {
    override var isFlipped: Bool { true }
}
