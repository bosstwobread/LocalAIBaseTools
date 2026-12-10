import CryptoKit
import Darwin
import Foundation
import Security

/// Adapts only the reviewed, vendor-signed desktop installation. The vendor process
/// reads its own account credential. MacHelper never receives the underlying secret.
struct DeepSeekAccountClient: Sendable {
    static let modelID = "deepseek-flash"
    private static let version = "0.2.2-rc.5"
    private static let app = URL(fileURLWithPath: "/Applications/DeepSeek Harness.app", isDirectory: true)
    private static let digest = "0182ae19f65ea647ec2aec1ad66b783ae32cfdb779c46cd1ed0e79c658366de7"
    /// tools + native executor are the loop's required registry/dispatcher. None of
    /// the plugins that register an executable tool are enabled. No retry, session
    /// persistence, model fallback, filesystem, shell, MCP, remote listener or telemetry.
    static let enabled: Set<String> = [
        "llm", "deepseek-llm-api-extensions", "session", "session-projection", "agent", "agent-default-model",
        "authorization", "deepseek-account", "credentials", "llm-deepseek-account", "tools", "tool-executor-native",
        "system-prompt", "agent-loop", "headless-startup", "headless-runner", "storage", "storage-json",
        "storage-domain", "typert", "typert-loader", "typert-gateway", "remote-access", "timer"
    ]

    enum Failure: LocalizedError, Equatable {
        case installation, configuration, account, unavailable, invalid, limit, timeout, template
        var errorDescription: String? {
            switch self {
            case .installation: return L("Install the supported, signed DeepSeek Harness desktop app (0.2.2-rc.5) in Applications.")
            case .configuration: return L("The installed DeepSeek Harness profile could not be verified. No prompt was sent.")
            case .account: return L("Sign in to the DeepSeek Harness desktop app, then test the connection again.")
            case .unavailable: return L("DeepSeek Harness could not complete this request. Check your desktop sign-in, connection and account quota.")
            case .invalid: return L("DeepSeek Harness did not return a complete text-only answer.")
            case .limit: return L("The DeepSeek Harness request or response exceeded the size limit.")
            case .timeout: return L("DeepSeek Harness timed out.")
            case .template: return L("DeepSeek Harness treats double opening braces as template variables. Remove them from the system prompt or choose another service.")
            }
        }
    }

    private static func verifiedCLI() throws -> URL {
        let rule = #"anchor apple generic and identifier "com.deepseek.dsh" and certificate leaf[subject.OU] = "NAN929V4UM""#
        var req: SecRequirement?
        var code: SecStaticCode?
        let cli = app.appendingPathComponent("Contents/Resources/runtime/cli/bin/dsh")
        guard app.resolvingSymlinksInPath().standardizedFileURL.path == app.path,
              cli.resolvingSymlinksInPath().standardizedFileURL.path == cli.path,
              FileManager.default.isExecutableFile(atPath: cli.path),
              SecRequirementCreateWithString(rule as CFString, [], &req) == errSecSuccess, let req,
              SecStaticCodeCreateWithPath(app as CFURL, [], &code) == errSecSuccess, let code,
              SecStaticCodeCheckValidity(code, SecCSFlags(rawValue: kSecCSStrictValidate), req) == errSecSuccess,
              let plist = try? Data(contentsOf: app.appendingPathComponent("Contents/Info.plist")),
              let info = try? PropertyListSerialization.propertyList(from: plist, format: nil) as? [String: Any],
              info["CFBundleShortVersionString"] as? String == version else { throw Failure.installation }
        return cli
    }

    /// Local-only discovery. A successful inference is required to verify sign-in.
    func checkInstallation() async throws {
        _ = try await Task.detached(priority: .utility) { try Self.verifiedCLI() }.value
        try Task.checkCancellation()
    }

