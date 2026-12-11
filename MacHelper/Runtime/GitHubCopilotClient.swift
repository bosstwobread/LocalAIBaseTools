import Darwin
import Foundation
import Security

/// The signed Copilot CLI owns browser authorization and credentials. All model
/// traffic uses its local SDK protocol. Each request has a fresh in-memory journal.
public struct GitHubCopilotClient: Sendable {
    enum Failure: LocalizedError {
        case installation, signIn, unavailable, invalid
        var errorDescription: String? {
            switch self {
            case .installation: return L("Install a signed GitHub Copilot CLI that supports protocol 4, then try again.")
            case .signIn: return L("Sign in with GitHub and check that your account has Copilot access.")
            case .unavailable: return L("GitHub Copilot could not complete the request. Check your connection and Copilot allowance.")
            case .invalid: return L("GitHub Copilot did not return a complete text-only answer.")
            }
        }
    }

    public init() {}

    static func executable() throws -> URL {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        let prefixes = [home + "/.local", "/opt/homebrew", "/usr/local"]
        var paths: [String] = []
        for prefix in prefixes {
            paths.append("\(prefix)/bin/copilot")
            let packages = "\(prefix)/lib/node_modules/@github/copilot/node_modules/@github"
            for architecture in ["arm64", "x64"] {
                paths.append("\(packages)/copilot-darwin-\(architecture)/copilot")
            }
        }
        let rule = #"anchor apple generic and identifier "copilot" and certificate leaf[subject.OU] = "VEKTX9H2N7""#
        var requirement: SecRequirement?
        guard SecRequirementCreateWithString(rule as CFString, [], &requirement) == errSecSuccess,
              let requirement else { throw Failure.installation }
        for path in paths {
            let url = URL(fileURLWithPath: path).resolvingSymlinksInPath().standardizedFileURL
            guard FileManager.default.isExecutableFile(atPath: url.path) else { continue }
            var code: SecStaticCode?
            if SecStaticCodeCreateWithPath(url as CFURL, [], &code) == errSecSuccess, let code,
               SecStaticCodeCheckValidity(code, SecCSFlags(rawValue: kSecCSStrictValidate), requirement) == errSecSuccess {
                return url
            }
        }
        throw Failure.installation
    }

    private static func environment(work: URL) throws -> [String: String] {
        let home = FileManager.default.homeDirectoryForCurrentUser
        let profile = home.appendingPathComponent("Library/Application Support/LocalAIBaseTools/GitHubCopilot", isDirectory: true)
        try FileManager.default.createDirectory(at: profile, withIntermediateDirectories: true,
                                               attributes: [.posixPermissions: 0o700])
        return ["HOME": home.path, "PATH": "/usr/bin:/bin:/usr/sbin:/sbin", "TMPDIR": work.path, "LANG": "en_US.UTF-8",
                "COPILOT_HOME": profile.path, "COPILOT_AUTO_UPDATE": "false", "COPILOT_TELEMETRY_DISABLED": "true",
                "COPILOT_DISABLE_LOGIN_SHELL_ENV": "1", "COPILOT_OTEL_ENABLED": "false", "COPILOT_PLUGIN_DIR_ONLY": "true",
                "COPILOT_MCP_TOOL_CACHE": "false", "USE_TGREP": "false"]
    }

    /// Triggered only by the user's Sign in action. The vendor opens the browser
    /// and handles the OAuth callback. Never read, echo or forward its output.
    public static func signIn() async throws {
        try await runJob { executable, work, environment, check in
            let process = Process()
            process.executableURL = executable
            process.arguments = ["login", "--host", "https://github.com", "--web-flow"]
            process.currentDirectoryURL = work
            process.environment = environment
            process.standardInput = FileHandle.nullDevice
            process.standardOutput = FileHandle.nullDevice
            process.standardError = FileHandle.nullDevice
            try process.run()
            defer { CopilotRPC.stop(process) }
            let deadline = ContinuousClock.now + .seconds(300)
            while process.isRunning {
                try check()
                guard ContinuousClock.now < deadline else { throw Failure.signIn }
                usleep(50_000)
            }
            guard process.terminationStatus == 0 else { throw Failure.signIn }
        }
    }

