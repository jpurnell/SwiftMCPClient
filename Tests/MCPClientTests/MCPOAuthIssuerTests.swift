import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import Testing
import SwiftOAuthCore
import SwiftOAuthClient
@testable import MCPClient

#if canImport(Security)
// Apple-only for the reason `MCPOAuthHardeningWireTests` gives: the registration request is
// made over `https`, and only where the Security framework is can a test stand a TLS server in
// front of it (`OAuthHTTP.trustedRootsForTesting`).

/// RFC 9207: what `signIn` does with the `iss` an authorization server puts on its redirect.
///
/// `swift-oauth` 1.0.0-rc.1 checks it, from the issuer and the promise that the connection's
/// `ProviderConfiguration` carries. `MCPOAuthSession` builds that configuration again after
/// registration, to substitute the authentication method, and a copy that drops a field
/// disables the check without any error: the flow completes against a redirect that named
/// another server. These tests run the whole `signIn` against a TLS registration endpoint on
/// loopback, deliver the redirect by hand, and watch whether the code reaches the token
/// endpoint.
@Suite("MCP OAuth session — RFC 9207 issuer", .serialized)
struct MCPOAuthIssuerTests {

    /// What a run came to.
    struct Outcome {
        let error: (any Error)?
        let tokenRequests: Int
        let authorizationURL: URL?
    }

    /// Counts the token requests and answers each with a token.
    // Justification: the only mutable state is `count`, and every access to it holds `lock`.
    final class CountingTransport: TokenTransport, @unchecked Sendable {
        private let lock = NSLock()
        private var count = 0

        var requests: Int { lock.withLock { count } }

        func exchange(
            endpoint: URL, parameters: [String: String],
            credentials: ClientCredentials, method: ClientAuthenticationMethod
        ) async throws -> TokenResponse {
            lock.withLock { count += 1 }
            let json = #"{"access_token":"issued","token_type":"Bearer","expires_in":3600,"refresh_token":"refresh"}"#
            return try JSONDecoder().decode(TokenResponse.self, from: Data(json.utf8))
        }

        func revoke(
            endpoint: URL, token: String, credentials: ClientCredentials,
            method: ClientAuthenticationMethod
        ) async throws {}
    }

