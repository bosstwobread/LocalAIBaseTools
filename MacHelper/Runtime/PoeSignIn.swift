import CryptoKit
import Foundation
import Network
import Security

/// Poe grants a per-user API key with an authorization code and PKCE. Only the
/// public client ID is installation configuration. The verifier, code and state
/// belong to one sign-in and are never written to disk.
public enum PoeSignIn {
    @MainActor
    public static func connect(clientID: String, openBrowser: @escaping @MainActor (URL) -> Bool) async throws -> String {
        try await connect(clientID: clientID, protocols: nil, openBrowser: openBrowser)
    }

    @MainActor
    static func connect(clientID: String, protocols: [AnyClass]?, timeout: Duration = .seconds(300),
                        openBrowser: @escaping @MainActor (URL) -> Bool) async throws -> String {
        guard !clientID.isEmpty, clientID.utf8.count <= 256,
              clientID.utf8.allSatisfy({ (33...126).contains($0) }) else { throw PoeSignInError.incomplete }
        let verifier = try nonce()
        let state = try nonce()
        let challenge = base64URL(Data(SHA256.hash(data: Data(verifier.utf8))))
        let callback = PoeCallback()
        let grant = try await callback.wait(state: state, deadline: timeout) { redirect in
            var url = URLComponents(string: "https://poe.com/oauth/authorize")!
            url.queryItems = [
                URLQueryItem(name: "client_id", value: clientID), URLQueryItem(name: "redirect_uri", value: redirect),
                URLQueryItem(name: "response_type", value: "code"), URLQueryItem(name: "scope", value: "apikey:create"),
                URLQueryItem(name: "code_challenge", value: challenge), URLQueryItem(name: "code_challenge_method", value: "S256"),
                URLQueryItem(name: "state", value: state)
            ]
            url.percentEncodedQuery = url.percentEncodedQuery?.replacingOccurrences(of: "+", with: "%2B")
            guard let destination = url.url, openBrowser(destination) else { throw PoeSignInError.incomplete }
        }
        try Task.checkCancellation()
        return try await exchange(grant: grant, clientID: clientID, verifier: verifier, protocols: protocols)
    }

    private static func base64URL(_ data: Data) -> String {
        data.base64EncodedString().replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
    }

    private static func nonce() throws -> String {
        var bytes = [UInt8](repeating: 0, count: 32)
        guard SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes) == errSecSuccess else {
            throw PoeSignInError.incomplete
        }
        return base64URL(Data(bytes))
    }

    private static func exchange(grant: PoeGrant, clientID: String, verifier: String, protocols: [AnyClass]?) async throws -> String {
        let configuration = URLSessionConfiguration.ephemeral
        if let protocols { configuration.protocolClasses = protocols }
        configuration.httpCookieStorage = nil
        configuration.httpShouldSetCookies = false
        configuration.urlCredentialStorage = nil
        configuration.urlCache = nil
        configuration.timeoutIntervalForResource = 30
        let session = URLSession(configuration: configuration, delegate: CloudSessionDelegate(), delegateQueue: nil)
        defer { session.invalidateAndCancel() }

        let endpoint = URL(string: "https://api.poe.com/token")!
        var request = URLRequest(url: endpoint)
        request.httpMethod = "POST"
        request.httpShouldHandleCookies = false
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        let fields = [("grant_type", "authorization_code"), ("client_id", clientID), ("code", grant.code),
                      ("redirect_uri", grant.redirect), ("code_verifier", verifier)]
        let allowed = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~")
        request.httpBody = Data(fields.map { key, value in
            key + "=" + (value.addingPercentEncoding(withAllowedCharacters: allowed) ?? "")
        }.joined(separator: "&").utf8)

        let (bytes, response) = try await session.bytes(for: request)
        defer { bytes.task.cancel() }
        guard let http = response as? HTTPURLResponse, http.url == endpoint, http.statusCode == 200,
              http.expectedContentLength <= 16384 else { throw PoeSignInError.incomplete }
        let body = try await withTaskCancellationHandler {
            var body = Data()
            for try await byte in bytes {
                try Task.checkCancellation()
                guard body.count < 16384 else { throw PoeSignInError.incomplete }
                body.append(byte)
            }
            return body
        } onCancel: { bytes.task.cancel() }
        struct Response: Decodable {
            let api_key: String
            let api_key_expires_in: Int?
            let error: String?
        }
        guard let result = try? JSONDecoder().decode(Response.self, from: body),
              result.error == nil, (result.api_key_expires_in ?? 1) > 0,
              CloudProviderKeychain.validKey(result.api_key) else { throw PoeSignInError.incomplete }
        try Task.checkCancellation()
        return result.api_key
    }
}

enum PoeSignInError: LocalizedError {
    case incomplete
    var errorDescription: String? { L("Poe sign-in did not finish. Try again.") }
}

private struct PoeGrant {
    let code: String
    let redirect: String
}

/// A temporary loopback listener for one browser callback. The hard-coded
/// path and exact Host, state and PKCE bind it to that sign-in. It is separate
/// from the marketplace discovery service and has no other commands.
@MainActor
private final class PoeCallback {
    private let queue = DispatchQueue(label: "com.localaibasetools.poe-sign-in")
    private var listener: NWListener?
    private var waiter: CheckedContinuation<PoeGrant, Error>?
    private var timeout: Task<Void, Never>?
    private var connections: [UUID: Request] = [:]

