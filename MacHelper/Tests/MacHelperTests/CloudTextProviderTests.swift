import Foundation
import XCTest
@testable import MacHelper

@MainActor
final class CloudTextProviderTests: XCTestCase {
    private struct Keys: CloudTextCredentials {
        var missing = false
        func hasKey(for provider: AIProvider) throws -> Bool { !missing }
        func key(for provider: AIProvider) throws -> String {
            guard !missing else { throw CloudTextError.missingKey }
            return "fixture-" + provider.rawValue
        }
    }

    private let destinations: [AIProvider: String] = [
        .doubao: "https://ark.cn-beijing.volces.com/api/v3/chat/completions",
        .qwen: "https://dashscope.aliyuncs.com/compatible-mode/v1/chat/completions",
        .kimi: "https://api.moonshot.cn/v1/chat/completions",
        .deepseek: "https://api.deepseek.com/chat/completions",
        .hunyuan: "https://tokenhub.tencentmaas.com/v1/chat/completions",
        .openAIAPI: "https://api.openai.com/v1/responses",
        .gemini: "https://generativelanguage.googleapis.com/v1beta/openai/chat/completions",
        .grok: "https://api.x.ai/v1/responses",
        .perplexity: "https://api.perplexity.ai/orchestrator/v1/chat/completions",
        .mistral: "https://api.mistral.ai/v1/chat/completions",
        .meta: "https://api.meta.ai/v1/chat/completions",
        .poe: "https://api.poe.com/v1/responses",
        .poeAccount: "https://api.poe.com/v1/responses",
        .claude: "https://api.anthropic.com/v1/messages"
    ]
    private let directory = URL(fileURLWithPath: "/tmp")
    private let system = " Answer the question. 中文 "
    private let text = " Sample words.\n "
    private var request: HelperRequest { HelperRequest(id: "test", action: .polish, text: text, systemPrompt: system) }

    private func client(missing: Bool = false) -> AIProviderClient {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [ProviderURLProtocol.self]
        return AIProviderClient(session: URLSession(configuration: configuration), credentials: Keys(missing: missing))
    }

    private func reply(_ provider: AIProvider, answer: String = "Answer.") -> [String: Any] {
        if [.openAIAPI, .grok, .poe, .poeAccount].contains(provider) {
            return ["model": "canonical-model", "object": "response", "status": "completed", "error": NSNull(),
                    "output": [["type": "reasoning", "summary": [["text": "hidden"]]],
                               ["type": "message", "role": "assistant", "status": "completed",
                                "content": [["type": "output_text", "text": answer]]]]]
        }
        if provider == .claude {
            return ["model": "canonical-model", "type": "message", "role": "assistant", "stop_reason": "end_turn",
                    "content": [["type": "thinking", "thinking": "hidden"], ["type": "text", "text": answer]]]
        }
        return ["model": "canonical-model", "choices": [["finish_reason": "stop", "message": [
            "role": "assistant", "content": answer, "reasoning_content": "hidden"
        ]]]]
    }

    func testEachVendorUsesItsOwnKeyFixedHTTPSAndTextOnlyContract() async throws {
        XCTAssertEqual(Set(destinations.keys), Set(AIProvider.allCases.filter(\.isCloud)))
        for (provider, destination) in destinations {
            let object = reply(provider)
            ProviderURLProtocol.configure { _ in .init(json: object) }
            let settings = HelperSettings(provider: provider, model: provider.usesPoe ? "GPT-5.4" : "model-alias")
            let service: any AnswerService = MacAnswerService(client: client(), workingDirectory: directory, settings: settings)
            let result = try await service.transform(request)
            XCTAssertEqual(result, AIProviderAnswer(text: "Answer.", model: "canonical-model"))
            XCTAssertEqual(ProviderURLProtocol.requests.count, 1)
            let sent = try XCTUnwrap(ProviderURLProtocol.requests.first)
            XCTAssertEqual(sent.httpMethod, "POST")
            XCTAssertEqual(sent.url?.absoluteString, destination)
            XCTAssertNil(sent.value(forHTTPHeaderField: "Cookie"))
            XCTAssertNil(sent.value(forHTTPHeaderField: "Proxy-Authorization"))
            XCTAssertEqual(sent.value(forHTTPHeaderField: "Authorization"), provider == .claude ? nil : "Bearer fixture-" + provider.rawValue)
            XCTAssertEqual(sent.value(forHTTPHeaderField: "x-api-key"), provider == .claude ? "fixture-claude" : nil)
            XCTAssertEqual(sent.value(forHTTPHeaderField: "anthropic-version"), provider == .claude ? "2023-06-01" : nil)
            let body = try XCTUnwrap(JSONSerialization.jsonObject(with: try XCTUnwrap(sent.httpBody)) as? [String: Any])
            XCTAssertEqual(body["model"] as? String, settings.model)
            XCTAssertEqual(body["stream"] as? Bool, false)
            let responses = [.openAIAPI, .grok, .poe, .poeAccount].contains(provider)
            if responses {
                XCTAssertEqual((body["tools"] as? [Any])?.count, 0)
                XCTAssertEqual(body["tool_choice"] as? String, "none")
                XCTAssertEqual(body["store"] as? Bool, false)
                XCTAssertNil(body["previous_response_id"])
            } else { XCTAssertNil(body["tools"]) }
            XCTAssertNil(body["functions"])
            XCTAssertNil(body["mcp_servers"])
            let messages = try XCTUnwrap(body[responses ? "input" : "messages"] as? [[String: String]])
            XCTAssertEqual(messages.last, ["role": "user", "content": text])
            if provider == .claude {
                XCTAssertEqual(messages.count, 1)
                XCTAssertEqual(body["system"] as? String, system)
                XCTAssertEqual(body["max_tokens"] as? Int, 8192)
            } else {
                XCTAssertEqual(messages, [["role": "system", "content": system], ["role": "user", "content": text]])
            }
        }
    }

