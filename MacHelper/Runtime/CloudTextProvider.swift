import Foundation
import Security

enum CloudTextError: LocalizedError, Equatable {
    case poeSignInRequired, missingKey, invalidKey, keychain, modelRequired, unreachable, timeout, invalidAnswer
    case http(Int), poeTextModel, unexpectedTestAnswer

    var errorDescription: String? {
        switch self {
        case .poeSignInRequired: return L("Sign in with Poe to connect this account.")
        case .poeTextModel: return L("For Poe, choose GPT-5.4. MacHelper supports this text model only.")
        case .unexpectedTestAnswer: return L("The service did not return the expected test answer.")
        case .missingKey: return L("Enter an API key for this provider in AI Connection.")
        case .invalidKey: return L("Enter a valid API key without spaces or line breaks.")
        case .keychain: return L("MacHelper could not access this provider’s key in Keychain.")
        case .modelRequired: return L("Enter the model ID from your provider’s console.")
        case .unreachable: return L("The cloud service could not be reached.")
        case .timeout: return L("The cloud service timed out.")
        case .invalidAnswer: return L("The cloud service did not return a complete text answer.")
        case .http(let status):
            switch status {
            case 401, 403: return L("The provider rejected the API key or denied access (HTTP %d).", Int32(status))
            case 402, 429: return L("The provider limited this request (HTTP %d). Check your balance, quota, and rate limit.", Int32(status))
            case 404: return L("The provider could not find this model or endpoint (HTTP %d).", Int32(status))
            default: return L("The cloud service rejected the request (HTTP %d). Check the key, model access, and quota.", Int32(status))
            }
        }
    }
}

protocol CloudTextCredentials: Sendable {
    func hasKey(for provider: AIProvider) throws -> Bool
    func key(for provider: AIProvider) throws -> String
}

/// Each vendor's API key lives only in this Mac's Keychain. The UI can check,
/// replace or remove a credential; it has no public operation to reveal one.
public struct CloudProviderKeychain: CloudTextCredentials {
    public init() {}

    static func validKey(_ value: String) -> Bool {
        !value.isEmpty && value.utf8.count <= 4096 && value.utf8.allSatisfy { (33...126).contains($0) }
    }

    private func query(for provider: AIProvider) throws -> [String: Any] {
        guard provider.isCloud else { throw CloudTextError.invalidKey }
        return [kSecClass as String: kSecClassGenericPassword,
                kSecAttrService as String: "com.localaibasetools.mac-helper.ai-connection",
                kSecAttrAccount as String: provider.rawValue,
                kSecAttrSynchronizable as String: false]
    }

    public func hasKey(for provider: AIProvider) throws -> Bool {
        var query = try query(for: provider)
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        // Request neither the password nor a reference to it.
        switch SecItemCopyMatching(query as CFDictionary, nil) {
        case errSecSuccess: return true
        case errSecItemNotFound: return false
        default: throw CloudTextError.keychain
        }
    }

    /// The app and its native host are separately signed executables. The classic
    /// macOS Keychain otherwise prompts for every host invocation unless the user
    /// explicitly trusts it. Authorize only the creator and this app's validated
    /// same-team helper. A relocated copy with the same signature still matches.
    private func bundledHostAccess() -> SecAccess? {
        guard Bundle.main.bundleIdentifier == "com.localaibasetools.mac-helper",
              Bundle.main.bundleURL.pathExtension == "app", let mainExecutable = Bundle.main.executableURL else { return nil }
        let host = mainExecutable.deletingLastPathComponent().appendingPathComponent("mac-helper-host")
        let flags = SecCSFlags(rawValue: 0)
        var thisApp: SecCode?
        var selfCode: SecStaticCode?
        var info: CFDictionary?
        guard SecCodeCopySelf(flags, &thisApp) == errSecSuccess, let thisApp,
              SecCodeCopyStaticCode(thisApp, flags, &selfCode) == errSecSuccess, let selfCode,
              SecCodeCopySigningInformation(selfCode, SecCSFlags(rawValue: kSecCSSigningInformation), &info) == errSecSuccess,
              let team = (info as? [String: Any])?[kSecCodeInfoTeamIdentifier as String] as? String,
              team.utf8.count == 10, team.utf8.allSatisfy({ (48...57).contains($0) || (65...90).contains($0) }) else { return nil }
        var code: SecStaticCode?
        var rule: SecRequirement?
        let requirement = "anchor apple generic and identifier \"mac-helper-host\" and certificate leaf[subject.OU] = \"" + team + "\""
        guard SecStaticCodeCreateWithPath(host as CFURL, flags, &code) == errSecSuccess, let code,
              SecRequirementCreateWithString(requirement as CFString, flags, &rule) == errSecSuccess, let rule,
              SecStaticCodeCheckValidity(code, flags, rule) == errSecSuccess else { return nil }
        var appTrust: SecTrustedApplication?
        var hostTrust: SecTrustedApplication?
        var access: SecAccess?
        guard SecTrustedApplicationCreateFromPath(nil, &appTrust) == errSecSuccess, let appTrust,
              SecTrustedApplicationCreateFromPath(host.path, &hostTrust) == errSecSuccess, let hostTrust,
              SecAccessCreate("MacHelper AI Connection" as CFString, [appTrust, hostTrust] as CFArray, &access) == errSecSuccess
        else { return nil }
        return access
    }

