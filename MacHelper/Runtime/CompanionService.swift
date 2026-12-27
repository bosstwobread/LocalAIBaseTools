import Darwin
import Foundation
import Network

/// Per-user IPC for approved browser companions. Payloads belong to the source
/// command, while the service owns authentication scope, framing and cancellation.
@MainActor
public final class CompanionService {
    public struct Route: Hashable, Sendable {
        public let extensionID: String
        public let companionID: String
        public let browser: SourceCompanionBrowser

        public init(extensionID: String, companionID: String, browser: SourceCompanionBrowser = .chrome) {
            self.extensionID = extensionID
            self.companionID = companionID
            self.browser = browser
        }
    }

    public enum Failure: String, Error {
        case invalid, unavailable, busy, failed
    }

    public struct RemovalReport: Sendable {
        /// Profiles that accepted removal and received the host's confirmation.
        public var requested = 0
        /// Missing, declined or unresponsive connections, including a route with no listener.
        public var unreachable = 0
    }

    public typealias Authorize = @MainActor (Route, String, String?) -> Bool
    public typealias Invoke = @MainActor (Route, String, String, String) async throws -> String

    public nonisolated static let maximumFrameBytes = 128 * 1024
    public nonisolated static let maximumPayloadBytes = HostLimits.companionBytes
    private static let maximumHandshakes = 8
    private static let maximumStatusWatchers = 16
    private static let maximumRemovalWatchers = 16
    private static let maximumInvocationSockets = 8
    private static let maximumActiveInvocations = 4
    private let directory: URL?
    private let authorize: Authorize
    private let invoke: Invoke
    private let queue = DispatchQueue(label: "com.localaibasetools.companion")
    private var routes: [Route: String?] = [:]
    private var listener: NWListener?
    private var endpoint: Endpoint?
    private var connections: [UUID: Connection] = [:]
    private var activeInvocations: [String: UUID] = [:]
    private var safariStatusDeadlines: [Route: Task<Void, Never>] = [:]
    public var onConnectivityChange: (() -> Void)?

    private enum Request {
        case watch(Route)
        case watchRemoval(Route)
        case invoke(Route, command: String, payload: String)

        init(_ data: Data) throws {
            guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let type = object["type"] as? String, let extensionID = object["extension"] as? String,
                  extensionID.rangeOfCharacter(from: .controlCharacters) == nil,
                  (try? SourcePackageRules.validateIdentifier(extensionID)) != nil,
                  let companionID = object["companion"] as? String else { throw Failure.invalid }
            var keys = Set(object.keys)
            // Version 1 requests from the original Chrome bridge omitted the browser.
            let browser: SourceCompanionBrowser
            if keys.remove("browser") != nil {
                guard let name = object["browser"] as? String, let declared = SourceCompanionBrowser(rawValue: name) else {
                    throw Failure.invalid
                }
                browser = declared
            } else { browser = .chrome }
            guard browser.acceptsIdentifier(companionID) else { throw Failure.invalid }
            let route = Route(extensionID: extensionID, companionID: companionID, browser: browser)
            switch type {
            case "watchStatus" where keys == ["type", "extension", "companion"]:
                self = .watch(route)
            case "watchRemoval" where browser != .safari && object["browser"] != nil && keys == ["type", "extension", "companion"]:
                self = .watchRemoval(route)
            case "invoke" where keys == ["type", "extension", "companion", "command", "payload"]:
                guard let command = object["command"] as? String, command.utf8.count <= 48,
                      command.range(of: #"\A[a-z][a-z0-9-]{0,47}\z"#, options: .regularExpression) != nil,
                      let payload = object["payload"] as? String,
                      payload.utf8.count <= CompanionService.maximumPayloadBytes else { throw Failure.invalid }
                self = .invoke(route, command: command, payload: payload)
            default:
                throw Failure.invalid
            }
        }
    }

    private struct Reply: Encodable {
        let ok: Bool
        var payload: String? = nil
        var error: String? = nil
    }

    private struct Status: Encodable {
        let type = "status"
        let enabled: Bool
    }

    private final class Connection {
        enum Role: Equatable {
            case handshake
            case watcher(Route)
            case removalWatcher(Route)
            case invocation(Route, generation: String, command: String)
        }

        let network: NWConnection
        var role: Role = .handshake
        var deadline: Task<Void, Never>?
        var invocation: Task<Void, Never>?
        var lastStatus: Bool?
        var deliveredStatus = false
        var writingStatus = false
        var pendingStatus: Bool?
        var removal: PendingRemoval?