    func testConfigurationCheckUsesNoNetworkAndOnlyConfiguredModel() async throws {
        ProviderURLProtocol.configure { _ in XCTFail("Configuration must not send a prompt or a key"); return .init() }
        let settings = HelperSettings(provider: .kimi, model: "private-endpoint")
        let catalog = try await client().listModels(workingDirectory: directory, settings: settings)
        XCTAssertEqual(catalog.models.map(\.model), ["private-endpoint"])
        XCTAssertEqual(catalog.defaultModel, "private-endpoint")
        for provider in destinations.keys {
            do { _ = try await client(missing: true).answer(request: request, workingDirectory: directory, settings: .init(provider: provider, model: provider.usesPoe ? "GPT-5.4" : "m")); XCTFail() }
            catch { XCTAssertEqual(error as? CloudTextError, provider == .poeAccount ? .poeSignInRequired : .missingKey) }
        }
        XCTAssertEqual(ProviderURLProtocol.requests.count, 0)
    }

    func testExplicitProbeUsesUnsavedKeyAndFixedSyntheticPromptOnly() async throws {
        let object = reply(.claude, answer: "OK")
        ProviderURLProtocol.configure { _ in .init(json: object) }
        let subject = client(missing: true)
        let settings = HelperSettings(provider: .claude, model: "m")
        let service: any AnswerService = MacAnswerService(client: subject, workingDirectory: directory,
                                                         settings: settings, probeKey: "new-fixture")
        try await service.testConnection()
        let sent = try XCTUnwrap(ProviderURLProtocol.requests.first)
        XCTAssertEqual(ProviderURLProtocol.requests.count, 1)
        XCTAssertEqual(sent.value(forHTTPHeaderField: "x-api-key"), "new-fixture")
        let body = try XCTUnwrap(JSONSerialization.jsonObject(with: try XCTUnwrap(sent.httpBody)) as? [String: Any])
        XCTAssertEqual(body["messages"] as? [[String: String]], [["role": "user", "content": "Reply with OK."]])
        XCTAssertEqual(body["max_tokens"] as? Int, 256)
        // A draft key may only be used for this explicit fixed probe.
        do { _ = try await service.transform(request); XCTFail() }
        catch { XCTAssertEqual(error as? CloudTextError, .missingKey) }
        let saved: any AnswerService = MacAnswerService(client: subject, workingDirectory: directory, settings: settings)
        do { try await saved.testConnection(); XCTFail() }
        catch { XCTAssertEqual(error as? CloudTextError, .missingKey) }
        XCTAssertEqual(ProviderURLProtocol.requests.count, 1)
    }

    func testPoeAccountProbeUsesOnlyItsOwnCredentialAndReportsExpiredSignIn() async throws {
        ProviderURLProtocol.configure { _ in .init(status: 401) }
        let backend = CloudTextProvider(credentials: Keys(), protocolClasses: [ProviderURLProtocol.self])
        do {
            try await backend.testConnection(.init(provider: .poeAccount), unsavedKey: "fixture-manual-key")
            XCTFail("Expired account must require Poe sign-in")
        } catch { XCTAssertEqual(error as? CloudTextError, .poeSignInRequired) }
        XCTAssertEqual(ProviderURLProtocol.requests.count, 1)
        XCTAssertEqual(ProviderURLProtocol.requests.first?.value(forHTTPHeaderField: "Authorization"), "Bearer fixture-poe-account")
        XCTAssertThrowsError(try HelperSettings(provider: .poeAccount, model: "community-agent").validated())
    }