    func answer(model: String, prompt: String, system: String) async throws -> AIProviderAnswer {
        guard model.isEmpty || model == Self.modelID else { throw AIProviderError.modelUnavailable }
        try HelperRequest.validateSystemPrompt(system)
        // The vendor interpolates its persona template. Never silently rewrite source instructions.
        guard !system.contains("{{") else { throw Failure.template }
        guard !prompt.isEmpty, !prompt.contains("\0"), prompt.utf8.count <= HelperRequest.maximumExplicitPromptTextBytes else { throw Failure.limit }
        let cancel = HarnessCancellation()
        let credential = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".dsh/.credentials.yaml")
        return try await withTaskCancellationHandler {
            try await Task.detached(priority: .userInitiated) {
                let clock = ContinuousClock()
                let deadline = clock.now + .seconds(100)
                try cancel.check()
                let cli = try Self.verifiedCLI()
                guard FileManager.default.fileExists(atPath: credential.path) else { throw Failure.account }
                let root = try Self.makeDirectory()
                defer { try? FileManager.default.removeItem(at: root) }
                let job = root.appendingPathComponent("work")
                try FileManager.default.createDirectory(at: job, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
                // No inherited environment, current repository, user-wide DSH patches,
                // custom model endpoint, shell startup hooks or vendor API key.
                var env = ["PATH": "/usr/bin:/bin", "LANG": "en_US.UTF-8", "HOME": root.path, "TMPDIR": root.path,
                           "DSH_HOME": root.appendingPathComponent("dsh").path, "DSH_TELEMETRY_MODE": "OFF"]
                func run(_ args: [String], input: Data = Data(), env: [String: String]) throws -> Data {
                    try Self.run(cli, arguments: args, input: input, directory: job, environment: env,
                                 deadline: deadline, cancellation: cancel)
                }
                let defaults = try run(["headless", "--dump-default-config"], env: env)
                let patch = try Self.makePatch(defaults: defaults, credentials: credential, storage: root.appendingPathComponent("storage"))
                let file = root.appendingPathComponent("mac-helper.yml")
                try patch.write(to: file, options: .withoutOverwriting)
                let args = ["headless", "--patch", file.path]
                let composite = try run(args + ["--dump-config"], env: env)
                guard Self.verifiedActiveRows(composite) else { throw Failure.configuration }
                // Only the static extension system prompt enters the child's environment.
                // The YAML contains a constant expression. User text goes only over stdin.
                env["MACHELPER_DSH_INSTRUCTIONS"] = system
                let data = try run(args + ["--json", "-"], input: Data(prompt.utf8), env: env)
                try cancel.check()
                return try Self.parse(data)
            }.value
        } onCancel: { cancel.cancel() }
    }

    static func makePatch(defaults: Data, credentials: URL, storage: URL) throws -> Data {
        guard SHA256.hash(data: defaults).map({ String(format: "%02x", $0) }).joined() == digest,
              let template = String(data: defaults, encoding: .utf8) else { throw Failure.configuration }
        let ids = template.split(separator: "\n").filter { $0.hasPrefix("- id: ") }.map { String($0.dropFirst(6)) }
        guard Set(ids).count == ids.count, enabled.isSubset(of: Set(ids)) else { throw Failure.configuration }
        var yaml = ""
        for id in ids where id != "system-prompt" {
            var row: [String: Any] = ["id": id, "disabled": !enabled.contains(id)]
            switch id {
            case "agent-default-model": row["config"] = ["provider": "deepseek-account", "model": modelID]
            case "credentials": row["config"] = ["path": credentials.path, "watch": false]
            case "storage-json": row["config"] = ["root": storage.path]
            default: break
            }
            let json = try JSONSerialization.data(withJSONObject: row, options: [.sortedKeys, .withoutEscapingSlashes])
            yaml += "- " + String(decoding: json, as: UTF8.self) + "\n"
        }
        yaml += """
        - id: system-prompt
          disabled: false
          config:
            includeHarnessIdentity: false
            includeRuntimeContext: false
            personaPrefix: !!js process.env.MACHELPER_DSH_INSTRUCTIONS

        """
        return Data(yaml.utf8)
    }

    /// This is the fixed version's normalized dump, not a general YAML parser.
    /// The base bytes are pinned, and all independently supplied profile layers live
    /// inside the private fresh DSH_HOME. No user-authored YAML ever reaches dsh.
    static func verifiedActiveRows(_ data: Data) -> Bool {
        guard let dump = String(data: data, encoding: .utf8) else { return false }
        var active: Set<String> = [], seen: Set<String> = []
        var current: String?, disabled = false
        func finish() { if let current, !disabled { active.insert(current) } }
        for line in dump.split(separator: "\n") {
            if line.hasPrefix("- id: ") {
                finish()
                let id = String(line.dropFirst(6))
                guard seen.insert(id).inserted else { return false }
                current = id; disabled = false
            } else if line.hasPrefix("  disabled: ") {
                guard current != nil, line == "  disabled: true" || line == "  disabled: false" else { return false }
                disabled = line == "  disabled: true"
            }
        }
        finish()
        return active == enabled
    }