    public func setKey(_ key: String, for provider: AIProvider) throws {
        guard Self.validKey(key) else { throw CloudTextError.invalidKey }
        let query = try query(for: provider)
        let fields = [kSecValueData as String: Data(key.utf8)]
        var item = query
        item[kSecValueData as String] = fields[kSecValueData as String]
        item[kSecAttrLabel as String] = "MacHelper — " + provider.displayName
        // No trust-all ACL. Development builds without a verifiable team retain
        // Keychain’s default access controls and can require macOS authorization.
        if let access = bundledHostAccess() { item[kSecAttrAccess as String] = access }
        switch SecItemAdd(item as CFDictionary, nil) {
        case errSecSuccess: return
        case errSecDuplicateItem:
            guard SecItemUpdate(query as CFDictionary, fields as CFDictionary) == errSecSuccess else {
                throw CloudTextError.keychain
            }
        default: throw CloudTextError.keychain
        }
    }

    public func removeKey(for provider: AIProvider) throws {
        let status = SecItemDelete(try query(for: provider) as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else { throw CloudTextError.keychain }
    }

    func key(for provider: AIProvider) throws -> String {
        var query = try query(for: provider)
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        query[kSecReturnData as String] = true
        var result: CFTypeRef?
        switch SecItemCopyMatching(query as CFDictionary, &result) {
        case errSecItemNotFound: throw CloudTextError.missingKey
        case errSecSuccess:
            guard let data = result as? Data, let key = String(data: data, encoding: .utf8),
                  Self.validKey(key) else { throw CloudTextError.invalidKey }
            return key
        default: throw CloudTextError.keychain
        }
    }
}

/// Cloud requests go exclusively to the vendor endpoint compiled into MacHelper.
/// No agent sessions, shell tools, third-party proxy configuration or automatic
/// vendor fallback. Error bodies, HTTP authentication challenges and redirects
/// never supply new request targets or user-visible error messages.
final class CloudTextProvider: Sendable {
    private let session: URLSession
    private let credentials: any CloudTextCredentials
    private static let maximumResponseBytes = HostLimits.providerResponseBytes
    private static let maximumAnswerBytes = 96 * 1024

    init(credentials: any CloudTextCredentials, protocolClasses: [AnyClass]? = nil) {
        self.credentials = credentials
        let config = URLSessionConfiguration.ephemeral
        if let protocolClasses { config.protocolClasses = protocolClasses }
        config.httpCookieStorage = nil
        config.httpShouldSetCookies = false
        config.urlCredentialStorage = nil
        config.urlCache = nil
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        config.timeoutIntervalForRequest = 90
        config.timeoutIntervalForResource = 120
        session = URLSession(configuration: config, delegate: CloudSessionDelegate(), delegateQueue: nil)
    }

    deinit { session.invalidateAndCancel() }

    /// Manual model IDs support provider aliases and private endpoint IDs.
    /// Verifies local configuration only; never sends credentials or runs inference.
    func configuredModel(_ settings: HelperSettings) throws -> LocalGPTModelCatalog {
        guard settings.provider.isCloud, LocalGPTModel.validIdentifier(settings.model) else { throw CloudTextError.modelRequired }
        guard try credentials.hasKey(for: settings.provider) else {
            throw settings.provider == .poeAccount ? CloudTextError.poeSignInRequired : CloudTextError.missingKey
        }
        let model = LocalGPTModel(model: settings.model, displayName: settings.model, isDefault: true,
                                  defaultReasoningEffort: nil, supportedReasoningEfforts: [])
        return LocalGPTModelCatalog(models: [model], defaultModel: model.model)
    }

