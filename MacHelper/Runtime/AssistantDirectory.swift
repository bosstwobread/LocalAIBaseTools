import Foundation

/// One row per assistant. Authentication methods and local engines do not increase
/// the assistant count. A listed assistant may have no supported MacHelper route.
public struct AssistantEntry: Equatable, Sendable {
    public enum Section: String, CaseIterable, Sendable {
        case international = "International"
        case china = "China"
        case local = "Local models"
    }
    public let name: String
    public let section: Section
    public let methods: [AIProvider]
    public let aliases: [String]
    public let informationURL: URL
    public let note: String?

    fileprivate init(_ name: String, _ section: Section, _ methods: [AIProvider],
                     _ aliases: [String], _ url: String, _ note: String? = nil) {
        self.name = name; self.section = section; self.methods = methods
        self.aliases = aliases; self.informationURL = URL(string: url)!; self.note = note
    }
    public func matches(_ query: String) -> Bool {
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines)
        return q.isEmpty || ([name] + aliases + methods.map(\.displayName)).contains {
            $0.range(of: q, options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive]) != nil
        }
    }
}

public enum AssistantDirectory {
    public static let entries: [AssistantEntry] = [
        .init("ChatGPT", .international, [.chatGPT, .openAIAPI], ["OpenAI", "Codex"], "https://developers.openai.com/codex/cli/"),
        .init("Gemini", .international, [.gemini], ["Google"], "https://ai.google.dev/gemini-api/docs/api-key"),
        .init("Claude", .international, [.claude], ["Anthropic", "Claude Code"], "https://platform.claude.com/docs/en/get-api-key"),
        .init("Grok", .international, [.grok], ["xAI"], "https://docs.x.ai/"),
        .init("Microsoft Copilot", .international, [], ["Microsoft 365", "Bing"], "https://learn.microsoft.com/microsoft-365/copilot/extensibility/api/ai-services/chat/copilotconversation-chat", "The Microsoft 365 API requires a work or school account and access to organizational data. MacHelper has no personal Copilot connection."),
        .init("Perplexity", .international, [.perplexity], [], "https://docs.perplexity.ai/"),
        .init("Meta AI (Muse)", .international, [.meta], ["Muse"], "https://dev.meta.ai/docs/quickstart"),
        .init("GitHub Copilot", .international, [], ["GitHub"], "https://docs.github.com/en/copilot/how-tos/copilot-sdk/setup/multi-tenancy", "The Copilot CLI has its own sign-in. MacHelper has no verified Copilot account connection."),
        .init("Poe", .international, [.poe], ["Quora"], "https://poe.com/api/keys", "Create a Poe API key using your Poe account. Requests use your account points. Choose GPT-5.4."),
        .init("Mistral Vibe", .international, [.mistral], ["Mistral", "Vibe", "Le Chat"], "https://docs.mistral.ai/"),
        .init("Doubao", .china, [.doubao], ["豆包", "火山方舟", "ByteDance", "Ark"], "https://www.doubao.com/"),
        .init("Qwen", .china, [.qwen], ["千问", "通义", "Alibaba", "DashScope"], "https://www.qianwen.com/"),
        .init("DeepSeek", .china, [.deepseekAccount, .deepseek], ["深度求索", "Harness", "dsh"], "https://api-docs.deepseek.com/"),
        .init("Yuanbao", .china, [.hunyuan], ["元宝", "腾讯", "混元", "Tencent", "Hunyuan", "TokenHub"], "https://cloud.tencent.com/document/product/1823/132252", "This connects to Tencent Hunyuan with a TokenHub key. Your Yuanbao chat account and history stay separate."),
        .init("Kimi", .china, [.kimi], ["月之暗面", "Moonshot"], "https://platform.moonshot.cn/console/api-keys"),
        .init("Ollama", .local, [.ollama], [], "https://ollama.com/download/mac"),
        .init("LM Studio", .local, [.lmStudio], [], "https://lmstudio.ai/docs/developer/core/server")
    ]

    public static func entry(for method: AIProvider) -> AssistantEntry? {
        entries.first { $0.methods.contains(method) }
    }
}