    /// Runs `signIn` and delivers a redirect built from the authorization URL's own `state`.
    ///
    /// - Parameters:
    ///   - advertisesIss: Whether the server's metadata carries
    ///     `authorization_response_iss_parameter_supported: true`.
    ///   - iss: What the redirect carries as `iss`: `nil` sends none, `.matching` the real
    ///     issuer, `.other` a different one.
    func run(advertisesIss: Bool, iss: Presented) async throws -> Outcome {
        let (authority, leaf) = try TestIdentity.authorityAndLeaf()
        let registry = try await RedirectStubServer.start(
            kind: .streamable,
            postReply: .body(#"{"client_id":"registered","redirect_uris":[]}"#),
            tls: try leaf.serverContext())
        let issuer = "https://127.0.0.1:\(try await registry.port)"
        let transport = CountingTransport()
        let session = MCPOAuthSession(
            setup: MCPOAuthSetup(fetch: Self.metadata(issuer: issuer, advertisesIss: advertisesIss)),
            storage: InMemoryClientStorage(),
            tokenTransport: transport)

        let seen = SeenURL()
        let error: (any Error)? = await OAuthHTTP.$trustedRootsForTesting.withValue([Data(authority.der)]) {
            do {
                _ = try await session.signIn(
                    server: URL(string: "https://mcp.example.com") ?? URL(fileURLWithPath: "/"),
                    clientName: "Test",
                    openURL: { url in Task { await Self.redirect(from: url, iss: iss, issuer: issuer, seen: seen) } })
                return nil
            } catch {
                return error
            }
        }
        await registry.stop()
        return Outcome(error: error, tokenRequests: transport.requests, authorizationURL: await seen.url)
    }

    enum Presented: Sendable { case none, matching, other }

    actor SeenURL {
        private(set) var url: URL?
        func record(_ url: URL) { self.url = url }
    }

    /// What the user's browser does after consent: follow the redirect URI with a code.
    static func redirect(from authorization: URL, iss: Presented, issuer: String, seen: SeenURL) async {
        await seen.record(authorization)
        guard let items = URLComponents(url: authorization, resolvingAgainstBaseURL: false)?.queryItems,
              let state = items.first(where: { $0.name == "state" })?.value,
              let redirect = items.first(where: { $0.name == "redirect_uri" })?.value,
              var components = URLComponents(string: redirect) else {
            Issue.record("the authorization URL carried no state or redirect_uri")
            return
        }
        var query = [URLQueryItem(name: "code", value: "the-code"), URLQueryItem(name: "state", value: state)]
        switch iss {
        case .none: break
        case .matching: query.append(URLQueryItem(name: "iss", value: issuer))
        case .other: query.append(URLQueryItem(name: "iss", value: "https://attacker.example"))
        }
        components.queryItems = query
        // The redirect URI is this client's own loopback listener; refuse to request anything else.
        guard components.host == "127.0.0.1", let callback = components.url else {
            Issue.record("the redirect URI was not on the loopback address")
            return
        }
        // silent: the answer is the "you can close this tab" page; the test reads the outcome from signIn
        _ = try? await URLSession.shared.data(from: callback)
    }

    static func url(_ string: String) -> URL {
        URL(string: string) ?? URL(fileURLWithPath: "/")
    }

    static func metadata(issuer: String, advertisesIss: Bool) -> MCPOAuthSetup.Fetch {
        { requested in
            if requested.path.contains("oauth-protected-resource") {
                return try JSONEncoder().encode(ProtectedResourceMetadata(
                    resource: "https://mcp.example.com",
                    authorizationServers: [issuer],
                    scopesSupported: ["mcp:tools"]))
            }
            if requested.path.contains("oauth-authorization-server") {
                return try JSONEncoder().encode(AuthorizationServerMetadata(
                    issuer: issuer,
                    authorizationEndpoint: "\(issuer)/authorize",
                    tokenEndpoint: "\(issuer)/token",
                    registrationEndpoint: "\(issuer)/register",
                    codeChallengeMethodsSupported: ["S256"],
                    scopesSupported: ["mcp:tools"],
                    authorizationResponseIssParameterSupported: advertisesIss ? true : nil))
            }
            throw MCPOAuthError.noAuthorizationServer
        }
    }

    // MARK: - The three cases that must hold, and the fourth that is the promise

    @Test("No iss, and the server does not advertise it: the sign-in completes", .timeLimit(.minutes(1)))
    func absentAndNotAdvertised() async throws {
        let outcome = try await run(advertisesIss: false, iss: .none)
        #expect(outcome.error == nil, "got \(String(describing: outcome.error))")
        #expect(outcome.tokenRequests == 1)
    }

    @Test("A matching iss: the sign-in completes", .timeLimit(.minutes(1)))
    func matching() async throws {
        let outcome = try await run(advertisesIss: true, iss: .matching)
        #expect(outcome.error == nil, "got \(String(describing: outcome.error))")
        #expect(outcome.tokenRequests == 1)
    }

    @Test("A mismatched iss is refused, and the code never reaches the token endpoint", .timeLimit(.minutes(1)))
    func mismatched() async throws {
        let outcome = try await run(advertisesIss: false, iss: .other)
        #expect(outcome.error as? CallbackError == .issuerMismatch, "got \(String(describing: outcome.error))")
        #expect(outcome.tokenRequests == 0, "the authorization code was exchanged after a mismatched iss")
    }

    @Test("A missing iss is refused when the server's metadata promises it", .timeLimit(.minutes(1)))
    func absentButAdvertised() async throws {
        let outcome = try await run(advertisesIss: true, iss: .none)
        #expect(outcome.error as? CallbackError == .issuerMismatch, "got \(String(describing: outcome.error))")
        #expect(outcome.tokenRequests == 0, "the authorization code was exchanged though iss was promised and absent")
    }

    /// `resume` rebuilds the configuration the same way `signIn` does, so a field dropped there
    /// is a check off after every relaunch.
    @Test("Replacing the authentication method keeps every other field, issuer included")
    func rebuildKeepsEveryField() {
        let discovered = ProviderConfiguration(
            identifier: "https://auth.example.com",
            authorizationEndpoint: Self.url("https://auth.example.com/authorize"),
            tokenEndpoint: Self.url("https://auth.example.com/token"),
            revocationEndpoint: Self.url("https://auth.example.com/revoke"),
            deviceAuthorizationEndpoint: Self.url("https://auth.example.com/device"),
            scope: "mcp:tools",
            resource: Self.url("https://mcp.example.com"),
            issuer: "https://auth.example.com",
            requiresIssuerInResponse: true)

        let rebuilt = MCPOAuthSession.configuration(replacingMethodOf: discovered, with: .none)

        #expect(rebuilt.authenticationMethod == .none)
        #expect(rebuilt.issuer == "https://auth.example.com")
        #expect(rebuilt.requiresIssuerInResponse)
        #expect(rebuilt.resource == discovered.resource)
        #expect(rebuilt.deviceAuthorizationEndpoint == discovered.deviceAuthorizationEndpoint)
        #expect(rebuilt.revocationEndpoint == discovered.revocationEndpoint)
        #expect(rebuilt.scope == "mcp:tools")
    }
}
#endif