    func testConnection(_ settings: HelperSettings, unsavedKey: String?) async throws {
        let checked = try settings.validated()
        let result = try await answer(provider: checked.provider, model: checked.model, prompt: ConnectionProbe.prompt,
                                      system: ConnectionProbe.system, testKey: unsavedKey, isTest: true)
        try ConnectionProbe.verify(result)
    }

    func answer(provider: AIProvider, model: String, prompt: String, system: String,
                testKey: String? = nil, isTest: Bool = false) async throws -> AIProviderAnswer {
        guard provider.isCloud, LocalGPTModel.validIdentifier(model) else { throw CloudTextError.modelRequired }
        // Poe also hosts arbitrary third-party bots. Only the reviewed direct model
        // on its OpenAI-only Responses endpoint can receive MacHelper requests.
        guard !provider.usesPoe || model == provider.route.onlyModel else { throw CloudTextError.poeTextModel }
        // Never construct a credential-bearing URL from the request or saved custom addresses.
        guard let base = URL(string: provider.defaultBaseURL), base.scheme == "https", base.host != nil,
              base.user == nil, base.password == nil, base.port == nil, base.query == nil,
              base.fragment == nil else { throw CloudTextError.unreachable }

        let isClaude = provider.route.format == .messages
        let responses = provider.route.format == .responses
        let url = base.appendingPathComponent(responses ? "responses" : isClaude ? "messages" : "chat/completions")
        let userMessage = ["role": "user", "content": prompt]
        var body: [String: Any] = ["model": model, "stream": false]
        if responses {
            body["input"] = [["role": "system", "content": system], userMessage]
            body["tools"] = [Any]()
            body["tool_choice"] = "none"
            body["store"] = false
            body["max_output_tokens"] = isTest ? 256 : 8192
        } else if isClaude {
            body["max_tokens"] = 8192
            body["system"] = system
            body["messages"] = [userMessage]
        } else {
            body["messages"] = [["role": "system", "content": system], userMessage]
        }
        // Only the explicit settings test submits this fixed, low-token request.
        if provider == .meta {
            // Meta deprecates max_tokens. Explicitly opt out of stored completions.
            body["store"] = false
            if isTest { body["max_completion_tokens"] = 256 }
        } else if isTest && !responses { body["max_tokens"] = 256 }
        try Task.checkCancellation()
        let key: String
        do { key = try (provider.usesManualKey ? testKey : nil) ?? credentials.key(for: provider) }
        catch CloudTextError.missingKey where provider == .poeAccount { throw CloudTextError.poeSignInRequired }
        guard CloudProviderKeychain.validKey(key) else { throw CloudTextError.invalidKey }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.httpShouldHandleCookies = false
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        if isClaude {
            request.setValue(key, forHTTPHeaderField: "x-api-key")
            request.setValue("2023-06-01", forHTTPHeaderField: "anthropic-version")
        } else {
            request.setValue("Bearer " + key, forHTTPHeaderField: "Authorization")
        }
        request.httpBody = try JSONSerialization.data(withJSONObject: body)
        do {
            let (bytes, response) = try await session.bytes(for: request)
            defer { bytes.task.cancel() }
            guard let http = response as? HTTPURLResponse, http.url == url else { throw CloudTextError.invalidAnswer }
            if provider == .poeAccount, [401, 403].contains(http.statusCode) { throw CloudTextError.poeSignInRequired }
            guard (200..<300).contains(http.statusCode) else { throw CloudTextError.http(http.statusCode) }
            guard http.expectedContentLength <= Self.maximumResponseBytes else { throw CloudTextError.invalidAnswer }
            let data = try await withTaskCancellationHandler {
                var data = Data()
                for try await byte in bytes {
                    try Task.checkCancellation()
                    guard data.count < Self.maximumResponseBytes else { throw CloudTextError.invalidAnswer }
                    data.append(byte)
                }
                return data
            } onCancel: { bytes.task.cancel() }
            try Task.checkCancellation()
            return try Self.parse(data, provider: provider)
        } catch let error as CloudTextError { throw error }
        catch is CancellationError { throw LocalGPTError.cancelled }
        catch let error as URLError where error.code == .cancelled { throw LocalGPTError.cancelled }
        catch let error as URLError where error.code == .timedOut { throw CloudTextError.timeout }
        catch { throw CloudTextError.unreachable }
    }

