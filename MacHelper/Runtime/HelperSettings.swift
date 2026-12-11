import Foundation

public enum AIProvider: String, Codable, CaseIterable, Sendable {
    case chatGPT = "chatgpt"
    case deepseekAccount = "deepseek-account"
    case githubCopilot = "github-copilot"
    case poeAccount = "poe-account"
    case openAIAPI = "openai-api"
    case gemini, grok, perplexity, mistral, meta, poe
    case ollama
    case lmStudio = "lmstudio"
    case doubao, qwen, kimi, hunyuan, deepseek, claude

    public var isCloud: Bool {
        switch self {
        case .doubao, .qwen, .kimi, .hunyuan, .deepseek, .claude,
             .openAIAPI, .gemini, .grok, .perplexity, .mistral, .meta, .poe, .poeAccount: return true
        default: return false
        }
    }
    public var usesPoe: Bool { self == .poe || self == .poeAccount }
    public var usesManualKey: Bool { isCloud && self != .poeAccount }

    public var usesLocalAddress: Bool { self == .ollama || self == .lmStudio }
    public var setupURL: URL? {
        let address: String
        switch self {
        case .chatGPT: address = "https://developers.openai.com/codex/cli/"
        case .deepseekAccount: address = "https://www.deepseek.com/"
        case .openAIAPI: address = "https://platform.openai.com/api-keys"
        case .gemini: address = "https://aistudio.google.com/apikey"
        case .grok: address = "https://console.x.ai/"
        case .perplexity: address = "https://docs.perplexity.ai/docs/orchestrator/quickstart"
        case .mistral: address = "https://console.mistral.ai/"
        case .meta: address = "https://dev.meta.ai/docs/quickstart"
        case .githubCopilot: address = "https://docs.github.com/en/copilot/how-tos/copilot-cli/set-up-copilot-cli/install-copilot-cli"
        case .poeAccount: address = "https://creator.poe.com/docs/external-applications/sign-in-with-poe"
        case .poe: address = "https://poe.com/api/keys"
        case .ollama: address = "https://ollama.com/download/mac"
        case .lmStudio: address = "https://lmstudio.ai/docs/developer/core/server"
        case .doubao: address = "https://docs.volcengine.com/docs/ark/compatible-with-openai-sdk"
        case .qwen: address = "https://www.alibabacloud.com/help/en/model-studio/get-api-key"
        case .kimi: address = "https://platform.moonshot.cn/console/api-keys"
        case .deepseek: address = "https://api-docs.deepseek.com/"
        case .hunyuan: address = "https://cloud.tencent.com/document/product/1823/132252"
        case .claude: address = "https://platform.claude.com/docs/en/get-api-key"
        }
        return URL(string: address)
    }

    public var planCreditsURL: URL? {
        switch self {
        case .claude: return URL(string: "https://platform.claude.com/docs/en/about-claude/api-credits-for-subscribers")
        case .gemini: return URL(string: "https://blog.google/innovation-and-ai/technology/developers-tools/google-cloud-credits-gdp-ai-studio/")
        case .mistral: return URL(string: "https://docs.mistral.ai/admin/billing-usage/subscriptions")
        default: return nil
        }
    }

    public var displayName: String {
        switch self {
        case .chatGPT: return "ChatGPT (via Codex)"
        case .deepseekAccount: return "DeepSeek (app account)"
        case .openAIAPI: return "OpenAI API"
        case .gemini: return "Gemini API"
        case .grok: return "Grok API"
        case .perplexity: return "Perplexity (Orchestrator API)"
        case .mistral: return "Mistral API"
        case .meta: return "Meta Model API"
        case .githubCopilot: return "GitHub Copilot"
        case .poeAccount: return "Poe"
        case .poe: return "Poe API"
        case .doubao: return "Doubao (Volcengine Ark)"
        case .qwen: return "Qwen (Alibaba Cloud)"
        case .kimi: return "Kimi (Moonshot AI)"
        case .hunyuan: return "Tencent Hunyuan (TokenHub)"
        case .deepseek: return "DeepSeek API"
        case .claude: return "Claude (Anthropic API)"
        case .ollama: return "Ollama"
        case .lmStudio: return "LM Studio"
        }
    }

    public var defaultBaseURL: String {
        switch self {
        case .chatGPT, .deepseekAccount, .githubCopilot: return ""
        case .openAIAPI: return "https://api.openai.com/v1"
        case .gemini: return "https://generativelanguage.googleapis.com/v1beta/openai"
        case .grok: return "https://api.x.ai/v1"
        case .perplexity: return "https://api.perplexity.ai/orchestrator/v1"
        case .mistral: return "https://api.mistral.ai/v1"
        case .meta: return "https://api.meta.ai/v1"
        case .poe, .poeAccount: return "https://api.poe.com/v1"
        case .doubao: return "https://ark.cn-beijing.volces.com/api/v3"
        case .qwen: return "https://dashscope.aliyuncs.com/compatible-mode/v1"
        case .kimi: return "https://api.moonshot.cn/v1"
        case .hunyuan: return "https://tokenhub.tencentmaas.com/v1"
        case .deepseek: return "https://api.deepseek.com"
        case .claude: return "https://api.anthropic.com/v1"
        case .ollama: return "http://127.0.0.1:11434"
        case .lmStudio: return "http://127.0.0.1:1234/v1"
        }
    }