    private static func runJob<T: Sendable>(_ body: @escaping @Sendable (URL, URL, [String: String], @escaping () throws -> Void) throws -> T) async throws -> T {
        let cancellation = HarnessCancellation()
        return try await withTaskCancellationHandler {
            try await Task.detached(priority: .userInitiated) {
                try cancellation.check()
                let executable = try Self.executable()
                let work = FileManager.default.temporaryDirectory.appendingPathComponent("MacHelper-Copilot-" + UUID().uuidString)
                try FileManager.default.createDirectory(at: work, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
                defer { try? FileManager.default.removeItem(at: work) }
                return try body(executable, work, try environment(work: work), cancellation.check)
            }.value
        } onCancel: { cancellation.cancel() }
    }

    private func withAccount<T: Sendable>(_ body: @escaping @Sendable (CopilotRPC) throws -> T) async throws -> T {
        try await Self.runJob { executable, work, environment, check in
            let rpc = try CopilotRPC(executable: executable, directory: work, environment: environment, check: check)
            defer { rpc.close() }
            try rpc.connect()
            let status = try rpc.call("auth.getStatus")
            guard Self.hasAccount(status) else { throw Failure.signIn }
            return try body(rpc)
        }
    }

    static func hasAccount(_ status: [String: Any]) -> Bool {
        guard status["isAuthenticated"] as? Bool == true, let type = status["authType"] as? String else { return false }
        // SDK v4 reports a stored user or account credential. Exclude gh, API
        // keys, service tokens and any authentication supplied by the environment.
        return type == "user" || type == "account"
    }

    public func listModels() async throws -> LocalGPTModelCatalog {
        try await withAccount { try Self.catalog($0.call("models.list")) }
    }

    static func catalog(_ value: [String: Any]) throws -> LocalGPTModelCatalog {
        guard let entries = value["models"] as? [[String: Any]], entries.count <= 256 else { throw Failure.invalid }
        var seen: Set<String> = []
        let models = entries.compactMap { entry -> LocalGPTModel? in
            guard let id = entry["id"] as? String, Self.validModel(id),
                  let name = entry["name"] as? String, LocalGPTModel.validIdentifier(name),
                  (entry["policy"] as? [String: Any])?["state"] as? String != "disabled",
                  seen.insert(id).inserted else { return nil }
            return LocalGPTModel(model: id, displayName: name, isDefault: seen.count == 1,
                                 defaultReasoningEffort: nil, supportedReasoningEfforts: [])
        }
        guard let first = models.first else { throw AIProviderError.modelUnavailable }
        return LocalGPTModelCatalog(models: models, defaultModel: first.model)
    }

    private static func validModel(_ value: String) -> Bool {
        LocalGPTModel.validIdentifier(value) && value.utf8.allSatisfy {
            (65...90).contains($0) || (97...122).contains($0) || (48...57).contains($0) || [45, 46, 95].contains($0)
        }
    }

    func answer(model: String, prompt: String, system: String) async throws -> AIProviderAnswer {
        guard Self.validModel(model) else { throw AIProviderError.modelRequired }
        try HelperRequest.validateSystemPrompt(system)
        guard !prompt.isEmpty, !prompt.contains("\0"), prompt.utf8.count <= HelperRequest.maximumExplicitPromptTextBytes
        else { throw Failure.invalid }
        return try await withAccount { rpc in
            let catalog = try Self.catalog(rpc.call("models.list"))
            guard catalog.models.contains(where: { $0.model == model }) else { throw AIProviderError.modelUnavailable }
            return try rpc.answer(options: rpc.sessionOptions(model: model, system: system), prompt: prompt, model: model)
        }
    }
}

/// Minimal single-request client of GitHub's SDK protocol v4. No shell, TCP
/// listener, general command interface or SDK tool implementation is exposed.
final class CopilotRPC {
    typealias Failure = GitHubCopilotClient.Failure
    private let process = Process()
    private let input = Pipe(), output = Pipe()
    private let check: () throws -> Void
    private let deadline = ContinuousClock.now + .seconds(120)
    private let sessionID = UUID().uuidString.lowercased()
    private var count = 0, totalReceived = 0
    private var buffer = Data()
    // Virtual paths are dictionary keys only. They are never resolved on the Mac.
    private var files: [String: String] = [:]
    private var directories: Set<String> = ["/", "/workspace", "/session"]
    private var fileBytes = 0
    private let fileLimit = 4 * 1024 * 1024
    private static let headerEnd = Data("\r\n\r\n".utf8)

