// Generated from Shared/host-services.json. Do not edit.
// Regenerate with python3 scripts/generate-host-services.py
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
    let trigger: String?
}

struct CompanionCommandRequest {
    let route: HostCompanionRoute
    let command: String
    let payload: String
    let context: CompanionCommandContext
}

struct SourceToolInfo {
    let id: String
    let displayName: String
    let summary: String
    let version: String
    let runtime: String
    let isEnabled: Bool
    let context: SourceToolInfoContext
}

@MainActor
protocol ExtensionLifecycle: AnyObject {
    var tools: [SourceToolInfo] { get }
    func setEnabled(_ enabled: Bool, for id: String) async throws
    func remove(_ id: String) async throws -> [String]
    func reload(_ id: String) async throws
    func sourceURL(for id: String) -> URL?
    func importSource(_ request: ExtensionImportRequest) async throws -> String?
    func permissions(for id: String) -> [String]
}

@MainActor
protocol ExtensionSettings: AnyObject {
    func settingsSchema(for id: String) -> ScriptSettingsSchema?
    func settings(for id: String) -> [String: Any]
    func updateSetting(_ key: String, value: Any, for id: String) async throws
}

@MainActor
protocol ExtensionMarketplace: AnyObject {
    func previewMarketplaceInstall(_ request: MarketplaceInstallRequest) async throws -> MarketplaceInstallPreview
    func installReviewedMarketplaceTool(_ preview: MarketplaceInstallPreview) async throws -> Bool
}

@MainActor
protocol ExtensionCommands: AnyObject {
    func performCommand(_ request: ExtensionCommandRequest, onProgress: (@MainActor (CapabilityTranslationResult) -> Void)?) async throws -> CapabilityTranslationResult
}

@MainActor
protocol CompanionCommands: AnyObject {
    func performCompanionCommand(_ request: CompanionCommandRequest) async throws -> String
}

@MainActor
protocol ExtensionLibrary: ExtensionLifecycle, ExtensionSettings, ExtensionMarketplace, ExtensionCommands, CompanionCommands {}
