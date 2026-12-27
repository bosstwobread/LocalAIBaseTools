// Generated from Shared/host-services.json. Do not edit.
// Regenerate with python3 scripts/generate-host-services.py
import Foundation

public enum HostLimits {
    public static let sourceRuntimeTextBytes = 98304
    public static let sentenceUTF16 = 2000
    public static let sentenceUTF8 = 8000
    public static let phraseUTF16 = 128
    public static let companionBytes = 32768
    public static let panelBytes = 96000
    public static let commandAICalls = 8
    public static let companionAICalls = 1
    public static let sourceFiles = 128
    public static let sourceFileBytes = 524288
    public static let sourcePackageBytes = 4194304
    public static let sourceCommands = 16
    public static let catalogBytes = 1048576
    public static let requestIDBytes = 128
    public static let providerResponseBytes = 2097152
    public static let providerModels = 256
    public static let workerFrameBytes = 262144
    public static let companionFrameBytes = 131072
}

public enum SourceCompanionBrowser: String, Codable, CaseIterable, Sendable {
    case chrome, edge, firefox, safari
}

public enum HelperAction: String, Codable, CaseIterable, Sendable {
    case ping, listModels, translate, polish, searchExtensions
}

public enum HostCompanionFailure: String, Codable, CaseIterable, Sendable {
    case invalid, unavailable, busy, failed
}

public enum AIAuth: String, Codable, CaseIterable, Sendable {
    case cli, local, apiKey, account
}

public enum AIFormat: String, Codable, CaseIterable, Sendable {
    case cli, ollama, completions, responses, messages
}

public struct HelperRequest: Equatable, Sendable, Decodable {
    public let id: String
    public let action: HelperAction
    public let text: String?
    public let targetLanguage: String?
    public let tone: String?
    public let model: String?
    public let provider: String?
    public let baseURL: String?
    public let guidance: String?
    public let stream: Bool?
    public let systemPrompt: String?
    public let interfaceLanguage: String?

    public init(id: String, action: HelperAction, text: String? = nil, targetLanguage: String? = nil, tone: String? = nil, model: String? = nil, provider: String? = nil, baseURL: String? = nil, guidance: String? = nil, stream: Bool? = nil, systemPrompt: String? = nil, interfaceLanguage: String? = nil) {
        self.id = id
        self.action = action
        self.text = text
        self.targetLanguage = targetLanguage
        self.tone = tone
        self.model = model
        self.provider = provider
        self.baseURL = baseURL
        self.guidance = guidance
        self.stream = stream
        self.systemPrompt = systemPrompt
        self.interfaceLanguage = interfaceLanguage
    }
}

public struct AIProviderAnswer: Equatable, Sendable {
    public let text: String
    public let model: String

    public init(text: String, model: String) {
        self.text = text
        self.model = model
    }
}

public struct WorkerInput {
    public let text: String
    public let settings: [String: Any]
    public let sentence: String?

    public init(text: String, settings: [String: Any], sentence: String? = nil) {
        self.text = text
        self.settings = settings
        self.sentence = sentence
    }
}

public struct WorkerOutput: Equatable, Sendable {
    public let text: String
    public let title: String?

    public init(text: String, title: String? = nil) {
        self.text = text
        self.title = title
    }
}

public struct SourceExtensionCommand: Equatable, Sendable, Codable {
    public let identifier: String
    public let title: String
    public let trigger: String
    public let systemSymbolName: String?

    public init(identifier: String, title: String, trigger: String, systemSymbolName: String? = nil) {
        self.identifier = identifier
        self.title = title
        self.trigger = trigger
        self.systemSymbolName = systemSymbolName
    }
}

public struct SourceBrowserCompanion: Equatable, Sendable, Codable {
    public let browser: SourceCompanionBrowser
    public let identifier: String
    public let storeURL: String?
    public let packageURL: String?
    public let packageSHA256: String?
    public let sourceURL: String?

    public init(browser: SourceCompanionBrowser, identifier: String, storeURL: String? = nil, packageURL: String? = nil, packageSHA256: String? = nil, sourceURL: String? = nil) {
        self.browser = browser
        self.identifier = identifier
        self.storeURL = storeURL
        self.packageURL = packageURL
        self.packageSHA256 = packageSHA256
        self.sourceURL = sourceURL
    }
}

public struct SourceCompanion: Equatable, Sendable, Codable {
    public let chromeExtensionID: String?
    public let browsers: [SourceBrowserCompanion]?
}

public struct SourceExtensionManifest: Equatable, Sendable, Codable {
    public let schemaVersion: Int
    public let runtime: String
    public let identifier: String
    public let displayName: String
    public let version: String
    public let summary: String
    public let entryPoint: String
    public let permissions: [String]
    public let commands: [SourceExtensionCommand]
    public let settingsSchema: String?
    public let localizations: String?
    public let icon: String?
    public let companion: SourceCompanion?
    public let prebuiltWorker: SourcePrebuiltWorker?

