// Generated from Shared/host-services.json. Do not edit.
// Regenerate with python3 scripts/generate-host-services.py
import Foundation

public enum HostLimits {
    public static let sentenceUTF16 = 2000
    public static let sentenceUTF8 = 8000
    public static let phraseUTF16 = 128
    public static let companionBytes = 32768
    public static let panelBytes = 96000
    public static let commandAICalls = 8
    public static let companionAICalls = 1
}

@MainActor
public protocol AnswerService: AnyObject {
    func transform(_ payload: HelperRequest) async throws -> AIProviderAnswer
    func testConnection() async throws
}

@MainActor
public protocol WorkerService: AnyObject {
    func invoke(command: String, input: [String: Any], onProgress: (@MainActor ([String: Any]) -> Void)?) async throws -> [String: Any]
}
