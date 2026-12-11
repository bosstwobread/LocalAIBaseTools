import CryptoKit
import Foundation
import XCTest
@testable import MacHelper

@MainActor
final class PoeSignInTests: XCTestCase {
    private func parameters(_ url: URL) -> [String: String] {
        Dictionary(uniqueKeysWithValues: (URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? [])
            .map { ($0.name, $0.value ?? "") })
    }

    /// Emulate the browser redirect to the real ephemeral listener. No vendor
    /// or Keychain is contacted; only the token exchange uses URLProtocol.
    private func redirect(_ address: String, _ items: [URLQueryItem]) async throws -> HTTPURLResponse {
        var callback = try XCTUnwrap(URLComponents(string: address))
        callback.queryItems = items
        let session = URLSession(configuration: .ephemeral)
        defer { session.invalidateAndCancel() }
        let (_, response) = try await session.data(from: try XCTUnwrap(callback.url))
        return try XCTUnwrap(response as? HTTPURLResponse)
    }

    func testSignInWithPKCEAndExactCallbackReturnsOnlyPoeKey() async throws {
        ProviderURLProtocol.configure { _ in .init(json: ["api_key": "fixture-issued-key", "api_key_expires_in": 3600]) }
        var authorization: [String: String] = [:]
        var browser: Task<Void, Error>?
        let issued = try await PoeSignIn.connect(clientID: "fixture-client", protocols: [ProviderURLProtocol.self]) { url in
            XCTAssertEqual(url.scheme, "https"); XCTAssertEqual(url.host, "poe.com"); XCTAssertEqual(url.path, "/oauth/authorize")
            authorization = self.parameters(url)
            guard let address = authorization["redirect_uri"], let state = authorization["state"] else { return false }
            browser = Task { @MainActor in
                // An unrelated site or previous sign-in cannot consume this callback.
                _ = try? await self.redirect(address, [.init(name: "state", value: "wrong"), .init(name: "code", value: "ignore")])
                let response = try await self.redirect(address, [.init(name: "state", value: state), .init(name: "code", value: "test+code/=")])
                XCTAssertEqual(response.statusCode, 200)
                XCTAssertEqual(response.value(forHTTPHeaderField: "Cache-Control"), "no-store")
            }
            return true
        }
        try await browser?.value
        XCTAssertEqual(issued, "fixture-issued-key")
        XCTAssertEqual(authorization["client_id"], "fixture-client")
        XCTAssertEqual(authorization["response_type"], "code"); XCTAssertEqual(authorization["scope"], "apikey:create")
        XCTAssertEqual(authorization["code_challenge_method"], "S256"); XCTAssertNil(authorization["code_verifier"])
        XCTAssertEqual(authorization["state"]?.count, 43)
        let redirect = try XCTUnwrap(URL(string: try XCTUnwrap(authorization["redirect_uri"])))
        XCTAssertEqual(redirect.host, "localhost"); XCTAssertEqual(redirect.path, "/poe/callback")
        XCTAssertGreaterThan(try XCTUnwrap(redirect.port), 0)
        XCTAssertEqual(ProviderURLProtocol.requests.count, 1)
        let request = try XCTUnwrap(ProviderURLProtocol.requests.first)
        XCTAssertEqual(request.url?.absoluteString, "https://api.poe.com/token")
        XCTAssertEqual(request.httpMethod, "POST"); XCTAssertEqual(request.value(forHTTPHeaderField: "Content-Type"), "application/x-www-form-urlencoded")
        XCTAssertNil(request.value(forHTTPHeaderField: "Cookie"))
        let form = try XCTUnwrap(String(data: try XCTUnwrap(request.httpBody), encoding: .utf8))
        XCTAssertTrue(form.contains("code=test%2Bcode%2F%3D"))
        let body = parameters(try XCTUnwrap(URL(string: "https://example.test/?" + form)))
        XCTAssertEqual(body["grant_type"], "authorization_code"); XCTAssertEqual(body["client_id"], "fixture-client")
        XCTAssertEqual(body["code"], "test+code/="); XCTAssertEqual(body["redirect_uri"], redirect.absoluteString)
        let verifier = try XCTUnwrap(body["code_verifier"])
        XCTAssertEqual(verifier.count, 43); XCTAssertNotEqual(verifier, authorization["state"])
        let digest = Data(SHA256.hash(data: Data(verifier.utf8))).base64EncodedString()
            .replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
        XCTAssertEqual(digest, authorization["code_challenge"])
    }

    func testDenialAndMissingClientIDNeverExchangeOrStoreCredentials() async throws {
        ProviderURLProtocol.configure { _ in XCTFail("unexpected token exchange"); return .init() }
        do {
            _ = try await PoeSignIn.connect(clientID: "", protocols: [ProviderURLProtocol.self]) { _ in
                XCTFail("opening a browser requires a registered client"); return false
            }
            XCTFail("empty client ID")
        } catch { XCTAssertTrue(error is PoeSignInError) }
        do {
            _ = try await PoeSignIn.connect(clientID: "fixture", protocols: [ProviderURLProtocol.self]) { url in
                let query = self.parameters(url)
                guard let address = query["redirect_uri"], let state = query["state"] else { return false }
                Task { _ = try? await self.redirect(address, [.init(name: "state", value: state), .init(name: "error", value: "access_denied")]) }
                return true
            }
            XCTFail("denied")
        } catch { XCTAssertTrue(error is PoeSignInError) }
        XCTAssertTrue(ProviderURLProtocol.requests.isEmpty)
    }