    init(executable: URL, directory: URL, environment: [String: String], check: @escaping () throws -> Void) throws {
        self.check = check
        process.executableURL = executable
        process.currentDirectoryURL = directory
        process.environment = environment
        process.arguments = ["--headless", "--stdio", "--no-auto-update", "--log-level", "none", "--disable-client-telemetry",
                             "--disable-builtin-mcps", "--no-custom-instructions", "--sync-session=off"]
        process.standardInput = input
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        for fd in [input.fileHandleForWriting.fileDescriptor, output.fileHandleForReading.fileDescriptor] {
            guard fcntl(fd, F_SETFL, O_NONBLOCK) != -1 else { throw Failure.unavailable }
        }
        guard fcntl(input.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1) == 0 else { throw Failure.unavailable }
        try process.run()
    }

    static func stop(_ process: Process) {
        if process.isRunning { kill(process.processIdentifier, SIGKILL) }
        process.waitUntilExit()
    }

    func close() {
        try? input.fileHandleForWriting.close()
        Self.stop(process)
        try? output.fileHandleForReading.close()
    }

    func connect() throws {
        let hello = try call("connect")
        guard hello["ok"] as? Bool == true, hello["protocolVersion"] as? Int == 4 else { throw Failure.installation }
    }

    func sessionOptions(model: String, system: String) -> [String: Any] {
        ["sessionId": sessionID, "clientName": "MacHelper", "model": model, "policy": ["allowedModels": [model]],
         "systemMessage": ["mode": "replace", "content": system], "enableConfigDiscovery": false,
         "tools": ["availableTools": [], "definitions": []], "permissions": ["request": true],
         "github": ["telemetryEnabled": false, "interactiveUser": false],
         "extensions": ["enabled": false], "mcp": ["servers": [:], "oauthTokenStorage": "in-memory"],
         "hooks": ["enableHostHooks": false, "enableRepositoryHooks": false], "skills": ["enabled": false],
         "git": ["enableHostGitOperations": false], "instructions": ["onDemandDiscovery": false],
         "state": ["enableCrossSessionStore": false, "memory": ["enabled": false], "infiniteSessions": ["enabled": false],
                   "embeddingCacheStorage": "in-memory", "skipEmbeddingRetrieval": true]]
    }

    func answer(options: [String: Any], prompt: String, model: String) throws -> AIProviderAnswer {
        guard try call("sessionFs.setProvider", ["initialCwd": "/workspace", "sessionStatePath": "/session", "conventions": "posix"])["success"] as? Bool == true
        else { throw Failure.invalid }
        let created = try call("session.create", options)
        guard created["sessionId"] as? String == sessionID, created["isRemote"] as? Bool == false,
              (created["modelState"] as? [String: Any])?["modelId"] as? String == model else { throw Failure.invalid }
        let configured = try call("session.options.update", ["sessionId": sessionID, "instructions": ["skipCustomInstructions": true],
            "plugins": ["installed": []], "skills": ["includedBuiltinSkills": []], "agents": ["localDiscoveryOnly": true],
            "git": ["coauthorEnabled": false], "tools": ["manageScheduleEnabled": false]])
        guard configured["success"] as? Bool == true, configured["pluginHookCount"] as? Int == 0,
              let tools = try call("session.tools.getCurrentMetadata", ["sessionId": sessionID])["tools"] as? [Any], tools.isEmpty
        else { throw Failure.invalid }
        let result = try call("session.sendAndWait", ["sessionId": sessionID, "prompt": prompt])
        guard result["aborted"] as? Bool == false, let id = result["messageId"] as? String, !id.isEmpty,
              let event = result["response"] as? [String: Any], event["type"] as? String == "assistant.message",
              let data = event["data"] as? [String: Any], data["originatingMessageId"] as? String == id,
              (data["toolRequests"] as? [Any])?.isEmpty == true,
              let text = data["content"] as? String, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              !text.contains("\0"), text.utf8.count <= 96 * 1024 else { throw Failure.invalid }
        return AIProviderAnswer(text: text, model: model)
    }

    func call(_ method: String, _ params: [String: Any] = [:]) throws -> [String: Any] {
        count += 1
        try send(["jsonrpc": "2.0", "id": count, "method": method, "params": params])
        while true {
            let message = try nextMessage()
            if let incoming = message["method"] as? String {
                if let id = message["id"] {
                    guard incoming.hasPrefix("sessionFs."), let args = message["params"] as? [String: Any],
                          args["sessionId"] as? String == sessionID else { throw Failure.invalid }
                    try send(["jsonrpc": "2.0", "id": id, "result": try sessionFile(incoming, args)])
                } else if incoming == "session.event", let p = message["params"] as? [String: Any],
                          let event = p["event"] as? [String: Any], let type = event["type"] as? String,
                          type.hasPrefix("tool.") || type.hasPrefix("subagent.") || type == "permission.requested" {
                    throw Failure.invalid
                }
                continue
            }
            guard message["id"] as? Int == count, message["error"] == nil,
                  let result = message["result"] as? [String: Any] else { throw Failure.unavailable }
            return result
        }
    }