    public var explanation: String {
        switch self {
        case .deepseekAccount: return "Uses the signed-in DeepSeek app on this Mac."
        case .claude: return "With Max, Ultra or Team, link a Console organization under API credits in Claude billing. Use a key from that organization."
        case .gemini: return "With Google AI Pro or Ultra, redeem Cloud credits in AI Studio. Use a Gemini key from the linked billing project."
        case .mistral: return "Mistral Pro and Team apply the API allowance automatically. Use a Studio key from your subscribed organization."
        case .poe: return "Create a Poe API key using your Poe account. Requests use your account points. Choose GPT-5.4."
        case .poeAccount: return "Connect your Poe account to use its points with GPT-5.4."
        case .githubCopilot: return "Sign in through GitHub Copilot CLI, then refresh the models available to your account."
        case .chatGPT: return "Uses your ChatGPT sign-in through Codex. If Codex is missing, open the setup guide."
        case .doubao, .qwen, .kimi, .hunyuan, .deepseek,
             .openAIAPI, .grok, .perplexity, .meta:
            return "Uses a developer API key. Your requests go to this provider and may incur charges."
        case .ollama: return "Uses models running on this Mac in Ollama. Start Ollama and download a model first."
        case .lmStudio: return "Uses models running on this Mac in LM Studio. Load a model and start its local server first."
        }
    }
}

public enum HelperSettingsError: LocalizedError, Equatable {
    case invalidModel
    case invalidBaseURL

    public var errorDescription: String? {
        switch self {
        case .invalidModel:
            return "Choose a model with a valid ID of at most 200 bytes."
        case .invalidBaseURL:
            return "Enter an HTTP or HTTPS address on this Mac, such as http://127.0.0.1:11434. Do not include credentials, a query, or a fragment."
        }
    }
}

/// Shared preferences contain backend choices only, never message text or credentials.
public struct HelperSettings: Codable, Equatable, Sendable {
    public var provider: AIProvider
    public var model: String
    public var baseURL: String

    public init(provider: AIProvider = .chatGPT, model: String = "", baseURL: String? = nil) {
        self.provider = provider
        self.model = model
        self.baseURL = baseURL ?? provider.defaultBaseURL
    }

    private enum CodingKeys: String, CodingKey { case provider, model, baseURL }

    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        provider = try values.decodeIfPresent(AIProvider.self, forKey: .provider) ?? .chatGPT
        model = try values.decodeIfPresent(String.self, forKey: .model) ?? ""
        baseURL = try values.decodeIfPresent(String.self, forKey: .baseURL) ?? provider.defaultBaseURL
    }

    /// Return normalized, safe settings before using or persisting user input.
    public func validated() throws -> HelperSettings {
        var result = self
        result.model = model.trimmingCharacters(in: .whitespacesAndNewlines)
        guard result.model.utf8.count <= 200,
              !result.model.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }) else {
            throw HelperSettingsError.invalidModel
        }
        if provider == .deepseekAccount {
            if result.model.isEmpty { result.model = DeepSeekAccountClient.modelID }
            guard result.model == DeepSeekAccountClient.modelID else { throw HelperSettingsError.invalidModel }
        }
        if provider == .poeAccount && result.model.isEmpty { result.model = "GPT-5.4" }
        if provider.usesPoe, !result.model.isEmpty && result.model != "GPT-5.4" {
            throw CloudTextError.poeTextModel
        }
        if provider.isCloud {
            guard baseURL.isEmpty || baseURL == provider.defaultBaseURL else { throw HelperSettingsError.invalidBaseURL }
            result.baseURL = provider.defaultBaseURL
            return result
        }
        guard provider.usesLocalAddress else {
            result.baseURL = ""
            return result
        }

        let address = baseURL.trimmingCharacters(in: .whitespacesAndNewlines)
        result.baseURL = address.isEmpty ? provider.defaultBaseURL : address
        guard let components = URLComponents(string: result.baseURL),
              let scheme = components.scheme?.lowercased(), ["http", "https"].contains(scheme),
              let host = components.host?.lowercased(), ["localhost", "127.0.0.1", "::1", "[::1]"].contains(host),
              components.user == nil, components.password == nil,
              components.query == nil, components.fragment == nil,
              components.port.map({ (1...65535).contains($0) }) ?? true,
              components.url != nil,
              !result.baseURL.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }) else {
            throw HelperSettingsError.invalidBaseURL
        }
        while result.baseURL.hasSuffix("/") { result.baseURL.removeLast() }
        return result
    }
}

public struct HelperSettingsStore: Sendable {
    public static var defaultFileURL: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/LocalAIBaseTools/MacHelper", isDirectory: true)
            .appendingPathComponent("settings.json")
    }

    public let fileURL: URL

    public init(fileURL: URL = Self.defaultFileURL) { self.fileURL = fileURL }

    public func load() throws -> HelperSettings {
        guard FileManager.default.fileExists(atPath: fileURL.path) else { return HelperSettings() }
        return try JSONDecoder().decode(HelperSettings.self, from: Data(contentsOf: fileURL)).validated()
    }

    public func save(_ settings: HelperSettings) throws {
        let settings = try settings.validated()
        let directory = fileURL.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try encoder.encode(settings).write(to: fileURL, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: fileURL.path)
    }
}
