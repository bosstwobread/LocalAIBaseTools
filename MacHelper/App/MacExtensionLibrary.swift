import Foundation
import MacHelper
import MacHelperCapabilities

struct ExtensionImportRequest {
    let source: URL
}

struct ExtensionCommandRequest {
    let id: String
    let text: String
    let sentence: String?
    let commandIdentifier: String?
}

// Keep the existing Swift call sites on the same request path as the desktop UI.
extension ExtensionLifecycle {
    @discardableResult
    func importSource(from url: URL) async throws -> String? {
        try await importSource(ExtensionImportRequest(source: url))
    }
}

extension ExtensionCommands {
    func performCommand(for id: String, text: String, sentence: String? = nil, commandIdentifier: String? = nil,
                        onProgress: (@MainActor (CapabilityTranslationResult) -> Void)? = nil) async throws -> CapabilityTranslationResult {
        try await performCommand(ExtensionCommandRequest(id: id, text: text, sentence: sentence,
                                                       commandIdentifier: commandIdentifier), onProgress: onProgress)
    }
}

/// Browser setup needs the reviewed companion identity, never direct worker access.
@MainActor
protocol MacCompanionSetup: ExtensionLifecycle {
    var companionInstaller: ManagedCompanionInstaller { get }
    func activationGeneration(for id: String) -> String?
    func approvedBrowserCompanions(for id: String) -> [SourceBrowserCompanion]
    func editableChromeCompanion(for toolID: String) -> SourceBrowserCompanion?
    func editableCompanionSource(for item: SourceBrowserCompanion, toolID: String) -> URL?
    func prepareEditableCompanionSource(for item: SourceBrowserCompanion, toolID: String, in parent: URL) async throws -> URL
}

/// AppKit-specific reviews, editable sources and native worker management refine the shared interfaces.
@MainActor
protocol MacExtensionLibrary: AnyObject, MacCompanionSetup, ExtensionSettings, ExtensionMarketplace,
                              ExtensionCommands, CompanionCommands {
    var onChange: (() -> Void)? { get set }
    var onApproveNativeExecution: ((SourceExtensionManifest) -> Bool)? { get set }
    var onApproveSelectionReplacement: ((SourceExtensionManifest) -> Bool)? { get set }
    var onApproveSelectionPaste: ((SourceExtensionManifest) -> Bool)? { get set }
    var onApproveCompanion: ((SourceExtensionManifest, SourceCompanionGrant) -> Bool)? { get set }
    func start() async
    func stopAll() async
    func setSelectionActionsEnabled(_ enabled: Bool)
    func permissions(for id: String) -> [String]
    func removalCompanionBrowsers(for ids: [String]) -> [SourceCompanionBrowser]
    func hasConnectedBrowserCompanion(for id: String, browser: SourceCompanionBrowser) -> Bool
    func prepareSettings(for id: String) async throws
    func settingsSchema(for id: String) -> ScriptSettingsSchema?
    func localizedText(_ text: String, for id: String) -> String
    func promptValue(_ key: String, for id: String) throws -> String
    func updatePrompt(_ key: String, value: String, expectedValue: String, for id: String) async throws
    func addCatalog(from url: URL) async throws
    func checkForUpdates(includeConfigured: Bool) async throws
    func previewUpdate(_ id: String) async throws -> SourceExtensionUpdatePreview
    func installUpdate(_ preview: SourceExtensionUpdatePreview) async throws -> URL
}
