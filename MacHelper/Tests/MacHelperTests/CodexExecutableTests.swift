import Foundation
import XCTest
@testable import MacHelper

final class CodexExecutableTests: XCTestCase {
    func testUsesFixedInstallLocationsWithAppBundlesFirst() {
        let home = URL(fileURLWithPath: "/Users/test")
        let paths = LocalCodexExecutable.candidates(home: home).map(\.path)
        XCTAssertTrue(paths[0].hasPrefix("/Applications/ChatGPT.app/"))
        XCTAssertTrue(paths[1].hasPrefix("/Applications/Codex.app/"))
        XCTAssertEqual(Array(paths.suffix(3)), [
            "/Users/test/.local/bin/codex", "/opt/homebrew/bin/codex", "/usr/local/bin/codex"
        ])
    }

    func testChecksResolvedRegularExecutableAndContinuesPastIneligibleFiles() throws {
        let dir = try temporaryDirectory()
        let missing = dir.appendingPathComponent("missing")
        let plain = dir.appendingPathComponent("plain")
        let unsigned = dir.appendingPathComponent("unsigned")
        let target = dir.appendingPathComponent("signed-fixture")
        let link = dir.appendingPathComponent("codex")
        for file in [plain, unsigned, target] { try Data().write(to: file) }
        for file in [unsigned, target] { try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: file.path) }
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: target)
        var checked: [URL] = []
        let result = LocalCodexExecutable.resolve([missing, dir, plain, unsigned, link]) {
            checked.append($0)
            return $0 == target
        }
        XCTAssertEqual(checked, [unsigned, target])
        XCTAssertEqual(result, target)
    }

    func testRejectsShellShimsAndUnrelatedSignedExecutables() throws {
        let dir = try temporaryDirectory()
        let shim = dir.appendingPathComponent("codex")
        try Data("#!/bin/sh\nexit 0\n".utf8).write(to: shim)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: shim.path)
        XCTAssertNil(LocalCodexExecutable.resolve([shim, URL(fileURLWithPath: "/usr/bin/true")]))
    }

    /// Explicit opt-in sends one synthetic prompt using the signed-in ChatGPT account.
    /// Supplying the standalone binary alone exercises the fallback without moving any installed apps.
    @MainActor func testSignedStandaloneAnswersWhenRequested() async throws {
        guard let path = ProcessInfo.processInfo.environment["MACHELPER_TEST_STANDALONE_CODEX"], path.hasPrefix("/") else {
            throw XCTSkip("Set MACHELPER_TEST_STANDALONE_CODEX to an official signed binary to enable this live check.")
        }
        let executable = URL(fileURLWithPath: path)
        let working = try temporaryDirectory()
        let client = LocalGPTClient(transport: LocalGPTProcessTransport(candidates: [executable]),
                                    requestTimeout: 35, answerTimeout: 90)
        do {
            let list = try await client.listModels(workingDirectory: working)
            XCTAssertFalse(list.models.isEmpty)
            _ = try await client.connect(threadID: nil, workingDirectory: working)
            let answer = try await client.answer(prompt: "Return only the word BLUE.", requestID: UUID(), onDelta: { _ in })
            XCTAssertEqual(answer.text.trimmingCharacters(in: .whitespacesAndNewlines), "BLUE")
        } catch {
            await client.disconnect()
            throw error
        }
        await client.disconnect()
    }

    private func temporaryDirectory() throws -> URL {
        let url = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false)
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        return url
    }
}