    func testUserControlledAddressesCannotReceiveCloudKeysOrPrompts() async throws {
        ProviderURLProtocol.configure { _ in XCTFail("Unexpected request"); return .init() }
        for badAddress in ["https://example.com", "https://api.deepseek.com@example.com", "http://127.0.0.1"] {
            do { _ = try await client().answer(request: request, workingDirectory: directory, settings: .init(provider: .deepseek, model: "m", baseURL: badAddress)); XCTFail() }
            catch { XCTAssertTrue(error is HelperSettingsError) }
        }
        XCTAssertTrue(ProviderURLProtocol.requests.isEmpty)
    }

    func testResponsesRequireOneCompletedTextAnswerWithoutToolOutput() async throws {
        for provider in [AIProvider.openAIAPI, .grok, .poe, .poeAccount] {
            let good = reply(provider)
            let message = try XCTUnwrap((good["output"] as? [[String: Any]])?.last)
            for modified in [
                ["status": "incomplete"], ["incomplete_details": ["reason": "max_output_tokens"]],
                ["output": [message, ["type": "web_search_call"]]], ["output": [message, ["type": "function_call"]]],
                ["output": [message, message]],
                ["output": [message.merging(["content": [["type": "refusal", "refusal": "no"]]]) { _, new in new }]],
                ["output": [message.merging(["status": "in_progress"]) { _, new in new }]]
            ] as [[String: Any]] {
                let data = try JSONSerialization.data(withJSONObject: good.merging(modified) { _, new in new })
                XCTAssertThrowsError(try CloudTextProvider.parse(data, provider: provider)) {
                    XCTAssertEqual($0 as? CloudTextError, .invalidAnswer)
                }
            }
        }
    }

    func testMetaProbeUsesCurrentTokenLimitAndOptsOutOfStoredCompletions() async throws {
        let object = reply(.meta, answer: "OK")
        ProviderURLProtocol.configure { _ in .init(json: object) }
        let backend = CloudTextProvider(credentials: Keys(), protocolClasses: [ProviderURLProtocol.self])
        try await backend.testConnection(.init(provider: .meta, model: "muse-spark-1.3"), unsavedKey: nil)
        let body = try XCTUnwrap(JSONSerialization.jsonObject(with: try XCTUnwrap(ProviderURLProtocol.requests.first?.httpBody)) as? [String: Any])
        XCTAssertEqual(body["max_completion_tokens"] as? Int, 256)
        XCTAssertEqual(body["store"] as? Bool, false)
        XCTAssertNil(body["max_tokens"])
        XCTAssertNil(body["tools"])
    }

    func testPoeBlocksArbitraryHostedBotsBeforeKeyOrNetworkAccess() async throws {
        ProviderURLProtocol.configure { _ in XCTFail("Blocked bot must never receive data"); return .init() }
        let backend = CloudTextProvider(credentials: Keys(missing: true), protocolClasses: [ProviderURLProtocol.self])
        for model in ["custom-agent", "GPT-5.4-helper", "gpt-5.4", "GPT-5.4/../../bot"] {
            XCTAssertThrowsError(try HelperSettings(provider: .poe, model: model).validated())
            do { _ = try await backend.answer(provider: .poe, model: model, prompt: "sample", system: "sample"); XCTFail() }
            catch { XCTAssertEqual(error as? CloudTextError, .poeTextModel) }
        }
        XCTAssertTrue(ProviderURLProtocol.requests.isEmpty)
    }

    func testProbeValidatesActualAnswerAndNeverRelaysDiagnosticText() async throws {
        let object = reply(.grok, answer: "synthetic private error")
        ProviderURLProtocol.configure { _ in .init(json: object) }
        let backend = CloudTextProvider(credentials: Keys(), protocolClasses: [ProviderURLProtocol.self])
        do { try await backend.testConnection(.init(provider: .grok, model: "grok-4.7"), unsavedKey: "synthetic"); XCTFail() }
        catch { XCTAssertEqual(error as? CloudTextError, .unexpectedTestAnswer) }
        XCTAssertEqual(ProviderURLProtocol.requests.count, 1)
    }