        init(_ network: NWConnection) { self.network = network }
    }

    private struct PendingRemoval {
        enum Stage { case offered, accepted, dispatched }
        let requestID: String
        let result: CheckedContinuation<Bool, Never>
        let whileEligible: @MainActor (Route) -> Bool
        var stage = Stage.offered
    }

    private struct Endpoint {
        let pointer: URL
        let socket: URL
        let lock: Int32
    }

    public init(directory: URL? = nil, authorize: @escaping Authorize, invoke: @escaping Invoke) {
        self.directory = directory
        self.authorize = authorize
        self.invoke = invoke
    }

    public func isConnected(_ route: Route) -> Bool {
        safariStatusDeadlines[route] != nil ||
            connections.values.contains { $0.role == .watcher(route) && $0.deliveredStatus }
    }

    /// Called only by confirmed host removal. Each cooperating profile owns a
    /// separate connection. The browser's API may tear down its context before
    /// it can report completion. An accepted request and a delivered confirmation
    /// followed by disconnect are reported as requested.
    public func requestSelfUninstall(for targets: Set<Route>, whileEligible: @escaping @MainActor (Route) -> Bool = { _ in true }) async -> [Route: RemovalReport] {
        var reports: [Route: RemovalReport] = [:]
        await withTaskGroup(of: (Route, Bool).self) { group in
            for route in targets {
                reports[route] = RemovalReport()
                let listeners = connections.filter { $0.value.role == .removalWatcher(route) }
                guard !listeners.isEmpty else {
                    reports[route]?.unreachable = 1
                    continue
                }
                for id in listeners.keys {
                    group.addTask { @MainActor in (route, await self.requestRemoval(id, route: route, whileEligible: whileEligible)) }
                }
            }
            for await (route, requested) in group {
                if requested { reports[route]?.requested += 1 }
                else { reports[route]?.unreachable += 1 }
            }
        }
        return reports
    }

    private func hasExclusiveRemovalRoute(_ route: Route) -> Bool {
        route.browser != .safari && routes.keys.contains(route) &&
            !routes.keys.contains { $0 != route && $0.browser == route.browser && $0.companionID == route.companionID }
    }

    private func requestRemoval(_ id: UUID, route: Route, whileEligible: @escaping @MainActor (Route) -> Bool) async -> Bool {
        guard !Task.isCancelled, let connection = connections[id], connection.role == .removalWatcher(route),
              connection.removal == nil, hasExclusiveRemovalRoute(route), whileEligible(route)
        else { return false }
        let requestID = UUID().uuidString.lowercased()
        guard let frame = Self.frame(["type": "uninstallSelf", "requestID": requestID]) else { return false }
        return await withCheckedContinuation { result in
            connection.removal = PendingRemoval(requestID: requestID, result: result, whileEligible: whileEligible)
            setDeadline(id, seconds: 2)
            connection.network.send(content: frame, completion: .contentProcessed { [weak self] error in
                if error != nil { Task { @MainActor in self?.close(id) } }
            })
        }
    }

    /// Keep a key with a nil generation to publish disabled status for an installed
    /// grant. Removing a key revokes it. Replacing a generation cancels its work.
    public func setRoutes(_ next: [Route: String?]) {
        routes = next
        for route in Array(safariStatusDeadlines.keys) where next.index(forKey: route) == nil {
            safariStatusDeadlines.removeValue(forKey: route)?.cancel()
            if !isConnected(route) { onConnectivityChange?() }
        }
        guard !next.isEmpty else { stopListener(); return }
        for id in Array(connections.keys) {
            guard let connection = connections[id] else { continue }
            switch connection.role {
            case .handshake:
                break
            case .watcher(let route):
                guard routes.index(forKey: route) != nil else { close(id); continue }
                updateStatus(id, for: route)
            case .removalWatcher(let route):
                if !routes.keys.contains(route) { close(id) }
            case .invocation(let route, let generation, let command):
                if !isAuthorized(route, generation: generation, command: command) { close(id) }
            }
        }
        if listener == nil {
            do { try startListener() }
            catch { stopListener() }
        }
    }

    private func isAuthorized(_ route: Route, generation: String, command: String?) -> Bool {
        (routes[route] ?? nil) == generation && authorize(route, generation, command)
    }