    static func parse(_ data: Data, provider: AIProvider) throws -> AIProviderAnswer {
        guard let result = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              result["error"] == nil || result["error"] is NSNull,
              let model = result["model"] as? String, LocalGPTModel.validIdentifier(model) else {
            throw CloudTextError.invalidAnswer
        }
        // Some vendors resolve an alias or user-owned endpoint ID to a versioned model ID.
        let text: String
        if provider.route.format == .responses {
            guard result["object"] as? String == "response", result["status"] as? String == "completed",
                  result["incomplete_details"] == nil || result["incomplete_details"] is NSNull,
                  let items = result["output"] as? [[String: Any]], (1...256).contains(items.count) else {
                throw CloudTextError.invalidAnswer
            }
            var answer: String?
            for item in items {
                switch item["type"] as? String {
                case "reasoning": continue // Private reasoning or summaries are never returned.
                case "message":
                    guard answer == nil, item["role"] as? String == "assistant",
                          item["status"] as? String == "completed",
                          let parts = item["content"] as? [[String: Any]], (1...256).contains(parts.count) else {
                        throw CloudTextError.invalidAnswer
                    }
                    answer = try parts.map { part in
                        guard part["type"] as? String == "output_text", let value = part["text"] as? String else {
                            throw CloudTextError.invalidAnswer
                        }
                        return value
                    }.joined()
                default: throw CloudTextError.invalidAnswer // Includes hosted tools, functions, or agent actions.
                }
            }
            guard let answer else { throw CloudTextError.invalidAnswer }
            text = answer
        } else if provider.route.format == .messages {
            guard result["type"] as? String == "message", result["role"] as? String == "assistant",
                  result["stop_reason"] as? String == "end_turn",
                  let parts = result["content"] as? [[String: Any]], !parts.isEmpty, parts.count <= 256 else {
                throw CloudTextError.invalidAnswer
            }
            var strings: [String] = []
            for part in parts {
                switch part["type"] as? String {
                case "text":
                    guard let value = part["text"] as? String else { throw CloudTextError.invalidAnswer }
                    strings.append(value)
                case "thinking", "redacted_thinking": continue  // Never expose internal reasoning.
                default: throw CloudTextError.invalidAnswer
                }
            }
            text = strings.joined()
        } else {
            guard let choices = result["choices"] as? [[String: Any]], choices.count == 1,
                  choices[0]["finish_reason"] as? String == "stop",
                  let msg = choices[0]["message"] as? [String: Any], msg["role"] as? String == "assistant",
                  msg["function_call"] == nil || msg["function_call"] is NSNull,
                  msg["tool_calls"] == nil || msg["tool_calls"] is NSNull || (msg["tool_calls"] as? [Any])?.isEmpty == true,
                  msg["refusal"] == nil || msg["refusal"] is NSNull else {
                throw CloudTextError.invalidAnswer
            }
            if let content = msg["content"] as? String { text = content }
            else if provider == .mistral, let parts = msg["content"] as? [[String: Any]], (1...256).contains(parts.count) {
                text = try parts.compactMap { part -> String? in
                    if part["type"] as? String == "thinking" { return nil }
                    guard part["type"] as? String == "text", let content = part["text"] as? String else {
                        throw CloudTextError.invalidAnswer
                    }
                    return content
                }.joined()
            } else { throw CloudTextError.invalidAnswer }
        }
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              text.utf8.count <= maximumAnswerBytes, !text.contains("\0") else { throw CloudTextError.invalidAnswer }
        return AIProviderAnswer(text: text, model: model)
    }
}

final class CloudSessionDelegate: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
                    completionHandler: @escaping (URLRequest?) -> Void) { completionHandler(nil) }

    func urlSession(_ session: URLSession, task: URLSessionTask, didReceive challenge: URLAuthenticationChallenge,
                    completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        // Permit normal TLS certificate verification; use no alternate credentials.
        completionHandler(challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust
                          ? .performDefaultHandling : .rejectProtectionSpace, nil)
    }
}
