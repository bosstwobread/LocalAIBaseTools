import XCTest
@testable import MacHelper

final class AssistantDirectoryTests: XCTestCase {
    func testPopularAssistantsAreSeparateFromRoutesAndLocalServers() {
        let all = AssistantDirectory.entries
        XCTAssertEqual(all.filter { $0.section == .international }.count, 10)
        XCTAssertEqual(all.filter { $0.section == .china }.count, 5)
        XCTAssertEqual(all.filter { $0.section == .local }.count, 2)
        let methods = all.flatMap(\.methods)
        XCTAssertEqual(Set(methods), Set(AIProvider.allCases))
        XCTAssertEqual(methods.count, Set(methods).count)
        XCTAssertEqual(AssistantDirectory.entry(for: .chatGPT), AssistantDirectory.entry(for: .openAIAPI))
        XCTAssertEqual(AssistantDirectory.entry(for: .deepseek), AssistantDirectory.entry(for: .deepseekAccount))
        XCTAssertEqual(AssistantDirectory.entry(for: .hunyuan)?.name, "Yuanbao")
        XCTAssertTrue(all.filter { $0.methods.isEmpty }.allSatisfy { $0.note != nil && $0.informationURL.scheme == "https" })
    }
    func testSearchWorksWithLocalAndProviderNames() {
        let all = AssistantDirectory.entries
        for (query, name) in [("豆包","Doubao"),(" 腾讯 ","Yuanbao"),("codex","ChatGPT"),("moonshot","Kimi"),("MISTRAL","Mistral Vibe")] {
            XCTAssertEqual(all.filter { $0.matches(query) }.map(\.name), [name])
        }
        XCTAssertTrue(all.allSatisfy { $0.matches("  ") })
        XCTAssertTrue(all.filter { $0.matches("no such assistant!") }.isEmpty)
    }
}
