import Foundation
import XCTest
@testable import MacHelper

final class AIServiceSetupTests: XCTestCase {
    func testPlanCreditsOpenTheProvidersPublishedGuides() {
        let expected: [AIProvider: String] = [
            .claude: "https://platform.claude.com/docs/en/about-claude/api-credits-for-subscribers",
            .gemini: "https://blog.google/innovation-and-ai/technology/developers-tools/google-cloud-credits-gdp-ai-studio/",
            .mistral: "https://docs.mistral.ai/admin/billing-usage/subscriptions"
        ]
        for provider in AIProvider.allCases {
            XCTAssertEqual(provider.planCreditsURL?.absoluteString, expected[provider], provider.rawValue)
        }
    }

    func testCloudAddressesCannotBeChangedByPreferencesOrBrowserMessages() throws {
        let clouds = AIProvider.allCases.filter(\.isCloud)
        XCTAssertEqual(Set(clouds), [.doubao, .qwen, .kimi, .hunyuan, .deepseek, .claude, .openAIAPI, .gemini, .grok, .perplexity, .meta, .mistral, .poe, .poeAccount])
        for target in clouds {
            let saved = HelperSettings(provider: target, model: target.usesPoe ? "GPT-5.4" : "approved-model")
            XCTAssertEqual(try saved.validated().baseURL, target.defaultBaseURL)
            XCTAssertThrowsError(try HelperSettings(provider: target, baseURL: "https://example.com/v1").validated())
            XCTAssertThrowsError(try HelperRequest(id: "address", action: .translate, text: "Sample",
                provider: target.rawValue, baseURL: "https://example.com").resolvedSettings(saved))
            XCTAssertThrowsError(try HelperRequest(id: "switch", action: .translate, text: "Sample",
                provider: target.rawValue).resolvedSettings(HelperSettings()))
            XCTAssertThrowsError(try HelperRequest(id: "away", action: .translate, text: "Sample",
                provider: AIProvider.chatGPT.rawValue).resolvedSettings(saved))
            XCTAssertThrowsError(try HelperRequest(id: "model", action: .polish, text: "Sample",
                model: "other-model").resolvedSettings(saved))
            XCTAssertEqual(try HelperRequest(id: "ok", action: .translate, text: "Sample").resolvedSettings(saved), saved)
        }
        for provider in AIProvider.allCases {
            XCTAssertEqual(provider.setupURL?.scheme, "https")
        }
    }

    func testLocalSelectionsCannotBeRoutedToOrFromACodexAccountPerRequest() throws {
        let local = HelperSettings(provider: .ollama, model: "local")
        let codex = HelperSettings(provider: .chatGPT, model: "codex-model")
        for (source, dest) in [(local, codex), (codex, local)] {
            XCTAssertThrowsError(try HelperRequest(id: "switch", action: .polish, text: "Sample", provider: dest.provider.rawValue).resolvedSettings(source))
        }
        let existing = HelperRequest(id: "override", action: .translate, text: "Sample", model: "other-codex-model")
        XCTAssertEqual(try existing.resolvedSettings(codex).model, "other-codex-model")
    }

    func testCopilotUsesOnlyTheSavedAccountAndModelForExtensionRequests() throws {
        let saved = HelperSettings(provider: .githubCopilot, model: "approved")
        let request = HelperRequest(id: "ok", action: .translate, text: "Sample")
        XCTAssertEqual(try request.resolvedSettings(saved), saved)
        XCTAssertThrowsError(try HelperRequest(id: "switch", action: .translate, text: "Sample",
            provider: AIProvider.githubCopilot.rawValue).resolvedSettings(HelperSettings()))
        XCTAssertThrowsError(try HelperRequest(id: "model", action: .polish, text: "Sample",
            model: "different").resolvedSettings(saved))
    }

    func testDeepSeekAccountCannotBeEnabledByARemoteRequestOrUseAnArbitraryModel() throws {
        let saved = try HelperSettings(provider: .deepseekAccount).validated()
        XCTAssertEqual(saved.model, "deepseek-flash")
        XCTAssertEqual(saved.baseURL, "")
        XCTAssertThrowsError(try HelperSettings(provider: .deepseekAccount, model: "unreviewed").validated())
        for (previous, next) in [(HelperSettings(), saved.provider), (saved, .chatGPT), (saved, .deepseek)] {
            XCTAssertThrowsError(try HelperRequest(id: "switch", action: .polish, text: "Sample", provider: next.rawValue).resolvedSettings(previous))
        }
        XCTAssertEqual(try HelperRequest(id: "ok", action: .polish, text: "Sample").resolvedSettings(saved), saved)
    }

    /// Opt in with MACHELPER_CHECK_ACCOUNT_TRANSLATION=1 and a local, public
    /// Translation source checkout. No settings changes, real selection, prompt or answer logging.
    @MainActor func testInstalledAccountsRespectTranslationExtensionMessagesWhenRequested() async throws {
        let env = ProcessInfo.processInfo.environment
        try XCTSkipUnless(env["MACHELPER_CHECK_ACCOUNT_TRANSLATION"] == "1")
        let source = try XCTUnwrap(env["MACHELPER_TRANSLATION_SOURCE"])
        let path = URL(fileURLWithPath: source).appendingPathComponent("prompts/translate.txt")
        let system = try String(contentsOf: path, encoding: .utf8)
        // This mirrors the Translation JavaScript command's two JSON fields, shared
        // model selection and source resource, using only a synthetic sentence.
        let data = #"{"text":"The red box contains 17 books.","targetLanguage":"zh-CN"}"#
        let request = HelperRequest(id: "synthetic-translation", action: .translate, text: data,
                                    targetLanguage: "zh-CN", model: "", systemPrompt: system)
        XCTAssertTrue(try request.prompt() == data)
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: directory) }
        for provider in [AIProvider.chatGPT, .deepseekAccount] {
            let result = try await AIProviderClient().answer(request: request, workingDirectory: directory, settings: .init(provider: provider))
            let value = result.text.trimmingCharacters(in: .whitespacesAndNewlines)
            let translated = value.contains("红") && value.contains("书") && (value.contains("17") || value.contains("十七"))
            XCTAssertTrue(translated, "Expected a Chinese translation from " + provider.rawValue)
            XCTAssertFalse(value.contains("targetLanguage") || value.contains("The red box"), "Unexpected source/JSON echo")
        }
    }

    /// A developer may explicitly verify the compiled HTTPS routes without an account.
    /// Always uses a deliberately invalid test value; never opens Keychain or uses user data.
    @MainActor func testLiveVendorAuthenticationBoundariesWhenRequested() async throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["MACHELPER_CHECK_VENDOR_ENDPOINTS"] == "1")
        for provider in AIProvider.allCases.filter(\.usesManualKey) {
            do {
                try await AIProviderClient.testCloudConnection(
                    settings: HelperSettings(provider: provider, model: provider.usesPoe ? "GPT-5.4" : "machelper-connection-test"),
                    unsavedKey: "machelper-invalid-synthetic-key")
                XCTFail("A deliberately invalid credential unexpectedly produced an answer for \(provider.rawValue)")
            } catch CloudTextError.http(let code) {
                XCTAssertTrue([400, 401, 403, 404, 422, 429].contains(code), "\(provider.rawValue) HTTP \(code)")
                print("Reached \(provider.displayName), HTTP \(code). No authenticated answer.")
            } catch {
                XCTFail("\(provider.rawValue): \(error.localizedDescription)")
            }
        }
    }
}