    private static func defaultDirectory() throws -> URL {
        let length = confstr(_CS_DARWIN_USER_TEMP_DIR, nil, 0)
        guard length > 1 else { throw Failure.unavailable }
        var path = [CChar](repeating: 0, count: length)
        guard confstr(_CS_DARWIN_USER_TEMP_DIR, &path, length) == length,
              let directory = path.withUnsafeBufferPointer({ String(validatingCString: $0.baseAddress!) }) else {
            throw Failure.unavailable
        }
        return URL(fileURLWithPath: directory, isDirectory: true).appendingPathComponent("mh-companion", isDirectory: true)
    }

    private func startListener() throws {
        let directory = try directory ?? Self.defaultDirectory()
        var info = stat()
        guard mkdir(directory.path, 0o700) == 0 || errno == EEXIST,
              lstat(directory.path, &info) == 0, info.st_uid == geteuid(),
              info.st_mode & (S_IFMT | 0o777) == S_IFDIR | 0o700 else { throw Failure.unavailable }
        let name = UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased() + ".sock"
        let socket = directory.appendingPathComponent(name)
        guard socket.path.utf8.count < MemoryLayout.size(ofValue: sockaddr_un().sun_path) else { throw Failure.unavailable }
        let descriptor = open(directory.appendingPathComponent("lock").path, O_RDWR | O_CREAT | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard descriptor >= 0 else { throw Failure.unavailable }
        guard fstat(descriptor, &info) == 0, info.st_uid == geteuid(),
              info.st_mode & (S_IFMT | 0o777) == S_IFREG | 0o600,
              flock(descriptor, LOCK_EX | LOCK_NB) == 0 else {
            Darwin.close(descriptor)
            throw Failure.unavailable
        }
        let pointer = directory.appendingPathComponent("endpoint")
        endpoint = Endpoint(pointer: pointer, socket: socket, lock: descriptor)
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .unix(path: socket.path)
        let candidate = try NWListener(using: parameters)
        listener = candidate
        candidate.stateUpdateHandler = { [weak self, weak candidate] state in
            Task { @MainActor in
                guard let self, let candidate, self.listener === candidate else { return }
                switch state {
                case .ready:
                    do { try Data(name.utf8).write(to: pointer, options: .atomic) }
                    catch { self.stopListener() }
                case .failed, .cancelled:
                    self.stopListener()
                default:
                    break
                }
            }
        }
        candidate.newConnectionHandler = { [weak self, weak candidate] connection in
            Task { @MainActor in
                guard let self, let candidate, self.listener === candidate,
                      self.connections.values.filter({ $0.role == .handshake }).count < Self.maximumHandshakes else {
                    connection.cancel(); return
                }
                self.accept(connection)
            }
        }
        candidate.start(queue: queue)
    }

    private func stopListener() {
        listener?.cancel()
        listener = nil
        for id in Array(connections.keys) { close(id) }
        if let endpoint {
            unlink(endpoint.pointer.path)
            unlink(endpoint.socket.path)
            Darwin.close(endpoint.lock)
            self.endpoint = nil
        }
    }

    private func accept(_ network: NWConnection) {
        let id = UUID()
        connections[id] = Connection(network)
        setDeadline(id, seconds: 3)
        network.start(queue: queue)
        network.receive(minimumIncompleteLength: 4, maximumLength: 4) { [weak self] data, _, ended, error in
            Task { @MainActor in
                guard let self, !ended, error == nil, let data, data.count == 4 else { self?.close(id); return }
                let length = Int(data.withUnsafeBytes { $0.loadUnaligned(as: UInt32.self) }.littleEndian)
                guard (1...Self.maximumFrameBytes).contains(length) else { self.reply(id, error: .invalid); return }
                self.receiveBody(id, length: length)
            }
        }
    }

    private func receiveBody(_ id: UUID, length: Int) {
        guard let network = connections[id]?.network else { return }
        network.receive(minimumIncompleteLength: length, maximumLength: length) { [weak self] data, _, ended, error in
            Task { @MainActor in
                guard let self, !ended, error == nil else { self?.close(id); return }
                guard let data, data.count == length, let request = try? Request(data) else {
                    self.reply(id, error: .invalid); return
                }
                switch request {
                case .watch(let route):
                    self.subscribe(id, to: route)
                case .watchRemoval(let route):
                    self.subscribeToRemoval(id, route: route)
                case .invoke(let route, let command, let payload):
                    self.startInvocation(id, route: route, command: command, payload: payload)
                }
            }
        }
    }

    private func subscribeToRemoval(_ id: UUID, route: Route) {
        guard let connection = connections[id] else { return }
        guard routes.keys.contains(route) else { reply(id, error: .unavailable); return }
        let count = connections.values.filter {
            if case .removalWatcher = $0.role { return true }
            return false
        }.count
        guard count < Self.maximumRemovalWatchers else { reply(id, error: .busy); return }
        guard let ready = Self.frame(["type": "removalReady"]) else { close(id); return }
        connection.role = .removalWatcher(route)
        connection.network.send(content: ready, completion: .contentProcessed { [weak self] error in
            Task { @MainActor in
                guard let self, let connection = self.connections[id] else { return }
                guard error == nil else { self.close(id); return }
                // A confirmed removal can already be queued behind the ready frame.
                if connection.removal == nil { connection.deadline?.cancel() }
            }
        })
        receiveRemovalResult(id)
    }

    private func receiveRemovalResult(_ id: UUID) {
        guard let connection = connections[id] else { return }
        connection.network.receive(minimumIncompleteLength: 4, maximumLength: 4) { [weak self] header, _, ended, error in
            Task { @MainActor in
                guard let self, let connection = self.connections[id] else { return }
                guard error == nil, let header, header.count == 4, let pending = connection.removal else {
                    self.close(id, removalDelivered: ended && error == nil && (header?.isEmpty ?? true))
                    return
                }
                let length = Int(header.withUnsafeBytes { $0.loadUnaligned(as: UInt32.self) }.littleEndian)
                guard (1...256).contains(length) else { self.close(id); return }
                connection.network.receive(minimumIncompleteLength: length, maximumLength: length) { [weak self] body, _, ended, error in
                    Task { @MainActor in
                        guard let self, let connection = self.connections[id], error == nil,
                              let body, body.count == length, let reply = try? JSONDecoder().decode([String: String].self, from: body),
                              reply["requestID"] == pending.requestID
                        else { self?.close(id); return }
                        if reply.count == 3, reply["type"] == "uninstallResult", reply["status"] == "accepted",
                           pending.stage == .offered, !ended, case .removalWatcher(let route) = connection.role,
                           self.hasExclusiveRemovalRoute(route), pending.whileEligible(route),
                           let commit = Self.frame(["type": "confirmUninstallSelf", "requestID": pending.requestID]) {
                            connection.removal?.stage = .accepted
                            connection.network.send(content: commit, completion: .contentProcessed { [weak self] error in
                                if error != nil { Task { @MainActor in self?.close(id) } }
                            })
                        } else if reply.count == 2, reply["type"] == "uninstallDispatched", pending.stage == .accepted {
                            // Only the native bridge emits this receipt, after writing the commit to browser stdout.
                            connection.removal?.stage = .dispatched
                        } else {
                            // Explicit failure, replay, or a mismatched phase needs manual removal.
                            self.close(id)
                            return
                        }
                        if ended { self.close(id, removalDelivered: true) }
                        else { self.receiveRemovalResult(id) }
                    }
                }
            }
        }
    }

    private func subscribe(_ id: UUID, to route: Route) {
        guard let connection = connections[id] else { return }
        guard routes.index(forKey: route) != nil else { reply(id, error: .unavailable); return }
        let watchers = connections.values.filter { connection in
            if case .watcher = connection.role { return true }
            return false
        }
        guard watchers.count < Self.maximumStatusWatchers else { reply(id, error: .busy); return }
        connection.role = .watcher(route)
        monitorDisconnect(connection, id: id)
        updateStatus(id, for: route)
    }

    private func updateStatus(_ id: UUID, for route: Route) {
        guard let connection = connections[id] else { return }
        let enabled = (routes[route] ?? nil).map { authorize(route, $0, nil) } ?? false
        guard connection.lastStatus != enabled else { return }
        connection.lastStatus = enabled
        writeStatus(enabled, id: id)
    }

    private func writeStatus(_ enabled: Bool, id: UUID) {
        guard let connection = connections[id] else { return }
        if connection.writingStatus {
            // Keep one pending change. A stalled reader reconnects for a fresh status.
            if connection.pendingStatus != nil { close(id) }
            else { connection.pendingStatus = enabled }
            return
        }
        guard let frame = Self.frame(Status(enabled: enabled)) else { close(id); return }
        connection.writingStatus = true
        setDeadline(id, seconds: 2)
        connection.network.send(content: frame, completion: .contentProcessed { [weak self] error in
            Task { @MainActor in
                guard let self, let connection = self.connections[id] else { return }
                guard error == nil else { self.close(id); return }
                connection.deadline?.cancel()
                connection.deadline = nil
                connection.writingStatus = false
                if !connection.deliveredStatus, case .watcher(let route) = connection.role {
                    let wasConnected = self.isConnected(route)
                    connection.deliveredStatus = true
                    if route.browser == .safari { self.rememberSafariStatus(route) }
                    if !wasConnected { self.onConnectivityChange?() }
                }
                if let pending = connection.pendingStatus {
                    connection.pendingStatus = nil
                    self.writeStatus(pending, id: id)
                }
            }
        })
    }

    private func rememberSafariStatus(_ route: Route) {
        // Safari's native extension completes a short message, then polls again while in use.
        safariStatusDeadlines[route]?.cancel()
        safariStatusDeadlines[route] = Task { [weak self] in
            do {
                try await Task.sleep(for: .seconds(12))
                try Task.checkCancellation()
            } catch { return }
            guard let self else { return }
            self.safariStatusDeadlines.removeValue(forKey: route)
            if !self.isConnected(route) { self.onConnectivityChange?() }
        }
    }

    private func monitorDisconnect(_ connection: Connection, id: UUID) {
        connection.network.receive(minimumIncompleteLength: 1, maximumLength: 1) { [weak self] _, _, _, _ in
            // Either peer EOF or input after the initial frame ends the request.
            Task { @MainActor in self?.close(id) }
        }
    }

    private func startInvocation(_ id: UUID, route: Route, command: String, payload: String) {
        guard let connection = connections[id] else { return }
        guard let generation = routes[route] ?? nil, isAuthorized(route, generation: generation, command: command) else {
            reply(id, error: .unavailable); return
        }
        let invocations = connections.values.filter { connection in
            if case .invocation = connection.role { return true }
            return false
        }
        guard activeInvocations[route.extensionID] == nil, activeInvocations.count < Self.maximumActiveInvocations,
              invocations.count < Self.maximumInvocationSockets else { reply(id, error: .busy); return }
        connection.role = .invocation(route, generation: generation, command: command)
        activeInvocations[route.extensionID] = id
        setDeadline(id, seconds: 55)
        monitorDisconnect(connection, id: id)
        connection.invocation = Task { [weak self] in
            guard let self else { return }
            defer { self.activeInvocations.removeValue(forKey: route.extensionID) }
            do {
                try Task.checkCancellation()
                guard self.isAuthorized(route, generation: generation, command: command) else { self.close(id); return }
                let result = try await self.invoke(route, generation, command, payload)
                try Task.checkCancellation()
                guard self.isAuthorized(route, generation: generation, command: command) else { self.close(id); return }
                self.reply(id, payload: result)
            } catch {
                guard !Task.isCancelled else { return }
                guard self.isAuthorized(route, generation: generation, command: command) else { self.close(id); return }
                self.reply(id, error: (error as? Failure) ?? .failed)
            }
        }
    }

    private func setDeadline(_ id: UUID, seconds: UInt64) {
        connections[id]?.deadline?.cancel()
        connections[id]?.deadline = Task { [weak self] in
            do { try await Task.sleep(nanoseconds: seconds * 1_000_000_000) }
            catch { return }
            self?.close(id)
        }
    }

    private func reply(_ id: UUID, payload: String? = nil, error: Failure? = nil) {
        guard let connection = connections[id] else { return }
        let response = Reply(ok: payload != nil, payload: payload, error: error?.rawValue)
        let frame = payload.map { $0.utf8.count > Self.maximumPayloadBytes } == true ? nil : Self.frame(response)
        guard let frame = frame ?? Self.frame(Reply(ok: false, error: Failure.failed.rawValue)) else { close(id); return }
        setDeadline(id, seconds: 2)
        connection.network.send(content: frame, completion: .contentProcessed { [weak self] _ in
            Task { @MainActor in self?.close(id) }
        })
    }

    private static func frame(_ response: some Encodable) -> Data? {
        guard let data = try? JSONEncoder().encode(response), data.count <= maximumFrameBytes else { return nil }
        var length = UInt32(data.count).littleEndian
        var frame = withUnsafeBytes(of: &length) { Data($0) }
        frame.append(data)
        return frame
    }

    private func close(_ id: UUID, removalDelivered: Bool = false) {
        guard let connection = connections.removeValue(forKey: id) else { return }
        connection.deadline?.cancel()
        connection.invocation?.cancel()
        connection.network.cancel()
        if let removal = connection.removal {
            removal.result.resume(returning: removalDelivered && removal.stage == .dispatched)
        }
        if connection.deliveredStatus, case .watcher(let route) = connection.role, !isConnected(route) {
            onConnectivityChange?()
        }
    }
}
