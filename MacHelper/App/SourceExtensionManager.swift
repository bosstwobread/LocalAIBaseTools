import AppKit
import Darwin
import Foundation
import MacHelper
import MacHelperCapabilities

// Mac workers persist across invocations. Monitor the process and compare
// session identity locally, without putting a PID in the shared protocol.
@MainActor
private protocol MacWorkerSession: WorkerService {
    var generation: String? { get }
    var processIdentifier: Int32? { get }
    func stop() async
}

extension ScriptWorkerClient: MacWorkerSession {}

struct CompanionCommandRequest {
    let route: CompanionService.Route
    let generation: String
    let command: String
    let payload: String
}

struct SourceToolArtwork {
    let data: Data
    let digest: String
}

struct SourceToolInfo {
    let id: String
    let displayName: String
    let summary: String
    let version: String
    let availableVersion: String?
    let runtime: String
    let usesPrebuiltWorker: Bool
    let isEnabled: Bool
    let isRunning: Bool
    let sourceURL: URL?
    let isLocallyModified: Bool
    let reloadCount: Int
    let error: String?
    let detailMessage: String?
    let artwork: SourceToolArtwork?
}

struct SourceExtensionUpdatePreview {
    let id: String
    let currentVersion: String
    let catalogURL: URL
    let manifest: SourceExtensionManifest
    let isLocallyModified: Bool
    fileprivate let entry: SourceCatalogEntry
    fileprivate let installed: SourcePackageSnapshot
}

func sourcePermissionReviewText(_ permissions: [String]) -> String {
    let names = ["selection.read": "Read selected text across apps", "selection.replace": "Replace selected text only when you click Apply",
                 "clipboard.read": "Legacy clipboard declaration (no shared clipboard reader)",
                 "selection.paste": "Paste completed results into the original window",
                 "ai.transform": "Send tool requests through your configured AI connection", "ui.panel": "Show tool result panels",
                 SourceCompanionGrant.permission: "Receive requests from a local browser companion",
                 "native.execute": "Run compiled native code with your Mac user account’s access (not sandboxed)"]
    return permissions.isEmpty ? L("None") : permissions.map { "• " + L(names[$0] ?? $0) }.joined(separator: "\n")
}

@MainActor
final class SourceExtensionManager: MacExtensionLibrary {
    static let translationID = "com.localaibasetools.translation"
    // Older bundled installations may predate the persisted update catalog.
    private static let legacyMarketplaceIDs: Set<String> = [translationID, "com.localaibasetools.polish-input"]
    private static let maximumCatalogCount = 32
    var onChange: (() -> Void)?
    var onApproveNativeExecution: ((SourceExtensionManifest) -> Bool)?
    var onApproveSelectionReplacement: ((SourceExtensionManifest) -> Bool)?
    var onApproveSelectionPaste: ((SourceExtensionManifest) -> Bool)?
    var onApproveCompanion: ((SourceExtensionManifest, SourceCompanionGrant) -> Bool)?
    let companionInstaller: ManagedCompanionInstaller
    private let store: SourcePackageStore
    private let stateDirectory: URL
    private let initialCatalogURL: URL?
    private let marketplaceCatalogURL: URL?
    private let workerURL: URL
    private let helperURL: URL
    private let nativeSDKURL: URL
    private let headless: Bool
    private let companionSocketDirectory: URL?
    private let testTransform: (([String: Any]) async throws -> [String: Any])?
    private let testStreamingTransform: (([String: Any], @escaping @MainActor ([String: Any]) -> Void) async throws -> [String: Any])?
    private var definitions: [String: Definition] = [:]
    private var updateCatalogs: [URL: [String: SourceCatalogEntry]] = [:]
    private var pendingCatalogs: [String: Int] = [:]
    private var updatesInProgress: Set<String> = []
    private var removalsInProgress: Set<String> = []
    // Materializing source or building a worker can outlive a superseded activation.
    // Track each operation until its filesystem writes have finished.
    private var preparations: [UUID: String] = [:]
    private var updateCheckGeneration: UUID?
    private var snapshots: [String: SourcePackageSnapshot] = [:]
    private var preparedSettings: [String: PreparedSettings] = [:]
    private var configurationErrors: [String: String] = [:]
    private var active: [String: Running] = [:]
    private var pending: [String: any MacWorkerSession] = [:]
    private var watchers: [String: SourceFileWatcher] = [:]
    private var reloadTasks: [String: Task<Void, Never>] = [:]
    private var epochs: [String: UUID] = [:]
    private var errors: [String: String] = [:]
    private enum DetailMessage: Equatable {
        case activity(String)
        case notice(String)

        var localizedText: String {
            switch self {
            case .activity(let key), .notice(let key): return L(key)
            }
        }
    }
    private var detailMessages: [String: DetailMessage] = [:]
    private var counts: [String: Int] = [:]
    private var state = State()
    private var shuttingDown = false
    private var started = false
    private var selectionActionsEnabled = true
    private lazy var selectionCapability = SelectionActionCapability(title: "MacHelper")
    private lazy var companionService: CompanionService = {
        let service = CompanionService(directory: companionSocketDirectory,
            authorize: { [weak self] route, generation, command in
                self?.companionRuntime(route, generation: generation, command: command) != nil
            }, invoke: { [weak self] route, generation, command, payload in
                guard let self else { throw CompanionService.Failure.unavailable }
                let commands: any CompanionCommands = self
                return try await commands.performCompanionCommand(
                    .init(route: route, generation: generation, command: command, payload: payload))
            })
        service.onConnectivityChange = { [weak self] in self?.onChange?() }
        return service
    }()
    private var languageObserver: NSObjectProtocol?

    private struct State: Codable {
        var schemaVersion = 1
        var enabled: [String: Bool] = [:]
        var permissions: [String: [String]] = [:]
        var catalogs: [String] = []
        var sourceCatalogs: [String: String]?
        var companionGrants: [String: SourceCompanionGrant]?
        var chromeSourceParents: [String: String]?
    }
    private struct Definition { let entry: SourceCatalogEntry; let base: URL }
    private struct PreparedSettings {
        let snapshot: SourcePackageSnapshot
        let schema: ScriptSettingsSchema?
        var values: [String: Any]
    }
    private struct CompanionInvocation {
        let route: CompanionService.Route
        let generation: String
        let command: String
    }
    private final class Gate {
        var invoking = false
        var companion: CompanionInvocation?
        var calls = 0
        var model: String?
    }
    private final class Running {
        /// Stable for this validated source/settings activation. A crashed IPC
        /// process can recover inside it; source/settings reload creates a new
        /// Running and therefore a new toolbar authority.
        let activationGeneration = UUID().uuidString
        var snapshot: SourcePackageSnapshot
        var worker: any MacWorkerSession
        var gate: Gate
        var schema: ScriptSettingsSchema?
        var settings: [String: Any]
        var actionInProgress = false
        init(snapshot: SourcePackageSnapshot, worker: any MacWorkerSession, gate: Gate,
             schema: ScriptSettingsSchema?, settings: [String: Any]) {
            self.snapshot = snapshot; self.worker = worker; self.gate = gate
            self.schema = schema; self.settings = settings
        }
    }

