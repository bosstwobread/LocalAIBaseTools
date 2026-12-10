import Foundation
import XCTest
@testable import MacHelper

final class DeepSeekAccountClientTests: XCTestCase {
    private let id = "session-ae51f60e-d6b4-472e-95dd-0235211fe4fb"
    private func stream(_ events: [[String: Any]]) throws -> Data {
        var data = Data()
        for event in events { data.append(try JSONSerialization.data(withJSONObject: event)); data.append(10) }
        return data
    }
    private var start: [String: Any] { ["type": "session", "sessionId": id] }
    private var end: [String: Any] { ["type": "final", "sessionId": id, "text": "  answer.\n", "reason": ["kind": "completed"]] }

    func testOnlyFinalAnswerLeavesTheAdapter() throws {
        let data = try stream([start, ["type": "thinking", "text": "not a result"], ["type": "text", "text": "provisional"], end])
        let answer = try DeepSeekAccountClient.parse(data)
        XCTAssertEqual(answer, AIProviderAnswer(text: "  answer.\n", model: "deepseek-flash"))
        for type in ["tool_call", "tool_result", "error", "new_type"] {
            XCTAssertThrowsError(try DeepSeekAccountClient.parse(stream([start, ["type": type], end])))
        }
        for field in [["sessionId": "another-id"], ["text": ""], ["text": "null\0"], ["reason": ["kind": "aborted"]]] as [[String: Any]] {
            XCTAssertThrowsError(try DeepSeekAccountClient.parse(stream([start, end.merging(field) { _, new in new }])))
        }
        XCTAssertThrowsError(try DeepSeekAccountClient.parse(stream([start, end, end])))
        XCTAssertThrowsError(try DeepSeekAccountClient.parse(stream([start, ["type": "status"]])))
        XCTAssertThrowsError(try DeepSeekAccountClient.parse(Data(repeating: 48, count: 512 * 1024 + 1)))
    }

    func testProfileAllowsOnlyAuditedPlugins() throws {
        let rows = DeepSeekAccountClient.enabled.sorted().map { "- id: \($0)\n  disabled: false\n" }.joined()
        XCTAssertTrue(DeepSeekAccountClient.verifiedActiveRows(Data((rows + "- id: tool-bash\n  disabled: true\n").utf8)))
        for extra in ["tool-bash", "tool-fs", "tool-web", "llm-deepseek", "settings", "llm-retry",
                      "session-persistence-jsonl", "session-log-deepseek", "session-telemetry-otel"] {
            XCTAssertFalse(DeepSeekAccountClient.verifiedActiveRows(Data((rows + "- id: \(extra)\n").utf8)))
        }
        XCTAssertFalse(DeepSeekAccountClient.verifiedActiveRows(Data((rows + "- id: tools\n  disabled: false\n").utf8)))
        XCTAssertFalse(DeepSeekAccountClient.verifiedActiveRows(Data(rows.replacingOccurrences(of: "- id: credentials\n", with: "- id: unexpected\n").utf8)))
        XCTAssertThrowsError(try DeepSeekAccountClient.makePatch(defaults: Data(rows.utf8), credentials: URL(fileURLWithPath: "/tmp"),
                                                               storage: URL(fileURLWithPath: "/tmp")))
    }

    func testPipeHandlesLargeInputAndEnforcesLimits() throws {
        let directory = try DeepSeekAccountClient.makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let mode = try FileManager.default.attributesOfItem(atPath: directory.path)[.posixPermissions] as? NSNumber
        XCTAssertEqual(mode?.intValue, 0o700)
        let input = Data(repeating: 113, count: 180_000)
        XCTAssertEqual(try DeepSeekAccountClient.run(URL(fileURLWithPath: "/bin/cat"), arguments: [], input: input, directory: directory,
                       environment: [:], deadline: .now + .seconds(5), cancellation: HarnessCancellation()), input)
        XCTAssertThrowsError(try DeepSeekAccountClient.run(URL(fileURLWithPath: "/usr/bin/yes"), arguments: [], input: Data(), directory: directory,
                         environment: [:], deadline: .now + .seconds(5), cancellation: HarnessCancellation())) {
            XCTAssertEqual($0 as? DeepSeekAccountClient.Failure, .limit)
        }
    }

    func testChildStopsOnCancellationAndTimeout() throws {
        let directory = try DeepSeekAccountClient.makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let cancellation = HarnessCancellation()
        DispatchQueue.global().asyncAfter(deadline: .now() + 0.1) { cancellation.cancel() }
        XCTAssertThrowsError(try DeepSeekAccountClient.run(URL(fileURLWithPath: "/bin/sleep"), arguments: ["10"], input: Data(), directory: directory,
                        environment: [:], deadline: .now + .seconds(5), cancellation: cancellation)) {
            XCTAssertEqual($0 as? LocalGPTError, .cancelled)
        }
        XCTAssertThrowsError(try DeepSeekAccountClient.run(URL(fileURLWithPath: "/bin/sleep"), arguments: ["10"], input: Data(), directory: directory,
                        environment: [:], deadline: .now + .milliseconds(100), cancellation: HarnessCancellation())) {
            XCTAssertEqual($0 as? DeepSeekAccountClient.Failure, .timeout)
        }
    }

    func testLiveSignedDesktopAccount() async throws {
        guard ProcessInfo.processInfo.environment["MACHELPER_LIVE_DEEPSEEK_ACCOUNT_TEST"] == "1" else {
            throw XCTSkip("Opt in to the synthetic test on a Mac signed in to the supported DeepSeek Harness build.")
        }
        let adapter = DeepSeekAccountClient()
        try await adapter.checkInstallation()
        let answer = try await adapter.answer(model: DeepSeekAccountClient.modelID, prompt: "The sky is blue.",
                                              system: "Translate the user's sentence into Simplified Chinese. Return only the translation.")
        XCTAssertTrue(answer.text.count <= 40 && answer.text.contains("天") && answer.text.contains("蓝"))
    }
}
