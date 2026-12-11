import Darwin
import Foundation
import XCTest
@testable import MacHelper

final class GitHubCopilotClientTests: XCTestCase {
    func testRequiresUserAccountAuthentication() {
        for type in ["user", "account"] {
            XCTAssertTrue(GitHubCopilotClient.hasAccount(["isAuthenticated": true, "authType": type]))
        }
        for type in ["env", "gh-cli", "api-key", "hmac", "token", "unknown"] {
            XCTAssertFalse(GitHubCopilotClient.hasAccount(["isAuthenticated": true, "authType": type]))
        }
        XCTAssertFalse(GitHubCopilotClient.hasAccount(["isAuthenticated": false, "authType": "user"]))
    }

    func testCatalogHidesDisabledAndCustomModels() throws {
        let list: [[String: Any]] = [
            ["id": "disabled", "name": "Disabled", "policy": ["state": "disabled"]],
            ["id": "local/custom", "name": "Local BYOK"], ["id": "gpt-5.4", "name": "GPT-5.4"],
            ["id": "gpt-5.4", "name": "Duplicate"], ["id": "claude-sonnet-4.6", "name": "Claude Sonnet"]]
        let catalog = try GitHubCopilotClient.catalog(["models": list])
        XCTAssertEqual(catalog.models.map(\.model), ["gpt-5.4", "claude-sonnet-4.6"])
        XCTAssertEqual(catalog.defaultModel, "gpt-5.4")
        XCTAssertThrowsError(try GitHubCopilotClient.catalog(["models": []]))
    }

    /// Runs the real signed vendor executable against a disposable loopback
    /// model, even on an unsigned machine. No GitHub credential or paid request.
    func testSignedCLIWithOfflineLoopbackModelAndMemoryJournal() throws {
        guard ProcessInfo.processInfo.environment["MACHELPER_TEST_COPILOT_CLI"] == "1" else {
            throw XCTSkip("Set MACHELPER_TEST_COPILOT_CLI=1 on a Mac with the GitHub CLI installed.")
        }
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: root) }
        let system = "Answer in French. System-" + UUID().uuidString
        let prompt = "Question-" + UUID().uuidString
        let answer = "Answer-" + UUID().uuidString
        let server = Process(), port = Pipe()
        server.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        server.arguments = ["-c", """
            import json, os
            from http.server import BaseHTTPRequestHandler, HTTPServer
            class Model(BaseHTTPRequestHandler):
                def log_message(self, *args): pass
                def do_POST(self):
                    data = json.loads(self.rfile.read(int(self.headers['Content-Length'])))
                    valid = (self.path == '/v1/chat/completions' and not data.get('tools') and
                             data['model'] == 'fixture' and any(m['role'] == 'system' and os.environ['SYSTEM'] in str(m['content']) for m in data['messages']) and
                             any(m['role'] == 'user' and os.environ['PROMPT'] in str(m['content']) for m in data['messages']))
                    body = json.dumps({'id': 'fixture', 'object': 'chat.completion', 'choices': [{'index': 0, 'message':
                                      {'role': 'assistant', 'content': os.environ['ANSWER'] if valid else 'wire-mismatch'}, 'finish_reason': 'stop'}]}).encode()
                    self.send_response(200)
                    self.send_header('Content-Type', 'application/json')
                    self.send_header('Content-Length', str(len(body)))
                    self.end_headers()
                    self.wfile.write(body)
            server = HTTPServer(('127.0.0.1', 0), Model)
            print(server.server_port, flush=True)
            server.handle_request()
            """]
        server.environment = ["SYSTEM": system, "PROMPT": prompt, "ANSWER": answer, "HOME": root.path, "PATH": "/usr/bin:/bin"]
        server.standardOutput = port
        server.standardError = FileHandle.nullDevice
        try server.run()
        defer { CopilotRPC.stop(server) }
        let portString = String(decoding: port.fileHandleForReading.availableData, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        let address = "http://127.0.0.1:\(try XCTUnwrap(UInt16(portString)))/v1"
        let runtime = try GitHubCopilotClient.executable()
        let env = ["HOME": root.path, "TMPDIR": root.path, "PATH": "/usr/bin:/bin", "COPILOT_HOME": root.appendingPathComponent("profile").path,
                   "COPILOT_CACHE_HOME": root.appendingPathComponent("cache").path, "COPILOT_OFFLINE": "true", "COPILOT_PROVIDER_TYPE": "openai",
                   "COPILOT_MODEL": "fixture", "COPILOT_PROVIDER_BASE_URL": address, "COPILOT_PROVIDER_API_KEY": "unused-fixture", "COPILOT_AUTO_UPDATE": "false",
                   "COPILOT_DISABLE_LOGIN_SHELL_ENV": "1", "COPILOT_TELEMETRY_DISABLED": "true", "USE_TGREP": "false"]
        do {
            let rpc = try CopilotRPC(executable: runtime, directory: root, environment: env, check: {})
            defer { rpc.close() }
            try rpc.connect()
            XCTAssertEqual(try rpc.call("auth.getStatus")["isAuthenticated"] as? Bool, false)
            let model = "fixture/fixture"
            var options = rpc.sessionOptions(model: model, system: system)
            options["github"] = ["telemetryEnabled": false, "capi": ["enabled": false]] as [String: Any]
            options["inference"] = ["defaultProvider": "fixture", "providers": [
                ["name": "fixture", "type": "openai", "baseUrl": address, "apiKey": "unused-fixture", "wireApi": "completions"]],
                "models": [["provider": "fixture", "id": "fixture", "name": "Fixture"]]] as [String: Any]
            XCTAssertEqual(try rpc.answer(options: options, prompt: prompt, model: model).text, answer)
        }
        guard let paths = FileManager.default.enumerator(at: root, includingPropertiesForKeys: [.isRegularFileKey, .fileSizeKey]) else {
            return XCTFail("Could not enumerate temporary Copilot profile.")
        }
        for case let url as URL in paths {
            let info = try url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
            guard info.isRegularFile == true, (info.fileSize ?? 0) > 0 else { continue }
            // The vendor runtime download cache contains immutable packaged files.
            if url.path.hasPrefix(root.appendingPathComponent("cache/pkg").path + "/") { continue }
            let bytes = try Data(contentsOf: url, options: [.mappedIfSafe])
            for marker in [prompt, answer, system] {
                XCTAssertNil(bytes.range(of: Data(marker.utf8)), "Synthetic text found in \(url.lastPathComponent)")
            }
        }
    }
}