    private final class Request {
        let network: NWConnection
        var decoder = MarketplaceHTTPRequestDecoder(allowsQuery: true)
        var timeout: Task<Void, Never>?
        init(_ network: NWConnection) { self.network = network }
    }

    func wait(state: String, deadline: Duration, onReady: @escaping @MainActor (String) throws -> Void) async throws -> PoeGrant {
        // Binding to the loopback interface admits both localhost address
        // families on the same ephemeral port. Endpoint reuse stays disabled.
        let parameters = NWParameters.tcp
        parameters.requiredInterfaceType = .loopback
        let candidate = try NWListener(using: parameters)
        listener = candidate
        var didOpen = false
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                waiter = continuation
                guard !Task.isCancelled else { finish(.failure(CancellationError())); return }
                candidate.stateUpdateHandler = { [weak self] update in
                    Task { @MainActor in
                        guard let self, let listener = self.listener else { return }
                        switch update {
                        case .ready:
                            guard !didOpen else { return }
                            guard let port = listener.port else { self.finish(.failure(PoeSignInError.incomplete)); return }
                            didOpen = true
                            do { try onReady(Self.redirect(port)) }
                            catch { self.finish(.failure(error)) }
                        case .failed: self.finish(.failure(PoeSignInError.incomplete))
                        default: break
                        }
                    }
                }
                candidate.newConnectionHandler = { [weak self] network in
                    Task { @MainActor in
                        guard let self, self.waiter != nil, self.connections.count < 8,
                              Self.isLoopback(network.endpoint) else { network.cancel(); return }
                        self.accept(network, state: state)
                    }
                }
                timeout = Task { @MainActor [weak self] in
                    do { try await Task.sleep(for: deadline) } catch { return }
                    self?.finish(.failure(CloudTextError.timeout))
                }
                candidate.start(queue: queue)
            }
        } onCancel: {
            Task { @MainActor in self.finish(.failure(CancellationError())) }
        }
    }

    private static func isLoopback(_ peer: NWEndpoint) -> Bool {
        guard case .hostPort(let host, _) = peer else { return false }
        switch host {
        case .ipv4(let ip): return ip.rawValue == IPv4Address.loopback.rawValue
        case .ipv6(let ip): return ip.rawValue == IPv6Address.loopback.rawValue
        default: return false
        }
    }

    private static func redirect(_ port: NWEndpoint.Port) -> String { "http://localhost:\(port.rawValue)/poe/callback" }

    private func accept(_ network: NWConnection, state: String) {
        let id = UUID()
        let request = Request(network)
        connections[id] = request
        request.timeout = Task { @MainActor [weak self] in
            do { try await Task.sleep(for: .seconds(5)) } catch { return }
            self?.close(id)
        }
        network.start(queue: queue)
        receive(id, state: state)
    }

    private func receive(_ id: UUID, state: String) {
        guard let connection = connections[id] else { return }
        connection.network.receive(minimumIncompleteLength: 1, maximumLength: 8192) { [weak self] data, _, end, error in
            Task { @MainActor in
                guard let self, let connection = self.connections[id] else { return }
                do {
                    if let data, let request = try connection.decoder.append(data) {
                        self.handle(request, id: id, state: state)
                    } else if end || error != nil { self.close(id) }
                    else { self.receive(id, state: state) }
                } catch { self.close(id) }
            }
        }
    }

    private func handle(_ request: MarketplaceHTTPRequest, id: UUID, state: String) {
        guard let port = listener?.port, request.method == "GET",
              request.headers["host"] == "localhost:\(port.rawValue)",
              let query = URLComponents(string: request.path), query.scheme == nil, query.host == nil,
              query.percentEncodedPath == "/poe/callback", let items = query.queryItems,
              items.filter({ $0.name == "state" }).map(\.value) == [state] else {
            close(id); return
        }
        let codes = items.filter { $0.name == "code" }
        let errors = items.filter { $0.name == "error" }
        guard let request = connections.removeValue(forKey: id) else { return }
        request.timeout?.cancel()
        let data = Data(L("Return to MacHelper to finish connecting.").utf8)
        let headers = "HTTP/1.1 200 OK\r\nContent-Type: text/plain; charset=utf-8\r\nCache-Control: no-store\r\nReferrer-Policy: no-referrer\r\nContent-Security-Policy: default-src 'none'\r\nContent-Length: \(data.count)\r\nConnection: close\r\n\r\n"
        let network = request.network
        network.send(content: Data(headers.utf8) + data, completion: .contentProcessed { _ in network.cancel() })
        if errors.isEmpty, codes.count == 1, let code = codes[0].value, !code.isEmpty,
           code.utf8.count <= 4096, code.utf8.allSatisfy({ (33...126).contains($0) }) {
            finish(.success(PoeGrant(code: code, redirect: Self.redirect(port))))
        } else { finish(.failure(PoeSignInError.incomplete)) }
    }

    private func close(_ id: UUID) {
        guard let request = connections.removeValue(forKey: id) else { return }
        request.timeout?.cancel()
        request.network.cancel()
    }

    private func finish(_ result: Result<PoeGrant, Error>) {
        listener?.cancel(); listener = nil
        timeout?.cancel(); timeout = nil
        for id in Array(connections.keys) { close(id) }
        let continuation = waiter
        waiter = nil
        continuation?.resume(with: result)
    }
}