    static func parse(_ data: Data) throws -> AIProviderAnswer {
        guard data.count <= 512 * 1024 else { throw Failure.limit }
        let lines = data.split(separator: 10)
        guard (2...256).contains(lines.count) else { throw Failure.invalid }
        var session: String?, answer: String?
        for (index, line) in lines.enumerated() {
            guard let event = try? JSONSerialization.jsonObject(with: Data(line)) as? [String: Any],
                  let type = event["type"] as? String else { throw Failure.invalid }
            if index == 0 {
                guard type == "session", let id = event["sessionId"] as? String, id.hasPrefix("session-"),
                      UUID(uuidString: String(id.dropFirst(8))) != nil else { throw Failure.invalid }
                session = id
            } else if type == "final" {
                guard index == lines.count - 1, event["sessionId"] as? String == session,
                      (event["reason"] as? [String: Any])?["kind"] as? String == "completed",
                      let text = event["text"] as? String, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                      text.utf8.count <= 96 * 1024, !text.contains("\0") else { throw Failure.invalid }
                answer = text
            } else if !["thinking", "text", "status"].contains(type) {
                throw Failure.invalid // Includes all tool, error and unknown events.
            }
        }
        guard let answer else { throw Failure.invalid }
        return AIProviderAnswer(text: answer, model: modelID)
    }

    static func makeDirectory() throws -> URL {
        var path = Array(FileManager.default.temporaryDirectory.appendingPathComponent("mac-helper-dsh-XXXXXX").path.utf8CString)
        guard let result = mkdtemp(&path) else { throw Failure.unavailable }
        return URL(fileURLWithPath: String(cString: result), isDirectory: true)
    }

    /// Poll pipes with a hard byte/deadline budget on a detached task. Only the
    /// signed launcher's exec-replaced child receives a signal; never target a group.
    static func run(_ command: URL, arguments: [String], input: Data, directory: URL, environment: [String: String],
                    deadline: ContinuousClock.Instant, cancellation: HarnessCancellation) throws -> Data {
        try cancellation.check()
        let process = Process()
        process.executableURL = command; process.arguments = arguments
        process.currentDirectoryURL = directory; process.environment = environment
        let stdin = Pipe(), stdout = Pipe()
        process.standardInput = stdin; process.standardOutput = stdout; process.standardError = FileHandle.nullDevice
        let inHandle = stdin.fileHandleForWriting, outHandle = stdout.fileHandleForReading
        let writer = inHandle.fileDescriptor, reader = outHandle.fileDescriptor
        guard fcntl(writer, F_SETNOSIGPIPE, 1) == 0, fcntl(writer, F_SETFL, O_NONBLOCK) == 0,
              fcntl(reader, F_SETFL, O_NONBLOCK) == 0 else { throw Failure.unavailable }
        do { try process.run() } catch { throw Failure.unavailable }
        defer {
            if process.isRunning { kill(process.processIdentifier, SIGKILL) }
            process.waitUntilExit()
            try? inHandle.close(); try? outHandle.close()
        }
        var closed = false, eof = false, offset = 0
        var bytes = [UInt8](repeating: 0, count: 16384), output = Data()
        while true {
            try cancellation.check()
            guard ContinuousClock().now < deadline else { throw Failure.timeout }
            if !closed, offset == input.count { try? inHandle.close(); closed = true }
            var fds = [pollfd(fd: eof ? -1 : reader, events: Int16(POLLIN), revents: 0),
                       pollfd(fd: closed ? -1 : writer, events: Int16(POLLOUT), revents: 0)]
            let ready = poll(&fds, 2, 25)
            if ready < 0 { if errno == EINTR { continue }; throw Failure.unavailable }
            if fds[0].revents != 0 {
                let n = read(reader, &bytes, bytes.count)
                if n > 0 {
                    guard output.count + n <= 512 * 1024 else { throw Failure.limit }
                    output.append(contentsOf: bytes.prefix(n))
                } else if n == 0 { eof = true }
                else if errno != EAGAIN && errno != EINTR { throw Failure.unavailable }
            }
            if !closed, fds[1].revents != 0 {
                let n = input.withUnsafeBytes { write(writer, $0.baseAddress!.advanced(by: offset), min(16384, $0.count - offset)) }
                if n > 0 { offset += n }
                else if errno != EAGAIN && errno != EINTR { throw Failure.unavailable }
            }
            if eof && !process.isRunning { break }
        }
        guard process.terminationStatus == 0 else { throw Failure.unavailable }
        return output
    }
}

final class HarnessCancellation: @unchecked Sendable {
    private let lock = NSLock()
    private var cancelled = false
    func cancel() { lock.withLock { cancelled = true } }
    func check() throws { if lock.withLock({ cancelled }) { throw LocalGPTError.cancelled } }
}