    public init(schemaVersion: Int = 2, runtime: String = "javascript", identifier: String, displayName: String, version: String, summary: String, entryPoint: String = "main.js", permissions: [String], commands: [SourceExtensionCommand], settingsSchema: String? = nil, localizations: String? = nil, icon: String? = nil, companion: SourceCompanion? = nil, prebuiltWorker: SourcePrebuiltWorker? = nil) {
        self.schemaVersion = schemaVersion
        self.runtime = runtime
        self.identifier = identifier
        self.displayName = displayName
        self.version = version
        self.summary = summary
        self.entryPoint = entryPoint
        self.permissions = permissions
        self.commands = commands
        self.settingsSchema = settingsSchema
        self.localizations = localizations
        self.icon = icon
        self.companion = companion
        self.prebuiltWorker = prebuiltWorker
    }
}

public struct SourceCatalogFile: Equatable, Sendable, Codable {
    public let path: String
    public let url: String
    public let sha256: String
    public let size: Int?

    public init(path: String, url: String, sha256: String, size: Int? = nil) {
        self.path = path
        self.url = url
        self.sha256 = sha256
        self.size = size
    }
}

public struct SourceCatalogEntry: Equatable, Sendable, Codable {
    public let identifier: String
    public let displayName: String
    public let version: String
    public let summary: String
    public let files: [SourceCatalogFile]

    public init(identifier: String, displayName: String, version: String, summary: String, files: [SourceCatalogFile]) {
        self.identifier = identifier
        self.displayName = displayName
        self.version = version
        self.summary = summary
        self.files = files
    }
}

public struct SourceCatalog: Equatable, Sendable, Codable {
    public let schemaVersion: Int
    public let extensions: [SourceCatalogEntry]

    public init(schemaVersion: Int = 1, extensions: [SourceCatalogEntry]) {
        self.schemaVersion = schemaVersion
        self.extensions = extensions
    }
}

public struct ScriptSettingOption: Equatable, Sendable {
    public let value: String
    public let label: String

    public init(value: String, label: String) {
        self.value = value
        self.label = label
    }
}

public struct ScriptSettingField {
    public let key: String
    public let label: String
    public let type: String
    public let defaultValue: Any
    public let options: [ScriptSettingOption]
    public let path: String?

    public init(key: String, label: String, type: String, defaultValue: Any, options: [ScriptSettingOption], path: String? = nil) {
        self.key = key
        self.label = label
        self.type = type
        self.defaultValue = defaultValue
        self.options = options
        self.path = path
    }
}

public struct HostCompanionRoute: Hashable, Sendable {
    public let extensionID: String
    public let companionID: String
    public let browser: SourceCompanionBrowser

    public init(extensionID: String, companionID: String, browser: SourceCompanionBrowser) {
        self.extensionID = extensionID
        self.companionID = companionID
        self.browser = browser
    }
}

public struct HostCompanionStatus: Equatable, Sendable, Codable {
    public let type: String
    public let enabled: Bool

    public init(type: String = "status", enabled: Bool) {
        self.type = type
        self.enabled = enabled
    }
}

public struct HostCompanionReply: Equatable, Sendable, Codable {
    public let ok: Bool
    public let payload: String?
    public let error: String?

    public init(ok: Bool, payload: String? = nil, error: String? = nil) {
        self.ok = ok
        self.payload = payload
        self.error = error
    }
}

public struct ScriptSettingsSchema {
    public let fields: [ScriptSettingField]
}

public struct MarketplaceInstallRequest: Equatable, Sendable {
    public let catalogURL: URL
    public let extensionID: String
    let context: MarketplaceInstallContext
}

public struct MarketplaceInstallPreview: Equatable, Sendable {
    public let request: MarketplaceInstallRequest
    public let entry: SourceCatalogEntry
    public let manifest: SourceExtensionManifest
}

public struct AIRoute: Equatable, Sendable {
    public let auth: AIAuth
    public let format: AIFormat
    public let baseURL: String
    public let onlyModel: String

    public init(auth: AIAuth, format: AIFormat, baseURL: String, onlyModel: String) {
        self.auth = auth
        self.format = format
        self.baseURL = baseURL
        self.onlyModel = onlyModel
    }
}

public struct AIConnectionChoice: Equatable, Sendable {
    public let id: AIProvider
    public let model: String

    public init(id: AIProvider, model: String) {
        self.id = id
        self.model = model
    }
}

@MainActor
public protocol AnswerService: AnyObject {
    func transform(_ payload: HelperRequest) async throws -> AIProviderAnswer
    func testConnection() async throws
}

@MainActor
public protocol WorkerService: AnyObject {
    func invoke(command: String, input: WorkerInput, onProgress: (@MainActor (WorkerOutput) -> Void)?) async throws -> WorkerOutput
}
