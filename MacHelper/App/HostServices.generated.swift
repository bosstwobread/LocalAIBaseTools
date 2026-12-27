// Generated from Shared/host-services.json. Do not edit.
// Regenerate with python3 scripts/generate-host-services.py
import Foundation
import MacHelper
import MacHelperCapabilities

@MainActor
protocol ExtensionImportRequestFields {
    var source: URL { get }
}
extension ExtensionImportRequest: ExtensionImportRequestFields {}

@MainActor
protocol ExtensionCommandRequestFields {
    var id: String { get }
    var text: String { get }
    var sentence: String? { get }
    var commandIdentifier: String? { get }
}
extension ExtensionCommandRequest: ExtensionCommandRequestFields {}

@MainActor
protocol CompanionCommandRequestFields {
    var command: String { get }
    var payload: String { get }
}
extension CompanionCommandRequest: CompanionCommandRequestFields {}

@MainActor
protocol ExtensionLifecycle: AnyObject {
    var tools: [SourceToolInfo] { get }
    func setEnabled(_ enabled: Bool, for id: String) async throws
    func remove(_ id: String) async throws -> [String]
    func reload(_ id: String) async throws
    func sourceURL(for id: String) -> URL?
    func importSource(_ request: ExtensionImportRequest) async throws -> String?
}

@MainActor
protocol ExtensionSettings: AnyObject {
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
