import Foundation
import XCTest
@testable import MacHelper

final class AIServiceSetupTests: XCTestCase {
    func testCloudAddressesCannotBeChangedByPreferencesOrBrowserMessages() throws {
        let clouds = AIProvider.allCases.filter(\.isCloud)
        XCTAssertEqual(Set(clouds), [.doubao, .qwen, .kimi, .hunyuan, .deepseek, .claude])
        for target in clouds {
            let saved = HelperSettings(provider: target, model: "approved-model")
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

    /// A developer may explicitly verify the compiled HTTPS routes without an account.
    /// Always uses a deliberately invalid test value; never opens Keychain or uses user data.
    @MainActor func testLiveVendorAuthenticationBoundariesWhenRequested() async throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["MACHELPER_CHECK_VENDOR_ENDPOINTS"] == "1")
        for provider in AIProvider.allCases.filter(\.isCloud) {
            do {
                try await AIProviderClient.testCloudConnection(
                    settings: HelperSettings(provider: provider, model: "machelper-connection-test"),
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