    // curl's family switch guarantees which loopback socket the browser
    // fixture contacts, even when the OS normally prefers the other one.
    private func localHTTP(_ url: URL, ipv6: Bool) async throws -> String {
        guard url.host == "localhost" else { throw PoeSignInError.incomplete }
        return try await Task.detached {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/curl")
            process.arguments = ["-q", "--noproxy", "*", ipv6 ? "--ipv6" : "--ipv4", "--silent",
                                 "--max-time", "2", "--output", "/dev/null", "--write-out", "%{http_code}", url.absoluteString]
            let output = Pipe()
            process.standardOutput = output
            try process.run()
            process.waitUntilExit()
            return String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        }.value
    }

    func testBothLoopbackFamiliesAcceptOneCallbackAndClose() async throws {
        ProviderURLProtocol.configure { _ in .init(json: ["api_key": "fixture-issued-key"]) }
        for ipv6 in [false, true] {
            var callback: URL?
            var browser: Task<String, Error>?
            let key = try await PoeSignIn.connect(clientID: "fixture", protocols: [ProviderURLProtocol.self], timeout: .seconds(5)) { url in
                let parameters = self.parameters(url)
                guard let redirect = parameters["redirect_uri"], let state = parameters["state"],
                      var parts = URLComponents(string: redirect) else { return false }
                parts.queryItems = [.init(name: "state", value: state), .init(name: "code", value: "fixture")]
                guard let target = parts.url else { return false }
                callback = target
                browser = Task { try await self.localHTTP(target, ipv6: ipv6) }
                return true
            }
            let status = try await browser?.value
            XCTAssertEqual(key, "fixture-issued-key"); XCTAssertEqual(status, "200")
            for family in [false, true] {
                let replay = try await localHTTP(try XCTUnwrap(callback), ipv6: family)
                XCTAssertEqual(replay, "000")
            }
        }
        XCTAssertEqual(ProviderURLProtocol.requests.count, 2)
    }

    func testOnlyValidUnexpiredKeysCanLeaveTheExchange() async throws {
        for document: [String: Any] in [
            ["api_key": "fixture-issued-key", "error": "invalid_grant"],
            ["api_key": "fixture-issued-key", "api_key_expires_in": 0],
            ["api_key": "fixture key"], ["api_key": String(repeating: "x", count: 20_000)]
        ] {
            ProviderURLProtocol.configure { _ in .init(json: document) }
            do {
                _ = try await PoeSignIn.connect(clientID: "fixture", protocols: [ProviderURLProtocol.self], timeout: .seconds(5)) { url in
                    let query = self.parameters(url)
                    guard let address = query["redirect_uri"], let state = query["state"] else { return false }
                    Task { _ = try? await self.redirect(address, [.init(name: "state", value: state), .init(name: "code", value: "fixture")]) }
                    return true
                }
                XCTFail("invalid token response")
            } catch { XCTAssertTrue(error is PoeSignInError) }
            XCTAssertEqual(ProviderURLProtocol.requests.count, 1)
        }
    }

    func testCallbackDeadlineRejectsLaterBrowserRequests() async throws {
        ProviderURLProtocol.configure { _ in XCTFail("expired callback"); return .init() }
        var callback: URL?
        do {
            _ = try await PoeSignIn.connect(clientID: "fixture", protocols: [ProviderURLProtocol.self], timeout: .milliseconds(500)) { url in
                callback = self.parameters(url)["redirect_uri"].flatMap(URL.init(string:))
                return true
            }
            XCTFail("deadline")
        } catch { XCTAssertEqual(error as? CloudTextError, .timeout) }
        for family in [false, true] {
            let status = try await localHTTP(try XCTUnwrap(callback), ipv6: family)
            XCTAssertEqual(status, "000")
        }
        XCTAssertTrue(ProviderURLProtocol.requests.isEmpty)
    }

    func testCancellationStopsWaitingAndRedirectedExchangeFails() async throws {
        ProviderURLProtocol.configure { _ in .init(status: 307, redirect: URL(string: "https://example.test/")) }
        let opened = expectation(description: "browser opened")
        let task = Task {
            try await PoeSignIn.connect(clientID: "fixture", protocols: [ProviderURLProtocol.self]) { _ in
                opened.fulfill(); return true
            }
        }
        await fulfillment(of: [opened], timeout: 5)
        task.cancel()
        do { _ = try await task.value; XCTFail("cancelled") } catch { XCTAssertTrue(error is CancellationError) }
        XCTAssertTrue(ProviderURLProtocol.requests.isEmpty)
        do {
            _ = try await PoeSignIn.connect(clientID: "fixture", protocols: [ProviderURLProtocol.self]) { url in
                let query = self.parameters(url)
                guard let address = query["redirect_uri"], let state = query["state"] else { return false }
                Task { _ = try? await self.redirect(address, [.init(name: "state", value: state), .init(name: "code", value: "fixture")]) }
                return true
            }
            XCTFail("redirect")
        } catch { XCTAssertTrue(error is PoeSignInError || error is URLError) }
        XCTAssertEqual(ProviderURLProtocol.requests.map { $0.url?.host }, ["api.poe.com"])
    }
}