    func testMistralTextPartsExcludeThinkingAndRefuseTools() throws {
        func result(_ parts: [[String: Any]]) throws -> AIProviderAnswer {
            let object: [String: Any] = ["model": "m", "choices": [["finish_reason": "stop", "message": [
                "role": "assistant", "content": parts
            ]]]]
            return try CloudTextProvider.parse(JSONSerialization.data(withJSONObject: object), provider: .mistral)
        }
        XCTAssertEqual(try result([["type": "thinking", "thinking": "hidden"], ["type": "text", "text": "OK"]]).text, "OK")
        XCTAssertThrowsError(try result([["type": "text", "text": "partial"], ["type": "tool_call"]]))
    }

    func testRedirectRefusedAndErrorsNeverEchoBodies() async {
        ProviderURLProtocol.configure { _ in .init(status: 307, redirect: URL(string: "https://example.com/other")) }
        do { _ = try await client().answer(request: request, workingDirectory: directory, settings: .init(provider: .deepseek, model: "m")); XCTFail() }
        catch { XCTAssertTrue(error is CloudTextError) }
        XCTAssertEqual(ProviderURLProtocol.requests.map { $0.url?.host }, ["api.deepseek.com"])
        ProviderURLProtocol.configure { _ in .init(status: 401, json: ["error": "synthetic-private-error"]) }
        do { _ = try await client().answer(request: request, workingDirectory: directory, settings: .init(provider: .claude, model: "m")); XCTFail() }
        catch {
            XCTAssertEqual(error as? CloudTextError, .http(401))
            XCTAssertFalse(error.localizedDescription.contains("synthetic-private-error"))
        }
    }

    func testRefusesPartialToolOrOversizedAnswersWithNoEarlyDeltas() async {
        let malformed: [(AIProvider, [String: Any])] = [
            (.claude, ["type": "message", "role": "assistant", "model": "m", "stop_reason": "end_turn",
                       "content": [["type": "text", "text": "partial"], ["type": "tool_use", "name": "unexpected"]]]),
            (.claude, ["type": "message", "role": "assistant", "model": "m", "stop_reason": "max_tokens",
                       "content": [["type": "text", "text": "partial"]]]),
            (.qwen, ["model": "m", "choices": [["finish_reason": "stop", "message": ["role": "assistant", "content": "partial",
                        "tool_calls": [["name": "unexpected"]]]]]]),
            (.kimi, ["model": "m", "choices": [["finish_reason": "stop", "message": ["role": "assistant",
                     "content": String(repeating: "a", count: 96 * 1024 + 1)]]]])
        ]
        for (provider, object) in malformed {
            ProviderURLProtocol.configure { _ in .init(json: object) }
            do {
                _ = try await client().answer(request: request, workingDirectory: directory, settings: .init(provider: provider, model: "m")) {
                    _, _ in XCTFail("Do not expose partial responses before the complete reply is verified.")
                }
                XCTFail()
            } catch { XCTAssertEqual(error as? CloudTextError, .invalidAnswer) }
        }
    }

    func testLimitsWholeResponseIncludingUnknownFields() async throws {
        ProviderURLProtocol.configure { _ in .init(data: Data(repeating: 32, count: 2 * 1024 * 1024 + 1)) }
        do {
            _ = try await client().answer(request: request, workingDirectory: directory, settings: .init(provider: .doubao, model: "m"))
            XCTFail()
        } catch { XCTAssertEqual(error as? CloudTextError, .invalidAnswer) }
    }

    func testDisconnectCancelsOutstandingCloudRequest() async throws {
        ProviderURLProtocol.configure { _ in .init(hold: true) }
        let subject = client()
        let op = Task { try await subject.answer(request: request, workingDirectory: directory, settings: .init(provider: .claude, model: "m")) }
        for _ in 0..<200 where ProviderURLProtocol.requests.isEmpty { try await Task.sleep(nanoseconds: 1_000_000) }
        XCTAssertEqual(ProviderURLProtocol.requests.count, 1)
        await subject.disconnect()
        do { _ = try await op.value; XCTFail() } catch { XCTAssertEqual(error as? LocalGPTError, .cancelled) }
    }

    func testCredentialInputValidationRejectsHeaderInjectionAndEmptySecrets() {
        XCTAssertTrue(CloudProviderKeychain.validKey("sk-synthetic.v2:ABC123=="))
        for invalid in ["", "key\r\nHeader: value", "two keys", "a\0b", "密钥", String(repeating: "x", count: 4097)] {
            XCTAssertFalse(CloudProviderKeychain.validKey(invalid))
        }
        XCTAssertThrowsError(try CloudProviderKeychain().hasKey(for: .chatGPT))
        XCTAssertThrowsError(try CloudProviderKeychain().setKey("", for: .claude))
    }
}