    init(workerExecutableURL: URL, helperExecutableURL: URL, initialCatalogURL: URL? = nil,
         marketplaceCatalogURL: URL? = nil, stateDirectory: URL? = nil, nativeSDKURL: URL? = nil,
         sourceDirectory: URL = SourcePackageStore.defaultUserDirectory, headless: Bool = false,
         testTransform: (([String: Any]) async throws -> [String: Any])? = nil,
         testStreamingTransform: (([String: Any], @escaping @MainActor ([String: Any]) -> Void) async throws -> [String: Any])? = nil,
         companionSocketDirectory: URL? = nil,
         browserHomeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser) {
        workerURL = workerExecutableURL; helperURL = helperExecutableURL
        self.initialCatalogURL = initialCatalogURL
        self.marketplaceCatalogURL = marketplaceCatalogURL
        self.stateDirectory = stateDirectory ?? HelperSettingsStore.defaultFileURL.deletingLastPathComponent()
        self.nativeSDKURL = nativeSDKURL ?? Bundle.main.resourceURL?.appendingPathComponent("NativeExtensionSDK/MacHelperNativeSDK.swift")
            ?? URL(fileURLWithPath: "/unavailable/MacHelperNativeSDK.swift")
        self.headless = headless; self.testTransform = testTransform; self.testStreamingTransform = testStreamingTransform
        self.companionSocketDirectory = companionSocketDirectory
        companionInstaller = ManagedCompanionInstaller(homeDirectory: browserHomeDirectory)
        store = SourcePackageStore(directory: sourceDirectory)
        languageObserver = NotificationCenter.default.addObserver(forName: .macHelperLanguageDidChange, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor [weak self] in self?.synchronizeSelectionActions(invalidateCurrent: true) }
        }
    }

    var tools: [SourceToolInfo] {
        let damaged = errors.keys.filter { sourceURL(for: $0) != nil }
        return Set(definitions.keys).union(snapshots.keys).union(state.enabled.keys).union(damaged).sorted().map { id in
            let snapshot = snapshots[id] ?? active[id]?.snapshot
            let definition = definitions[id]?.entry
            let exists = (try? store.installedURL(for: id)).map { FileManager.default.fileExists(atPath: $0.path) } ?? false
            let artwork = snapshot.flatMap { source -> SourceToolArtwork? in
                guard let path = source.manifest.icon, let data = source.iconData,
                      let digest = source.fileHashes[path] else { return nil }
                return SourceToolArtwork(data: data, digest: digest)
            }
            return SourceToolInfo(id: id, displayName: localizedText(snapshot?.manifest.displayName ?? definition?.displayName ?? id, for: id),
                                  summary: localizedText(snapshot?.manifest.summary ?? definition?.summary ?? L("Editable source extension"), for: id),
                                  version: snapshot?.manifest.version ?? definition?.version ?? "",
                                  availableVersion: exists ? snapshot.flatMap { newerDefinition(for: $0)?.entry.version } : nil,
                                  runtime: snapshot?.manifest.runtime ?? "",
                                  usesPrebuiltWorker: snapshot?.matchingPrebuiltWorker != nil,
                                  isEnabled: state.enabled[id] == true, isRunning: active[id]?.worker.generation != nil,
                                  sourceURL: exists ? try? store.installedURL(for: id) : nil,
                                  isLocallyModified: snapshot?.isLocallyModified ?? false, reloadCount: counts[id] ?? 0,
                                  error: errors[id] ?? configurationErrors[id],
                                  detailMessage: detailMessages[id]?.localizedText,
                                  artwork: artwork)
        }
    }

    func start() async {
        guard !started else { return }; started = true
        let file = stateURL
        if FileManager.default.fileExists(atPath: file.path) {
            do {
                state = try JSONDecoder().decode(State.self, from: Data(contentsOf: file))
                guard state.schemaVersion == 1 else { throw SourcePackageError.invalid(L("Unsupported extension preferences.")) }
                guard state.enabled.count <= 128, state.permissions.count <= 128,
                      state.catalogs.count <= Self.maximumCatalogCount,
                      (state.sourceCatalogs?.count ?? 0) <= 128, (state.companionGrants?.count ?? 0) <= 128 else {
                    throw SourcePackageError.invalid(L("Extension preferences exceed their size limits."))
                }
                for id in Set(state.enabled.keys).union(state.permissions.keys).union((state.sourceCatalogs ?? [:]).keys)
                    .union((state.companionGrants ?? [:]).keys) {
                    try SourcePackageRules.validateIdentifier(id)
                }
                state.chromeSourceParents = state.chromeSourceParents?.filter { id, path in
                    (try? SourcePackageRules.validateIdentifier(id)) != nil && path.hasPrefix("/") && path.utf8.count < Int(PATH_MAX)
                }
                if (state.chromeSourceParents?.count ?? 0) > 128 { state.chromeSourceParents = nil }
            } catch { state = State(); errors[Self.translationID] = L("Source extension preferences could not be read. Enable the tool explicitly.") }
        } else if !headless, sourceURL(for: Self.translationID) != nil {
            // Translation was enabled by default in MacHelper 3. Preserve that
            // existing choice; other catalog tools remain disabled until chosen.
            let legacy = stateDirectory.appendingPathComponent("extensions.json")
            let object = (try? Data(contentsOf: legacy)).flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
            let enabled = object?["enabled"] as? [String: Bool]
            if let previousChoice = enabled?[Self.translationID] {
                state.enabled[Self.translationID] = previousChoice
            } else if FileManager.default.fileExists(atPath: settingsURL(Self.translationID).path) {
                state.enabled[Self.translationID] = true
            }
        }
        if let initialCatalogURL { try? await readCatalog(initialCatalogURL) }
        for text in state.catalogs { if let url = URL(string: text) { try? await readCatalog(url) } }
        let discovered = store.discoverInstalled()
        for snapshot in discovered.packages { snapshots[snapshot.manifest.identifier] = snapshot }
        for issue in discovered.issues { if let id = issue.identifier { errors[id] = issue.message } }
        for (id, enabled) in state.enabled where enabled && sourceURL(for: id) != nil {
            do { try await activate(id, approving: state.permissions[id] == nil) }
            catch { errors[id] = error.localizedDescription; try? await recoverLastGood(id) }
        }
        notify()
    }

    func setSelectionActionsEnabled(_ enabled: Bool) {
        guard !headless, !shuttingDown, selectionActionsEnabled != enabled else { return }
        selectionActionsEnabled = enabled
        if enabled {
            synchronizeSelectionActions()
        } else {
            selectionCapability.stop()
        }
        synchronizeCompanions()
    }

    func setEnabled(_ enabled: Bool, for id: String) async throws {
        guard !shuttingDown else { throw CancellationError() }
        try checkRemoval(for: id)
        if enabled {
            try await activate(id, approving: true, download: definitions[id])
        } else {
            state.enabled[id] = false
            if state.companionGrants?[id] != nil { synchronizeCompanions() }
            try saveState()
            await stop(id)
            if state.enabled[id] == false { detailMessages[id] = nil }
        }
        notify()
    }

    private func checkRemoval(for id: String) throws {
        guard !removalsInProgress.contains(id) else {
            throw SourcePackageError.invalid(L("This extension is busy. Try again when its current operation finishes."))
        }
    }

    private func beginPreparation(for id: String) throws -> UUID {
        try checkRemoval(for: id)
        let token = UUID()
        preparations[token] = id
        return token
    }

    /// Returns any local files that could not be deleted after uninstall.
    func remove(_ id: String) async throws -> [String] {
        try SourcePackageRules.validateIdentifier(id)
        guard !shuttingDown, sourceURL(for: id) != nil else { throw CancellationError() }
        guard !updatesInProgress.contains(id), !preparations.values.contains(id),
              removalsInProgress.insert(id).inserted else {
            throw SourcePackageError.invalid(L("This extension is busy. Try again when its current operation finishes."))
        }
        defer { removalsInProgress.remove(id); notify() }
        try store.validateRemovalDirectories(stateDirectory: stateDirectory)

        // Persist the disabled state before stopping the worker. A failed cleanup
        // leaves the installation available for a retry, including across relaunch.
        if state.enabled[id] == true {
            var disabled = state
            disabled.enabled[id] = false
            try saveState(disabled)
            state = disabled
        }
        synchronizeCompanions()
        await stop(id)
        guard !shuttingDown else { throw CancellationError() }

        let owned = try removalCompanions(for: id)
        // Only the currently approved identity may receive a browser uninstall request.
        let reviewedGrant = retainedCompanionGrant(for: id)
        let eligible = (reviewedGrant?.browserCompanions ?? []).filter { $0.browser != .safari }
        let routes = Set(eligible.map { CompanionService.Route(extensionID: id, companionID: $0.identifier, browser: $0.browser) })
        let deliveries = await companionService.requestSelfUninstall(for: routes) { [weak self] route in
            guard let self, let reviewedGrant, self.removalsInProgress.contains(id),
                  self.retainedCompanionGrant(for: id) == reviewedGrant else { return false }
            // Another tool can acquire this identity, or its source can be edited,
            // between the reversible offer and the instruction to uninstall.
            return !self.otherCompanions(excluding: [id]).contains {
                $0.browser == route.browser && $0.identifier == route.companionID
            }
        }
        // Another tool can be imported or updated while the browsers respond.
        let preserved = otherCompanions(excluding: [id])
        var updated = state
        updated.enabled.removeValue(forKey: id)
        updated.permissions.removeValue(forKey: id)
        updated.companionGrants?.removeValue(forKey: id)
        updated.sourceCatalogs?.removeValue(forKey: id)
        updated.chromeSourceParents?.removeValue(forKey: id)
        let remaining: [String]
        do {
            guard !shuttingDown else { throw CancellationError() }
            remaining = try store.uninstall(identifier: id, stateDirectory: stateDirectory) {
                _ = try companionInstaller.remove(toolID: id, companions: owned, preserving: preserved)
                try saveState(updated)
            }
        } catch {
            // A browser request cannot be rolled back if the subsequent local deletion fails.
            let accepted = deliveries.compactMap { route, report -> String? in
                guard report.requested > 0 else { return nil }
                return route.browser.displayName + " · " + L("Browser profiles that accepted the uninstall request: %ld.", report.requested)
            }.sorted()
            guard !accepted.isEmpty else { throw error }
            throw SourcePackageError.invalid(([error.localizedDescription] + accepted).joined(separator: "\n"))
        }
        state = updated
        snapshots.removeValue(forKey: id)
        preparedSettings.removeValue(forKey: id)
        errors.removeValue(forKey: id)
        configurationErrors.removeValue(forKey: id)
        detailMessages.removeValue(forKey: id)
        counts.removeValue(forKey: id)
        epochs.removeValue(forKey: id)
        return remaining
    }

    func reload(_ id: String) async throws {
        guard state.enabled[id] == true else { throw SourcePackageError.invalid(L("Enable this extension before reloading it.")) }
        do { try await activate(id, approving: false) }
        catch {
            if !(error is CancellationError), state.enabled[id] == true, !shuttingDown {
                errors[id] = L("Reload failed; the last working version remains active. %@", error.localizedDescription); notify()
            }
            throw error
        }
    }

    func sourceURL(for id: String) -> URL? {
        guard let url = try? store.installedURL(for: id), FileManager.default.fileExists(atPath: url.path) else { return nil }
        return url
    }

    func editableChromeCompanion(for toolID: String) -> SourceBrowserCompanion? {
        snapshots[toolID]?.manifest.companionGrant?.browserCompanions.first {
            $0.browser == .chrome && $0.packageURL != nil
        }
    }

    private var managedSourceRoots: [URL] { [store.directory, stateDirectory, Bundle.main.bundleURL] }

    func editableCompanionSource(for item: SourceBrowserCompanion, toolID: String) -> URL? {
        guard editableChromeCompanion(for: toolID) == item, let path = state.chromeSourceParents?[toolID] else { return nil }
        return try? companionInstaller.editableSource(for: item, toolID: toolID, in: URL(fileURLWithPath: path),
                                                     excluding: managedSourceRoots)
    }

    func prepareEditableCompanionSource(for item: SourceBrowserCompanion, toolID: String, in parent: URL) async throws -> URL {
        let token = try beginPreparation(for: toolID)
        defer { preparations.removeValue(forKey: token) }
        func checkSource() throws {
            try Task.checkCancellation()
            guard !shuttingDown, editableChromeCompanion(for: toolID) == item, let root = sourceURL(for: toolID),
                  declaredCompanionGrant(at: root, for: toolID)?.browserCompanions.contains(item) == true else {
                throw BrowserSupportError.invalid(L("The browser or its companion approval changed."))
            }
        }
        try checkSource()
        let roots = managedSourceRoots
        let folder: URL
        if let existing = try companionInstaller.editableSource(for: item, toolID: toolID, in: parent, excluding: roots) {
            folder = existing
        } else {
            let archive = try await companionInstaller.fetchDevelopmentPackage(item, toolID: toolID)
            try checkSource()
            guard let created = try companionInstaller.editableSource(for: item, toolID: toolID, in: parent,
                                                                       excluding: roots, archive: archive) else {
                throw BrowserSupportError.invalid(L("The downloaded browser package failed verification."))
            }
            folder = created
        }
        var updated = state
        if updated.chromeSourceParents == nil { updated.chromeSourceParents = [:] }
        updated.chromeSourceParents?[toolID] = parent.path
        try saveState(updated)
        state = updated
        return folder
    }

    /// Reading a settings form never starts code, grants permissions, downloads
    /// source, or enables a tool. Running tools keep the schema belonging to
    /// their validated generation until the ordinary reloader replaces it.
    func prepareSettings(for id: String) async throws {
        guard !shuttingDown else { throw CancellationError() }
        try SourcePackageRules.validateIdentifier(id)
        do {
            let (snapshot, configuration) = try readSettingsSource(for: id)
            if active[id] == nil {
                snapshots[id] = snapshot
                preparedSettings[id] = configuration
            }
            configurationErrors.removeValue(forKey: id)
            notify()
        } catch {
            // A broken local edit must remain on disk. A previously validated
            // form may still be displayed, but saving always rereads the local
            // schema and refuses invalid source instead of silently using it.
            if active[id] == nil, preparedSettings[id] == nil,
               let cached = try? SourcePackageInspector.snapshot(at: cacheURL(id)),
               cached.manifest.identifier == id,
               Set(cached.manifest.permissions).isSubset(of: Set(state.permissions[id] ?? [])),
               let configuration = try? settingsConfiguration(cached, id: id) {
                preparedSettings[id] = configuration
            }
            configurationErrors[id] = L("Settings could not be read from the local source. %@", error.localizedDescription)
            notify()
            throw error
        }
    }

    func localizedText(_ text: String, for id: String) -> String {
        let snapshot = active[id]?.snapshot ?? preparedSettings[id]?.snapshot ?? snapshots[id]
        return snapshot?.localizations?.text(text, language: AppLocalization.shared.resolvedLanguage) ?? text
    }

    func settingsSchema(for id: String) -> ScriptSettingsSchema? {
        if let runtime = active[id] { return runtime.schema }
        return preparedSettings[id]?.schema
    }
    func settings(for id: String) -> [String: Any] { active[id]?.settings ?? preparedSettings[id]?.values ?? [:] }
    func promptValue(_ key: String, for id: String) throws -> String {
        guard let snapshot = active[id]?.snapshot ?? preparedSettings[id]?.snapshot,
              let schema = settingsSchema(for: id) else {
            throw SourcePackageError.invalid(L("Load this extension's validated source before editing a prompt."))
        }
        let path = try schema.promptPath(for: key)
        guard let value = snapshot.resources[path] else { throw SourcePackageError.invalid(L("The declared prompt resource is unavailable.")) }
        try ScriptPromptResource.validate(value)
        return value
    }
    func permissions(for id: String) -> [String] {
        active[id]?.snapshot.manifest.permissions ?? snapshots[id]?.manifest.permissions ?? []
    }
    /// Permission discovery reads validated source only; it never builds or runs
    /// disabled native code. Catalog installations use their manifest review.
    func requiresNativeApproval(for id: String) -> Bool {
        guard let snapshot = try? store.snapshot(for: id), snapshot.manifest.runtime == "native" else { return false }
        return !(state.permissions[id] ?? []).contains("native.execute")
    }

    func updateSetting(_ key: String, value: Any, for id: String) async throws {
        guard !shuttingDown else { throw CancellationError() }
        try checkRemoval(for: id)
        if let runtime = active[id] {
            guard let schema = runtime.schema else { throw SourcePackageError.invalid(L("This tool has no additional settings.")) }
            try schema.validate(value, for: key)
            var values = runtime.settings; values[key] = value
            try saveSettings(values, id: id)
            runtime.settings = values
            try await reload(id)
        } else {
            // Do not reuse a stale form after a disabled tool's source changed.
            // This synchronous read/validate/write cannot interleave with an
            // enable, and deliberately does not touch enabled/permission state.
            let (snapshot, configuration) = try readSettingsSource(for: id)
            guard let schema = configuration.schema else { throw SourcePackageError.invalid(L("This tool has no additional settings.")) }
            try schema.validate(value, for: key)
            var values = configuration.values; values[key] = value
            try saveSettings(values, id: id)
            snapshots[id] = snapshot
            preparedSettings[id] = PreparedSettings(snapshot: snapshot, schema: schema, values: values)
            configurationErrors.removeValue(forKey: id)
            notify()
        }
    }

    func updatePrompt(_ key: String, value: String, expectedValue: String, for id: String) async throws {
        guard !shuttingDown else { throw CancellationError() }
        try checkRemoval(for: id)
        let (snapshot, configuration) = try readSettingsSource(for: id)
        guard let displayed = active[id]?.snapshot ?? preparedSettings[id]?.snapshot,
              displayed.fingerprint == snapshot.fingerprint else {
            throw SourcePackageError.invalid(L("The extension source changed since this editor was loaded. Revert to the current source before saving again."))
        }
        let updated = try ScriptPromptResource.replace(in: snapshot, key: key, value: value, expectedValue: expectedValue)
        if active[id] != nil {
            // Avoid a competing watcher reload superseding the explicit save's
            // generation. The normal activator restores watching on success.
            reloadTasks.removeValue(forKey: id)?.cancel()
            watchers.removeValue(forKey: id)?.stop()
            defer { if state.enabled[id] == true { watch(id) } }
            try await reload(id)
        } else {
            snapshots[id] = updated
            preparedSettings[id] = PreparedSettings(snapshot: updated, schema: configuration.schema, values: configuration.values)
            configurationErrors.removeValue(forKey: id)
            notify()
        }
    }

    /// Returns the new tool's ID, or nil if the user chose its installed folder.
    @discardableResult
    func importSource(_ request: ExtensionImportRequest) async throws -> String? {
        guard !shuttingDown, !Task.isCancelled else { throw CancellationError() }
        var newID: String?
        let snapshot = try store.importSource(from: request.source) { id in
            try Task.checkCancellation()
            try checkRemoval(for: id)
            if sourceURL(for: id) == nil { newID = id }
        }
        snapshots[snapshot.manifest.identifier] = snapshot
        notify()
        return newID
    }
    func addCatalog(from url: URL) async throws {
        let catalog = url.absoluteString
        try reserveCatalog(catalog)
        defer { releaseCatalog(catalog) }
        try await readCatalog(url)
        try registerCatalog(catalog)
        notify()
    }

    func checkForUpdates(includeConfigured: Bool = true) async throws {
        guard !shuttingDown else { throw CancellationError() }
        if !includeConfigured, updateCheckGeneration != nil { return }
        let generation = UUID()
        updateCheckGeneration = generation
        defer { if updateCheckGeneration == generation { updateCheckGeneration = nil } }
        var urls = Set(includeConfigured ? state.catalogs.compactMap { URL(string: $0) } : [])
        if let marketplaceCatalogURL { urls.insert(marketplaceCatalogURL) }
        let results = await withTaskGroup(of: (URL, Result<SourceCatalog, Error>).self) { group in
            for url in urls {
                group.addTask {
                    do { return (url, .success(try await SourceCatalogLoader.load(from: url))) }
                    catch { return (url, .failure(error)) }
                }
            }
            var results: [(URL, Result<SourceCatalog, Error>)] = []
            for await result in group { results.append(result) }
            return results
        }
        try Task.checkCancellation()
        guard updateCheckGeneration == generation, !shuttingDown else { throw CancellationError() }
        var failure: Error?
        for (url, result) in results {
            switch result {
            case .success(let catalog): rememberUpdateCatalog(catalog, from: url)
            case .failure(let error): failure = error
            }
        }
        for snapshot in store.discoverInstalled().packages {
            snapshots[snapshot.manifest.identifier] = snapshot
        }
        notify()
        if let failure { throw failure }
    }

    func previewUpdate(_ id: String) async throws -> SourceExtensionUpdatePreview {
        guard !shuttingDown else { throw CancellationError() }
        let installed = try store.snapshot(for: id)
        guard let definition = newerDefinition(for: installed) else {
            throw SourcePackageError.invalid(L("No newer version is available for this extension."))
        }
        let manifest = try await SourceCatalogLoader.loadManifest(for: definition.entry, relativeTo: definition.base)
        try Task.checkCancellation()
        guard !shuttingDown else { throw CancellationError() }
        return SourceExtensionUpdatePreview(id: id, currentVersion: installed.manifest.version, catalogURL: definition.base,
            manifest: manifest, isLocallyModified: installed.isLocallyModified, entry: definition.entry, installed: installed)
    }

    func installUpdate(_ preview: SourceExtensionUpdatePreview) async throws -> URL {
        let id = preview.id
        try checkRemoval(for: id)
        guard !shuttingDown, updatesInProgress.insert(id).inserted else { throw CancellationError() }
        defer { updatesInProgress.remove(id) }
        try requireUnchangedUpdateSource(preview)
        let staged = try await store.stageUpdate(entry: preview.entry, baseURL: preview.catalogURL)
        defer { store.discardStagedUpdate(staged) }
        try Task.checkCancellation()
        try requireUnchangedUpdateSource(preview)
        guard !shuttingDown, staged.manifest == preview.manifest else { throw CancellationError() }

        let epoch = UUID()
        epochs[id] = epoch
        reloadTasks.removeValue(forKey: id)?.cancel()
        let enabled = state.enabled[id] == true
        if case .activity = detailMessages[id] { detailMessages[id] = nil }
        let previousMessage = detailMessages[id]
        let configuration = try settingsConfiguration(staged, id: id)
        var candidate: (any MacWorkerSession, Gate)?
        var backupURL: URL
        let previousWorker = active[id]?.worker
        do {
            if enabled {
                try reviewPermissions(for: staged.manifest, approved: state.permissions[id], approving: true, epoch: epoch)
                try Task.checkCancellation()
                candidate = try await makeWorker(snapshot: staged, settings: configuration.values, epoch: epoch)
            }
            try Task.checkCancellation()
            guard epochs[id] == epoch, !shuttingDown else { throw CancellationError() }
            var updatedState = state
            var origins = updatedState.sourceCatalogs ?? [:]
            if origins[id] != nil || origins.count < 128 { origins[id] = preview.catalogURL.absoluteString }
            updatedState.sourceCatalogs = origins
            if enabled { Self.recordApproval(staged.manifest, in: &updatedState) }
            else if updatedState.companionGrants?[id] != staged.manifest.companionGrant {
                updatedState.companionGrants?.removeValue(forKey: id)
            }
            watchers.removeValue(forKey: id)?.stop()
            defer { if enabled, !shuttingDown { watch(id) } }
            let committed = try store.commitUpdate(staged, replacing: preview.installed) {
                try saveState(updatedState)
            }
            backupURL = committed.backupURL
            state = updatedState
            let snapshot = committed.snapshot
            snapshots[id] = snapshot
            preparedSettings[id] = PreparedSettings(snapshot: snapshot, schema: configuration.schema, values: configuration.values)
            configurationErrors.removeValue(forKey: id)
            errors.removeValue(forKey: id)
            detailMessages[id] = nil
            if let (worker, gate) = candidate {
                active[id] = Running(snapshot: snapshot, worker: worker, gate: gate,
                                     schema: configuration.schema, settings: configuration.values)
                if pending[id] === worker { pending.removeValue(forKey: id) }
                counts[id, default: 0] += 1
                try? saveLastGood(snapshot, id: id)
                synchronizeSelectionActions()
            }
            notify()
        } catch {
            if let (worker, _) = candidate {
                if pending[id] === worker { pending.removeValue(forKey: id) }
                await worker.stop()
            }
            if epochs[id] == epoch, !shuttingDown {
                detailMessages[id] = previousMessage
                notify()
            }
            throw error
        }
        if let previousWorker { await previousWorker.stop() }
        return backupURL
    }

    private func requireUnchangedUpdateSource(_ preview: SourceExtensionUpdatePreview) throws {
        guard let current = try? store.snapshot(for: preview.id), current.fingerprint == preview.installed.fingerprint else {
            throw SourcePackageError.invalid(L("This extension changed while the update was being prepared. Check for updates and try again."))
        }
    }

    func previewMarketplaceInstall(_ request: MarketplaceInstallRequest) async throws -> MarketplaceInstallPreview {
        guard !shuttingDown else { throw CancellationError() }
        return try await MarketplaceReviewLoader.load(request)
    }

    /// Called only after the native review's explicit Install & Enable action.
    /// Existing editable copies retain their files, enabled state, and settings.
    @discardableResult
    func installReviewedMarketplaceTool(_ preview: MarketplaceInstallPreview) async throws -> Bool {
        guard !shuttingDown, !Task.isCancelled else { throw CancellationError() }
        let id = preview.request.extensionID
        guard sourceURL(for: id) == nil else { return false }
        let catalog = preview.request.catalogURL.absoluteString
        try reserveCatalog(catalog)
        defer { releaseCatalog(catalog) }
        let definition = Definition(entry: preview.entry, base: preview.request.catalogURL)
        definitions[id] = definition
        do {
            try await activate(id, approving: true, download: definition,
                expectedFileHashes: Dictionary(uniqueKeysWithValues: preview.entry.files.map { ($0.path, $0.sha256.lowercased()) }))
        } catch MarketplaceError.existingSourceChanged { notify(); return false }
        try registerCatalog(catalog)
        notify()
        return true
    }

    func stopAll() async {
        shuttingDown = true
        synchronizeCompanions()
        epochs.removeAll()
        reloadTasks.values.forEach { $0.cancel() }; reloadTasks.removeAll()
        watchers.values.forEach { $0.stop() }; watchers.removeAll()
        if !headless { selectionCapability.stop() }
        if let languageObserver { NotificationCenter.default.removeObserver(languageObserver); self.languageObserver = nil }
        let workers = active.values.map(\.worker) + Array(pending.values)
        active.removeAll(); pending.removeAll()
        for worker in workers { await worker.stop() }
    }

    // Also used by the isolated integration harness with a fake AI callback.
    func performCommand(_ request: ExtensionCommandRequest,
                        onProgress: (@MainActor (CapabilityTranslationResult) -> Void)?) async throws -> CapabilityTranslationResult {
        let id = request.id, text = request.text, sentence = request.sentence, commandIdentifier = request.commandIdentifier
        guard state.enabled[id] == true, let runtime = active[id], !shuttingDown else {
            throw SourcePackageError.invalid(L("This extension is disabled."))
        }
        guard !runtime.actionInProgress else { throw SourcePackageError.invalid(L("This extension is already processing an action.")) }
        let commands = runtime.snapshot.manifest.commands.filter { $0.trigger != "companion" }
        let command = commandIdentifier.flatMap { id in commands.first { $0.identifier == id } }
            ?? (commandIdentifier == nil ? commands.first : nil)
        guard let command else { throw SourcePackageError.invalid(L("This extension has no command.")) }
        var input: [String: Any] = ["text": text, "settings": runtime.settings]
        if let sentence {
            let selected = text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard runtime.snapshot.manifest.permissions.contains("selection.read"),
                  !selected.isEmpty, sentence.utf16.count <= HostLimits.sentenceUTF16,
                  sentence.utf8.count <= HostLimits.sentenceUTF8,
                  !sentence.contains("\0"), sentence.contains(selected) else {
                throw SourcePackageError.invalid(L("The surrounding sentence is unavailable or invalid."))
            }
            input["sentence"] = sentence
        }
        runtime.actionInProgress = true
        defer { runtime.actionInProgress = false }
        if runtime.worker.generation == nil { try await replaceWorker(runtime) }
        try Task.checkCancellation()
        guard active[id] === runtime, state.enabled[id] == true, !shuttingDown else { throw CancellationError() }
        let worker = runtime.worker, gate = runtime.gate
        gate.invoking = true; gate.calls = 0; gate.model = nil
        defer { gate.invoking = false }
        let result = try await worker.invoke(command: command.identifier, input: input) { [weak self, weak runtime] update in
            guard let self, let runtime, !Task.isCancelled, self.active[id] === runtime,
                  runtime.worker === worker, self.state.enabled[id] == true, gate.invoking,
                  let output = update["text"] as? String, !output.isEmpty, output.utf8.count <= HostLimits.panelBytes,
                  !output.contains("\0") else { return }
            onProgress?(CapabilityTranslationResult(text: output, model: gate.model,
                title: (update["title"] as? String).map { String($0.prefix(120)) }))
        }
        try Task.checkCancellation()
        guard active[id] === runtime, runtime.worker === worker, state.enabled[id] == true,
              let output = result["text"] as? String, !output.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              output.utf8.count <= HostLimits.panelBytes else { throw SourcePackageError.invalid(L("The extension returned an invalid or stale result.")) }
        return CapabilityTranslationResult(text: output, model: gate.model,
                                           title: (result["title"] as? String).map { String($0.prefix(120)) })
    }

    func workerPID(for id: String) -> Int32? { active[id]?.worker.processIdentifier }
    func activationGeneration(for id: String) -> String? { active[id]?.activationGeneration }

    private var stateURL: URL { stateDirectory.appendingPathComponent("source-extensions.json") }
    private func settingsURL(_ id: String) -> URL {
        stateDirectory.appendingPathComponent("ExtensionSettings/" + id + "/settings.json")
    }
    private func cacheURL(_ id: String) -> URL { stateDirectory.appendingPathComponent("SourceCache/" + id + ".macsource", isDirectory: true) }

    private func reserveCatalog(_ catalog: String) throws {
        let registered = Set(state.catalogs)
        let unregistered = pendingCatalogs.keys.filter { !registered.contains($0) }.count
        // A download or activation can suspend while another operation adds a catalog.
        guard registered.contains(catalog) || pendingCatalogs[catalog] != nil ||
                state.catalogs.count + unregistered < Self.maximumCatalogCount else {
            throw MarketplaceError.invalidLink(L("Too many tool catalogs are configured. Remove an unused catalog before installing another."))
        }
        pendingCatalogs[catalog, default: 0] += 1
    }

    private func releaseCatalog(_ catalog: String) {
        guard let count = pendingCatalogs[catalog] else { return }
        pendingCatalogs[catalog] = count > 1 ? count - 1 : nil
    }

    private func registerCatalog(_ catalog: String) throws {
        guard !state.catalogs.contains(catalog) else { return }
        var updated = state
        updated.catalogs.append(catalog)
        try saveState(updated)
        state = updated
    }

    private func readCatalog(_ url: URL) async throws {
        let catalog = try await SourceCatalogLoader.load(from: url)
        rememberUpdateCatalog(catalog, from: url)
        for entry in catalog.extensions where definitions[entry.identifier] == nil {
            definitions[entry.identifier] = Definition(entry: entry, base: url)
        }
    }

    private func rememberUpdateCatalog(_ catalog: SourceCatalog, from url: URL) {
        updateCatalogs[url] = Dictionary(uniqueKeysWithValues: catalog.extensions.map { ($0.identifier, $0) })
    }

    private func newerDefinition(for installed: SourcePackageSnapshot) -> Definition? {
        let id = installed.manifest.identifier
        let pinnedCatalog = state.sourceCatalogs?[id].flatMap { URL(string: $0) }
        let catalog: URL
        if let pinnedCatalog {
            catalog = pinnedCatalog
        } else if Self.legacyMarketplaceIDs.contains(id), let marketplaceCatalogURL {
            catalog = marketplaceCatalogURL
        } else {
            let registered = state.catalogs.compactMap { URL(string: $0) }.filter { updateCatalogs[$0]?[id] != nil }
            guard let only = registered.first, Set(registered).count == 1 else { return nil }
            catalog = only
        }
        guard let entry = updateCatalogs[catalog]?[id],
              SourcePackageRules.isNewerVersion(entry.version, than: installed.manifest.version) else { return nil }
        return Definition(entry: entry, base: catalog)
    }

    private func recordCatalogOrigin(_ catalog: URL, for id: String) {
        var origins = state.sourceCatalogs ?? [:]
        guard origins[id] != nil || origins.count < 128 else { return }
        origins[id] = catalog.absoluteString
        state.sourceCatalogs = origins
    }

    private func activate(_ id: String, approving: Bool, download: Definition? = nil,
                          expectedFileHashes: [String: String]? = nil) async throws {
        let epoch = try beginPreparation(for: id)
        defer { preparations.removeValue(forKey: epoch) }
        epochs[id] = epoch
        let needsDownload = sourceURL(for: id) == nil && download != nil
        let activity = DetailMessage.activity(needsDownload ? "Downloading complete extension source…" : "Validating source…")
        detailMessages[id] = activity
        defer {
            if epochs[id] == epoch, !shuttingDown, detailMessages[id] == activity {
                detailMessages[id] = nil
                notify()
            }
        }
        notify()
        let snapshot: SourcePackageSnapshot
        do {
            if let download {
                snapshot = try await store.materialize(entry: download.entry, baseURL: download.base)
            } else { snapshot = try store.snapshot(for: id) }
            guard epochs[id] == epoch, !shuttingDown else { throw CancellationError() }
            if let expectedFileHashes, snapshot.fileHashes != expectedFileHashes { throw MarketplaceError.existingSourceChanged }
            snapshots[id] = snapshot
            let approved = state.permissions[id]
            try reviewPermissions(for: snapshot.manifest, approved: approved, approving: approving, epoch: epoch)
            let schema = try parseSchema(snapshot)
            let values = try loadSettings(id, schema: schema)
            let (worker, gate) = try await makeWorker(snapshot: snapshot, settings: values, epoch: epoch)
            guard epochs[id] == epoch, !shuttingDown, !Task.isCancelled else { await worker.stop(); throw CancellationError() }
            let old = active[id]
            let runtime = Running(snapshot: snapshot, worker: worker, gate: gate, schema: schema, settings: values)
            try? saveLastGood(snapshot, id: id)
            active[id] = runtime
            preparedSettings[id] = PreparedSettings(snapshot: snapshot, schema: schema, values: values)
            configurationErrors.removeValue(forKey: id)
            if pending[id] === worker { pending.removeValue(forKey: id) }
            state.enabled[id] = true
            if approving { Self.recordApproval(snapshot.manifest, in: &state) }
            else if snapshot.manifest.companionGrant == nil { state.companionGrants?.removeValue(forKey: id) }
            if needsDownload, let download { recordCatalogOrigin(download.base, for: id) }
            if state.companionGrants?[id] != nil || old?.snapshot.manifest.companionGrant != nil { synchronizeCompanions() }
            synchronizeSelectionActions()
            if let old { await old.worker.stop() }
            guard epochs[id] == epoch, active[id] === runtime, !shuttingDown else { throw CancellationError() }
            counts[id, default: 0] += 1
            detailMessages[id] = nil
            errors.removeValue(forKey: id)
            try saveState()
            try saveSettings(values, id: id)
            watch(id)
            notify()
        } catch {
            if epochs[id] == epoch, !shuttingDown, !(error is CancellationError),
               (error as? MarketplaceError) != .existingSourceChanged {
                detailMessages[id] = active[id] == nil ? nil : .notice("Running the last working version.")
                errors[id] = error.localizedDescription
                notify()
            }
            throw error
        }
    }

    private static func recordApproval(_ manifest: SourceExtensionManifest, in state: inout State) {
        state.permissions[manifest.identifier] = manifest.permissions
        if let grant = manifest.companionGrant {
            if state.companionGrants == nil { state.companionGrants = [:] }
            state.companionGrants?[manifest.identifier] = grant
        } else { state.companionGrants?.removeValue(forKey: manifest.identifier) }
    }

    private func reviewPermissions(for manifest: SourceExtensionManifest, approved: [String]?, approving: Bool,
                                   epoch: UUID) throws {
        let id = manifest.identifier
        guard approving || approved.map({ Set(manifest.permissions).isSubset(of: Set($0)) }) == true else {
            throw SourcePackageError.invalid(L("This edit requests new permissions. Disable and re-enable the extension to approve them."))
        }
        guard !headless else {
            if manifest.companionGrant != nil { throw CancellationError() }
            return
        }
        if manifest.runtime == "native", !(approved ?? []).contains("native.execute") {
            guard approving, onApproveNativeExecution?(manifest) == true else {
                detailMessages[id] = .notice(active[id] == nil
                    ? "Native execution was not approved. The extension remains disabled."
                    : "Running the last working version; native execution was not approved.")
                notify()
                throw CancellationError()
            }
            guard epochs[id] == epoch, !shuttingDown else { throw CancellationError() }
        }
        if let grant = manifest.companionGrant, state.companionGrants?[id] != grant {
            guard approving, onApproveCompanion?(manifest, grant) == true,
                  epochs[id] == epoch, !shuttingDown else { throw CancellationError() }
        }
        if let review = SourceSelectionPermissionReview.required(requested: manifest.permissions, approved: approved ?? []) {
            guard approving else { throw CancellationError() }
            switch review {
            case .paste: guard onApproveSelectionPaste?(manifest) == true else { throw CancellationError() }
            case .replacement: guard onApproveSelectionReplacement?(manifest) == true else { throw CancellationError() }
            }
            guard epochs[id] == epoch, !shuttingDown else { throw CancellationError() }
        }
    }

    private func makeWorker(snapshot: SourcePackageSnapshot, settings: [String: Any], epoch: UUID?) async throws -> (any MacWorkerSession, Gate) {
        let id = snapshot.manifest.identifier
        let preparation = try beginPreparation(for: id)
        defer { preparations.removeValue(forKey: preparation) }
        let executable: URL
        if snapshot.matchingPrebuiltWorker != nil {
            let loader = NativePrebuiltWorkerLoader(cacheDirectory: try SourcePackageStore.nativePrebuiltCacheURL(for: id, stateDirectory: stateDirectory),
                legacyCacheDirectory: stateDirectory.appendingPathComponent("NativePrebuiltCache", isDirectory: true))
            executable = try await loader.load(snapshot: snapshot)
        } else if snapshot.manifest.runtime == "native" {
            let previousMessage = detailMessages[id]
            let activity = DetailMessage.activity("Building native extension…")
            detailMessages[id] = activity
            notify()
            defer {
                if epochs[id] == epoch, !shuttingDown, detailMessages[id] == activity {
                    detailMessages[id] = previousMessage
                    notify()
                }
            }
            let builder = NativeSourceBuilder(sdkURL: nativeSDKURL,
                cacheDirectory: try SourcePackageStore.nativeBuildCacheURL(for: id, stateDirectory: stateDirectory),
                legacyCacheDirectory: stateDirectory.appendingPathComponent("NativeBuildCache", isDirectory: true))
            executable = try await builder.build(snapshot: snapshot)
        } else { executable = workerURL }
        try Task.checkCancellation()
        guard epochs[id] == epoch, !shuttingDown else { throw CancellationError() }
        let worker = ScriptWorkerClient(executableURL: executable), gate = Gate()
        pending[id] = worker
        do {
            let commands = try await worker.load(entrySource: snapshot.entrySource, resources: snapshot.resources,
                settings: settings, permissions: snapshot.manifest.permissions,
                streamingCapabilityHandler: { [weak self, weak gate] payload, onProgress in
                    guard let self, let gate else { throw CancellationError() }
                    return try await self.transform(payload, snapshot: snapshot, gate: gate, onProgress: onProgress)
                }, capabilityHandler: { [weak self, weak gate] payload in
                    guard let self, let gate else { throw CancellationError() }
                    return try await self.transform(payload, snapshot: snapshot, gate: gate, onProgress: nil)
                })
            guard snapshot.manifest.commands.allSatisfy({ commands.contains($0.identifier) }) else {
                throw SourcePackageError.invalid(L("The source does not implement every command declared by its manifest."))
            }
            try Task.checkCancellation()
            guard epochs[id] == epoch, !shuttingDown else { throw CancellationError() }
            return (worker, gate)
        } catch {
            if pending[id] === worker { pending.removeValue(forKey: id) }
            await worker.stop()
            throw error
        }
    }

    private func transform(_ payload: [String: Any], snapshot: SourcePackageSnapshot, gate: Gate,
                           onProgress: (@MainActor ([String: Any]) -> Void)?) async throws -> [String: Any] {
        guard gate.invoking, !shuttingDown, snapshot.manifest.permissions.contains("ai.transform") else {
            throw SourcePackageError.invalid(L("AI requests require an explicit current tool action."))
        }
        try Task.checkCancellation()
        if let invocation = gate.companion {
            guard companionRuntime(invocation.route, generation: invocation.generation,
                                   command: invocation.command)?.gate === gate else {
                throw CompanionService.Failure.unavailable
            }
        }
        gate.calls += 1
        guard gate.calls <= (gate.companion == nil ? HostLimits.commandAICalls : HostLimits.companionAICalls) else {
            throw SourcePackageError.invalid(L("This tool exceeded the AI calls allowed for one action."))
        }
        var payload = payload
        if gate.companion != nil { payload.removeValue(forKey: "model") }
        if let test = testStreamingTransform, let onProgress {
            let result = try await test(payload) { update in
                guard gate.invoking, !Task.isCancelled else { return }
                if let model = update["model"] as? String { gate.model = model }
                onProgress(update)
            }
            gate.model = result["model"] as? String
            return result
        }
        if let test = testTransform {
            let result = try await test(payload); gate.model = result["model"] as? String; return result
        }
        let action = payload["action"] as? String ?? "translate"
        guard ["translate", "polish"].contains(action), let text = payload["text"] as? String else {
            throw SourcePackageError.invalid(L("The extension requested an unsupported AI transformation."))
        }
        let request = try CapabilityAIRequest(action: action, text: text,
            targetLanguage: payload["targetLanguage"] as? String, tone: payload["tone"] as? String,
            model: payload["model"] as? String ?? "", guidance: payload["guidance"] as? String,
            systemPrompt: payload["systemPrompt"] as? String)
        let client = NativeHelperTransformClient(executableURL: helperURL)
        let response: CapabilityAIResponse
        if let onProgress {
            // A single consumer preserves delta order and drains every queued
            // update before the terminal result can mark the panel complete.
            let channel = AsyncStream<(String, String?)>.makeStream()
            let pump = Task { @MainActor in
                var text = ""
                for await (delta, model) in channel.stream {
                    guard !Task.isCancelled, gate.invoking, !self.shuttingDown else { break }
                    text += delta
                    if let model { gate.model = model }
                    onProgress(["text": text, "delta": delta, "model": gate.model as Any? ?? NSNull()])
                }
            }
            defer { channel.continuation.finish(); pump.cancel() }
            response = try await client.transform(request) { delta, model in
                channel.continuation.yield((delta, model))
            }
            channel.continuation.finish()
            await pump.value
        } else { response = try await client.transform(request) }
        try Task.checkCancellation()
        gate.model = response.model
        return ["text": response.text ?? "", "model": response.model as Any? ?? NSNull()]
    }

    private func replaceWorker(_ runtime: Running) async throws {
        let id = runtime.snapshot.manifest.identifier
        let epoch = epochs[id]
        let (worker, gate) = try await makeWorker(snapshot: runtime.snapshot, settings: runtime.settings, epoch: epoch)
        guard active[id] === runtime, state.enabled[id] == true, !shuttingDown, epochs[id] == epoch else {
            if pending[id] === worker { pending.removeValue(forKey: id) }
            await worker.stop()
            throw CancellationError()
        }
        runtime.worker = worker; runtime.gate = gate
        if pending[id] === worker { pending.removeValue(forKey: id) }
        synchronizeSelectionActions()
        notify()
    }
    private func stop(_ id: String) async {
        let stopGeneration = UUID()
        preparations[stopGeneration] = id
        defer { preparations.removeValue(forKey: stopGeneration) }
        epochs[id] = stopGeneration
        reloadTasks.removeValue(forKey: id)?.cancel()
        watchers.removeValue(forKey: id)?.stop()
        let candidate = pending.removeValue(forKey: id)
        let runtime = active.removeValue(forKey: id)
        if let runtime { preparedSettings[id] = PreparedSettings(snapshot: runtime.snapshot, schema: runtime.schema, values: runtime.settings) }
        synchronizeSelectionActions()
        if let candidate { await candidate.stop() }
        if let runtime { await runtime.worker.stop() }
    }
    private func watch(_ id: String) {
        guard !removalsInProgress.contains(id), watchers[id] == nil, let url = sourceURL(for: id) else { return }
        let watcher = SourceFileWatcher(rootURL: url) { [weak self] in
            Task { @MainActor [weak self] in
                guard let self, !self.shuttingDown, !self.removalsInProgress.contains(id) else { return }
                if self.state.companionGrants?[id] != nil { self.synchronizeCompanions() }
                guard self.state.enabled[id] == true else { return }
                self.reloadTasks[id]?.cancel()
                self.reloadTasks[id] = Task { [weak self] in try? await self?.reload(id) }
            }
        }
        watchers[id] = watcher; watcher.start()
    }
    private func parseSchema(_ snapshot: SourcePackageSnapshot) throws -> ScriptSettingsSchema? {
        guard let path = snapshot.manifest.settingsSchema else { return nil }
        guard let text = snapshot.resources[path] else { throw SourcePackageError.invalid(L("The settings schema is missing.")) }
        let schema = try ScriptSettingsSchema(data: Data(text.utf8))
        try schema.validatePromptResources(in: snapshot)
        return schema
    }
    private func readSettingsSource(for id: String) throws -> (SourcePackageSnapshot, PreparedSettings) {
        let snapshot = try store.snapshot(for: id)
        return (snapshot, try settingsConfiguration(snapshot, id: id))
    }
    private func settingsConfiguration(_ snapshot: SourcePackageSnapshot, id: String) throws -> PreparedSettings {
        let schema = try parseSchema(snapshot)
        return PreparedSettings(snapshot: snapshot, schema: schema, values: try loadSettings(id, schema: schema))
    }
    private func loadSettings(_ id: String, schema: ScriptSettingsSchema?) throws -> [String: Any] {
        guard let schema else { return [:] }
        let url = settingsURL(id)
        let values = (try? Data(contentsOf: url)).flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] } ?? [:]
        return schema.normalized(values)
    }
    private func saveSettings(_ values: [String: Any], id: String) throws {
        try privateJSON(values, to: settingsURL(id))
    }
    private func saveState(_ value: State? = nil) throws {
        try FileManager.default.createDirectory(at: stateDirectory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let staged = stateDirectory.appendingPathComponent(".source-preferences-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: staged) }
        try JSONEncoder().encode(value ?? state).write(to: staged)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: staged.path)
        guard Darwin.rename(staged.path, stateURL.path) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
    }
    private func privateJSON(_ value: Any, to url: URL) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try JSONSerialization.data(withJSONObject: value, options: [.sortedKeys, .prettyPrinted]).write(to: url, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }
    private func saveLastGood(_ snapshot: SourcePackageSnapshot, id: String) throws {
        let destination = cacheURL(id)
        try FileManager.default.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let stage = destination.deletingLastPathComponent().appendingPathComponent(".candidate-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: stage) }
        try FileManager.default.copyItem(at: snapshot.rootURL, to: stage)
        guard try SourcePackageInspector.snapshot(at: stage).fingerprint == snapshot.fingerprint else { return }
        let previous = destination.deletingLastPathComponent().appendingPathComponent(".previous-" + UUID().uuidString)
        if FileManager.default.fileExists(atPath: destination.path) { try FileManager.default.moveItem(at: destination, to: previous) }
        do { try FileManager.default.moveItem(at: stage, to: destination) }
        catch { if FileManager.default.fileExists(atPath: previous.path) { try? FileManager.default.moveItem(at: previous, to: destination) }; throw error }
        try? FileManager.default.removeItem(at: previous)
    }
    private func recoverLastGood(_ id: String) async throws {
        let epoch = epochs[id]
        guard FileManager.default.fileExists(atPath: cacheURL(id).path) else { return }
        let snapshot = try SourcePackageInspector.snapshot(at: cacheURL(id))
        guard snapshot.manifest.identifier == id,
              Set(snapshot.manifest.permissions).isSubset(of: Set(state.permissions[id] ?? [])),
              snapshot.manifest.companionGrant == state.companionGrants?[id] else { return }
        let schema = try parseSchema(snapshot), values = try loadSettings(id, schema: schema)
        let (worker, gate) = try await makeWorker(snapshot: snapshot, settings: values, epoch: epoch)
        guard !shuttingDown, state.enabled[id] == true, epochs[id] == epoch else {
            if pending[id] === worker { pending.removeValue(forKey: id) }
            await worker.stop()
            throw CancellationError()
        }
        active[id] = Running(snapshot: snapshot, worker: worker, gate: gate, schema: schema, settings: values)
        preparedSettings[id] = PreparedSettings(snapshot: snapshot, schema: schema, values: values)
        if pending[id] === worker { pending.removeValue(forKey: id) }
        synchronizeSelectionActions()
        detailMessages[id] = .notice("Running the last working version while local edits are invalid.")
        watch(id)
    }
    private func synchronizeSelectionActions(invalidateCurrent: Bool = false) {
        guard !headless, !shuttingDown, selectionActionsEnabled else { return }
        let actions: [CapabilitySelectionAction] = active.keys.sorted().flatMap { id -> [CapabilitySelectionAction] in
            guard let runtime = active[id], state.enabled[id] == true, shouldMonitor(runtime.snapshot) else { return [] }
            return runtime.snapshot.manifest.commands.filter { $0.trigger == "selection" }.map { command in
                CapabilitySelectionAction(identifier: id + "/" + command.identifier, generation: runtime.activationGeneration,
                    title: localizedText(command.title, for: id), systemSymbolName: command.systemSymbolName,
                    allowsReplacement: runtime.snapshot.manifest.permissions.contains("selection.replace"),
                    allowsPaste: runtime.snapshot.manifest.permissions.contains("selection.paste")) { [weak self, weak runtime] input, progress in
                    guard let self, let runtime, self.selectionActionsEnabled, self.active[id] === runtime else {
                        throw CancellationError()
                    }
                    let commands: any ExtensionCommands = self
                    let request = ExtensionCommandRequest(id: id, text: input.text, sentence: input.sentence,
                                                          commandIdentifier: command.identifier)
                    return try await commands.performCommand(request, onProgress: progress)
                }
            }
        }
        selectionCapability.setActions(actions, invalidateCurrent: invalidateCurrent)
        selectionCapability.onStatusChange = { [weak self] in self?.notify() }
        if actions.isEmpty { selectionCapability.stop() }
        else { selectionCapability.start() }
    }

    private func shouldMonitor(_ snapshot: SourcePackageSnapshot) -> Bool {
        !headless && snapshot.manifest.permissions.contains("selection.read") && snapshot.manifest.permissions.contains("ui.panel") &&
            snapshot.manifest.commands.contains { $0.trigger == "selection" }
    }
    private func knownCompanions(for id: String) -> [SourceBrowserCompanion] {
        let grants = [state.companionGrants?[id], snapshots[id]?.manifest.companionGrant,
                      preparedSettings[id]?.snapshot.manifest.companionGrant, active[id]?.snapshot.manifest.companionGrant]
        return grants.compactMap { $0 }.flatMap(\.browserCompanions)
    }

    private func removalCompanions(for id: String) throws -> [SourceBrowserCompanion] {
        let roots = try store.backupURLs(for: id) + [cacheURL(id), store.installedURL(for: id)]
        return knownCompanions(for: id) + roots.compactMap { declaredCompanionGrant(at: $0, for: id) }
            .flatMap(\.browserCompanions)
    }

    private func otherCompanions(excluding removed: Set<String>) -> [SourceBrowserCompanion] {
        let ids = Set(snapshots.keys).union((state.companionGrants ?? [:]).keys).union(errors.keys)
        return ids.subtracting(removed).flatMap { id in
            let current = sourceURL(for: id).flatMap { declaredCompanionGrant(at: $0, for: id) }
            return knownCompanions(for: id) + (current?.browserCompanions ?? [])
        }
    }

    func removalCompanionBrowsers(for ids: [String]) -> [SourceCompanionBrowser] {
        let others = otherCompanions(excluding: Set(ids))
        let selected = ids.flatMap { (try? removalCompanions(for: $0)) ?? knownCompanions(for: $0) }
        let exclusive = selected.filter { item in
            !others.contains { $0.browser == item.browser && $0.identifier == item.identifier }
        }
        return SourceCompanionBrowser.allCases.filter(Set(exclusive.map(\.browser)).contains)
    }

    func approvedBrowserCompanions(for id: String) -> [SourceBrowserCompanion] {
        guard state.enabled[id] == true, !removalsInProgress.contains(id) else { return [] }
        return retainedCompanionGrant(for: id)?.browserCompanions ?? []
    }

    func hasConnectedBrowserCompanion(for id: String, browser: SourceCompanionBrowser) -> Bool {
        guard let companion = approvedBrowserCompanions(for: id).first(where: { $0.browser == browser }) else { return false }
        return companionService.isConnected(.init(extensionID: id, companionID: companion.identifier, browser: browser))
    }

    private func retainedCompanionGrant(for id: String) -> SourceCompanionGrant? {
        guard !shuttingDown, state.permissions[id]?.contains(SourceCompanionGrant.permission) == true,
              let grant = state.companionGrants?[id],
              let source = sourceURL(for: id),
              declaredCompanionGrant(at: source, for: id) == grant else { return nil }
        return grant
    }

    private func declaredCompanionGrant(at source: URL, for id: String) -> SourceCompanionGrant? {
        guard let directory = try? source.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey]),
              directory.isDirectory == true, directory.isSymbolicLink != true else { return nil }
        let url = source.appendingPathComponent("extension.json")
        let limit = 64 * 1024
        guard let file = try? url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey]),
              file.isRegularFile == true, file.isSymbolicLink != true, (file.fileSize ?? limit + 1) <= limit,
              let data = try? Data(contentsOf: url, options: .mappedIfSafe), data.count <= limit,
              let manifest = try? JSONDecoder().decode(SourceExtensionManifest.self, from: data),
              manifest.identifier == id, (try? manifest.validate()) != nil else { return nil }
        return manifest.companionGrant
    }

    private func companionRuntime(_ route: CompanionService.Route, generation: String, command: String?) -> Running? {
        let id = route.extensionID
        guard selectionActionsEnabled, !removalsInProgress.contains(id), state.enabled[id] == true, let runtime = active[id],
              runtime.activationGeneration == generation,
              let grant = retainedCompanionGrant(for: id), runtime.snapshot.manifest.companionGrant == grant,
              command.map(grant.commands.contains) ?? true,
              grant.browserCompanions.contains(where: { $0.browser == route.browser && $0.identifier == route.companionID }) else { return nil }
        return runtime
    }

    func performCompanionCommand(_ request: CompanionCommandRequest) async throws -> String {
        let route = request.route, generation = request.generation, command = request.command, payload = request.payload
        guard let runtime = companionRuntime(route, generation: generation, command: command) else {
            throw CompanionService.Failure.unavailable
        }
        guard !runtime.actionInProgress else { throw CompanionService.Failure.busy }
        runtime.actionInProgress = true
        defer { runtime.actionInProgress = false }

        if runtime.worker.generation == nil { try await replaceWorker(runtime) }
        try Task.checkCancellation()
        guard companionRuntime(route, generation: generation, command: command) === runtime else {
            throw CompanionService.Failure.unavailable
        }
        let worker = runtime.worker
        let gate = runtime.gate
        gate.companion = CompanionInvocation(route: route, generation: generation, command: command)
        gate.invoking = true; gate.calls = 0; gate.model = nil
        defer { gate.invoking = false; gate.companion = nil }
        let result = try await worker.invoke(command: command, input: ["text": payload, "settings": runtime.settings],
                                             onProgress: nil)
        try Task.checkCancellation()
        guard companionRuntime(route, generation: generation, command: command) === runtime, runtime.worker === worker else {
            throw CompanionService.Failure.unavailable
        }
        guard let text = result["text"] as? String else { throw CompanionService.Failure.failed }
        return text
    }

    private func synchronizeCompanions() {
        guard !headless else { return }
        var routes: [CompanionService.Route: String?] = [:]
        for id in (state.companionGrants ?? [:]).keys {
            guard let grant = retainedCompanionGrant(for: id) else { continue }
            let runtime = active[id]
            let enabled = selectionActionsEnabled && !removalsInProgress.contains(id) && state.enabled[id] == true && runtime?.snapshot.manifest.companionGrant == grant
            for companion in grant.browserCompanions {
                let route = CompanionService.Route(extensionID: id, companionID: companion.identifier, browser: companion.browser)
                routes.updateValue(enabled ? runtime?.activationGeneration : nil, forKey: route)
            }
            watch(id)
        }
        companionService.setRoutes(routes)
    }

    private func notify() {
        synchronizeCompanions()
        onChange?()
    }
}