    /// Support only the bounded UTF-8 journal and metadata operations used by
    /// a single tool-free turn. Refuse all other callbacks before giving a result.
    private func sessionFile(_ method: String, _ params: [String: Any]) throws -> Any {
        guard let path = params["path"] as? String, path.utf8.count <= 512,
              path == "/" || path == "/workspace" || path == "/session" || path.hasPrefix("/session/"),
              !path.split(separator: "/").contains("..") else { throw Failure.invalid }
        let missing = ["code": "ENOENT"]
        switch method {
        case "sessionFs.readFile":
            if let content = files[path] { return ["content": content] }
            return ["content": "", "error": missing] as [String: Any]
        case "sessionFs.exists":
            return ["exists": files[path] != nil || directories.contains(path)]
        case "sessionFs.stat":
            let date = "2000-01-01T00:00:00.000Z"
            var result: [String: Any] = ["isFile": files[path] != nil, "isDirectory": directories.contains(path),
                "size": files[path]?.utf8.count ?? 0, "mtime": date, "birthtime": date]
            if files[path] == nil, !directories.contains(path) { result["error"] = missing }
            return result
        case "sessionFs.mkdir":
            guard directories.count < 64 else { throw Failure.invalid }
            directories.insert(path)
        case "sessionFs.writeFile", "sessionFs.appendFile":
            guard let content = params["content"] as? String, !directories.contains(path),
                  files[path] != nil || files.count < 64 else { throw Failure.invalid }
            let append = method == "sessionFs.appendFile"
            let next = fileBytes + content.utf8.count - (append ? 0 : (files[path]?.utf8.count ?? 0))
            guard next <= fileLimit else { throw Failure.invalid }
            files[path] = (append ? (files[path] ?? "") : "") + content
            fileBytes = next
        default: throw Failure.invalid
        }
        return NSNull()
    }

    private func ready(_ fd: Int32, _ event: Int16) throws {
        var item = pollfd(fd: fd, events: event, revents: 0)
        while true {
            try check()
            guard ContinuousClock.now < deadline else { throw Failure.unavailable }
            let n = poll(&item, 1, 50)
            if n > 0 { return }
            if n < 0 && errno != EINTR { throw Failure.unavailable }
        }
    }

    private func send(_ value: [String: Any]) throws {
        let data = try JSONSerialization.data(withJSONObject: value)
        var frame = Data("Content-Length: \(data.count)\r\n\r\n".utf8)
        frame.append(data)
        let fd = input.fileHandleForWriting.fileDescriptor
        var offset = 0
        while offset < frame.count {
            try ready(fd, Int16(POLLOUT))
            let n = frame.withUnsafeBytes { write(fd, $0.baseAddress!.advanced(by: offset), frame.count - offset) }
            if n > 0 { offset += n }
            else if n == 0 || (errno != EINTR && errno != EAGAIN) { throw Failure.unavailable }
        }
    }

    private func nextMessage() throws -> [String: Any] {
        while true {
            if let end = buffer.range(of: Self.headerEnd) {
                guard end.lowerBound - buffer.startIndex < 512,
                      let header = String(data: buffer[..<end.lowerBound], encoding: .ascii),
                      header.lowercased().hasPrefix("content-length:"),
                      let size = Int(header.dropFirst("content-length:".count).trimmingCharacters(in: .whitespaces)),
                      (1...fileLimit).contains(size) else { throw Failure.invalid }
                if buffer.endIndex - end.upperBound >= size {
                    let last = end.upperBound + size
                    let payload = buffer[end.upperBound..<last]
                    let object = try JSONSerialization.jsonObject(with: payload)
                    buffer.removeSubrange(..<last)
                    guard let message = object as? [String: Any] else { throw Failure.invalid }
                    return message
                }
            } else if buffer.count >= 512 { throw Failure.invalid }
            let fd = output.fileHandleForReading.fileDescriptor
            try ready(fd, Int16(POLLIN))
            var bytes = [UInt8](repeating: 0, count: 16_384)
            let n = read(fd, &bytes, bytes.count)
            if n > 0 {
                totalReceived += n
                guard totalReceived <= 16 * 1024 * 1024 else { throw Failure.invalid }
                buffer.append(contentsOf: bytes.prefix(n))
            } else if n == 0 || (errno != EINTR && errno != EAGAIN) { throw Failure.unavailable }
        }
    }
}
