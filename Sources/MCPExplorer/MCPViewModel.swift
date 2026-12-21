import SwiftUI
import MCPClient
import SwiftOAuthCore
import SwiftOAuthClient
#if canImport(AppKit)
import AppKit
#endif
#if canImport(os)
import os
#endif

/// Where the OAuth sign-in has got to.
enum OAuthState: Equatable {
    case signedOut
    /// The browser is open and the user has not come back yet.
    case awaitingBrowser
    case signedIn
    case failed(String)
}

enum ConnectionState: Equatable {
    case disconnected
    case connecting
    case connected(server: String, version: String)
    case error(String)

    var isConnected: Bool {
        if case .connected = self { return true }
        return false
    }
}

enum TransportType: String, CaseIterable, Identifiable {
    case httpSSE = "HTTP/SSE"
    case streamableHTTP = "Streamable HTTP"
    case webSocket = "WebSocket"
    case stdio = "stdio"

    var id: String { rawValue }

    /// Whether this transport speaks HTTP and can therefore carry a bearer credential.
    var usesHTTPCredentials: Bool {
        self == .httpSSE || self == .streamableHTTP
    }

    /// A representative URL, shown so a user can tell at a glance whether they have pasted
    /// the right endpoint for the transport they picked.
    var exampleURL: String {
        switch self {
        case .httpSSE: "https://mcp.example.com/sse"
        case .streamableHTTP: "https://mcp.example.com/mcp"
        case .webSocket: "wss://mcp.example.com/ws"
        case .stdio: ""
        }
    }
}

struct NotificationEntry: Identifiable {
    let id = UUID()
    let timestamp: Date
    let notification: MCPNotification

    var summary: String {
        switch notification {
        case .progress(let p):
            return "Progress: \(p.progress)/\(p.total ?? 0)"
        case .logMessage(let msg):
            return "[\(msg.level.rawValue)] \(msg.logger ?? "server"): \(msg.data)"
        case .toolsListChanged:
            return "Tools list changed"
        case .resourcesListChanged:
            return "Resources list changed"
        case .resourceUpdated(let uri):
            return "Resource updated: \(uri)"
        case .promptsListChanged:
            return "Prompts list changed"
        }
    }
}

@Observable
@MainActor
final class MCPViewModel {
    private static let logger = os.Logger(subsystem: "MCPExplorer", category: "MCPViewModel")

    // Connection
    /// The server to connect to.
    ///
    /// Remembered between launches. See ``LastServer`` for why: without it, a session that
    /// survived the restart had no address to be restored against.
    var serverURL: String = "" {
        didSet { lastServer.remember(serverURL) }
    }

    /// Where ``serverURL`` is remembered.
    private let lastServer = LastServer()

    /// Which shape of the protocol the connected server speaks.
    ///
    /// Worth showing: two servers that both work can be speaking materially different
    /// protocols, and "why are there no notifications" has a different answer in each.
    private(set) var negotiatedEra: MCPClientConnection.Era?

    /// The protocol revision settled on with the connected server.
    private(set) var negotiatedVersion: String?
    var bearerToken: String = "" // SECURITY: an empty string, not a credential; the user types the token at runtime

    // OAuth. The session holds the credential; nothing here ever holds a code, a verifier or
    // a state, because those are what an application gets subtly wrong.
    private let oauthSession: MCPOAuthSession
    var oauthState: OAuthState = .signedOut

    /// Whether the credential will survive a restart.
    ///
    /// Surfaced rather than assumed. If the Keychain refuses — an unsigned build, a locked
    /// keychain — the app still works, but it will forget on quit, and a user who is not told
    /// that will read the next sign-in prompt as a bug.
    private(set) var credentialsPersist: Bool
    var stdioCommand: String = ""
    var stdioArguments: String = ""
    var transportType: TransportType = .httpSSE
    /// Path of a PEM file holding the server's certificate, or the private authority that
    /// issued it. Empty means the system roots. See ``TrustedCertificateFile``.
    var trustedCertificateFile: String = ""
    var connectionState: ConnectionState = .disconnected
    var serverCapabilities: ServerCapabilities?

    // Discovery
    var tools: [MCPTool] = []
    var resources: [MCPResource] = []
    var resourceTemplates: [MCPResourceTemplate] = []
    var prompts: [MCPPrompt] = []

    // Tool calling
    var selectedTool: MCPTool?
    var toolArgumentsJSON: String = "{}"
    var toolResult: MCPToolResult?
    var toolCallInProgress: Bool = false

    // Resource reading
    var selectedResource: MCPResource?
    var resourceContents: [MCPResourceContents] = []
    var resourceReadInProgress: Bool = false

    // Prompts
    var selectedPrompt: MCPPrompt?
    var promptArguments: [String: String] = [:]
    var promptResult: MCPPromptResult?
    var promptGetInProgress: Bool = false

    // Notifications
    var notifications: [NotificationEntry] = []

    // Error display
    var lastError: String?

    private var client: MCPClientConnection?
    private var notificationTask: Task<Void, Never>? // lifecycle:exempt — the task is cancelled in disconnect() and again in consumeNotifications() before a new one starts

    // MARK: - Connection

    func connect() async {
        guard !connectionState.isConnected else { return }
        connectionState = .connecting
        lastError = nil

        do {
            let transport: MCPTransport
            // Resolved before any transport exists, so an unreadable certificate file stops
            // the connection here rather than becoming a connection made without it.
            let serverTrust = try TrustedCertificateFile.serverTrust(for: trustedCertificateFile)
            switch transportType {
            case .httpSSE, .streamableHTTP:
                // SECURITY: URL is user-provided configuration entered in the UI
                guard let url = URL(string: serverURL), !serverURL.isEmpty else {
                    connectionState = .error("Invalid URL")
                    return
                }
                var headers: [String: String] = [:]
                // A session stored on an earlier launch is restored here rather than at
                // launch, because this is the first moment a server URL exists to restore
                // against — the field starts empty every time.
                await restoreSession(for: url)

                // A pasted token is a constant, so it goes in the headers. An OAuth session
                // is not: it refreshes, and reading it once here would freeze whatever it
                // held at connect time for the life of the transport.
                let session = oauthSession
                let provider: AuthorizationProvider?
                if await session.isSignedIn {
                    provider = { forcing in
                        try await session.authorizationHeader(forcingRefresh: forcing)
                    }
                } else {
                    provider = nil
                    if !bearerToken.isEmpty {
                        headers["Authorization"] = "Bearer \(bearerToken)"
                    }
                }
                // Both are HTTP with the same credential; they differ in how the server
                // frames its side of the conversation, which is the transport's business.
                if transportType == .streamableHTTP {
                    transport = StreamableHTTPTransport(
                        url: url,
                        headers: headers,
                        authorization: provider,
                        serverTrust: serverTrust)
                } else {
                    transport = HTTPSSETransport(url: url, headers: headers, serverTrust: serverTrust)
                }

            case .webSocket:
                // SECURITY: URL is user-provided configuration entered in the UI
                guard let url = URL(string: serverURL), !serverURL.isEmpty else {
                    connectionState = .error("Invalid URL")
                    return
                }
                transport = WebSocketTransport(url: url, serverTrust: serverTrust)

            case .stdio:
                #if os(macOS) || os(Linux)
                let args = stdioArguments.split(separator: " ").map(String.init)
                transport = StdioTransport(command: stdioCommand, arguments: args)
                #else
                connectionState = .error("stdio not available on this platform")
                return
                #endif
            }

            // Through the factory rather than straight to `initialize`, so the Explorer talks
            // to a 2026-07-28 server as readily as a 2025-era one. Which era this is gets
            // decided by asking the server, not by assuming.
            let caps = ClientCapabilities(roots: RootsCapability(listChanged: true))
            let connected = try await MCPConnectionFactory.connect(
                transport: transport,
                clientName: "MCPExplorer",
                clientVersion: "1.0.0",
                capabilities: caps,
                requestTimeout: .seconds(30)
            )

            self.client = connected.connection
            self.serverCapabilities = connected.serverCapabilities
            self.negotiatedEra = connected.era
            self.negotiatedVersion = connected.protocolVersion
            connectionState = .connected(
                server: connected.serverInfo?.name ?? "unknown",
                version: connected.serverInfo?.version ?? ""
            )

            // Cancel any previous notification listener before starting a new one
            notificationTask?.cancel()
            notificationTask = Task { await consumeNotifications() }

            // Auto-discover
            await discover()

        } catch {
            connectionState = .error(String(describing: error))
            lastError = String(describing: error)
            Self.logger.error("connect failed: \(error, privacy: .public)")
        }
    }

    func disconnect() async {
        notificationTask?.cancel()
        notificationTask = nil

        if let client {
            try? await client.disconnect() // silent: the explorer is dropping the connection anyway, so a failed disconnect is not shown to the user
        }
        client = nil
        connectionState = .disconnected
        tools = []
        resources = []
        resourceTemplates = []
        prompts = []
        toolResult = nil
        resourceContents = []
        promptResult = nil
        serverCapabilities = nil
    }

    // MARK: - Discovery

    func discover() async {
        guard let client else { return }
        lastError = nil

        do { tools = try await client.listTools() }
        catch { tools = []; lastError = "listTools: \(error)"; Self.logger.error("listTools failed: \(error, privacy: .public)") }

        do { resources = try await client.listResources() }
        catch { resources = []; lastError = "listResources: \(error)"; Self.logger.error("listResources failed: \(error, privacy: .public)") }

        do { resourceTemplates = try await client.listResourceTemplates() }
        catch { resourceTemplates = []; lastError = "listResourceTemplates: \(error)"; Self.logger.error("listResourceTemplates failed: \(error, privacy: .public)") }

        do { prompts = try await client.listPrompts() }
        catch { prompts = []; lastError = "listPrompts: \(error)"; Self.logger.error("listPrompts failed: \(error, privacy: .public)") }
    }

    // MARK: - Tool Calling

    func callTool() async {
        guard let client, let tool = selectedTool else { return }
        toolCallInProgress = true
        toolResult = nil
        lastError = nil

        do {
            let arguments: [String: AnyCodableValue]
            if let data = toolArgumentsJSON.data(using: .utf8),
               let parsed = try? JSONDecoder().decode([String: AnyCodableValue].self, from: data) {
                arguments = parsed
            } else {
                arguments = [:]
            }

            toolResult = try await client.callTool(name: tool.name, arguments: arguments)
        } catch {
            lastError = "callTool: \(error)"
            Self.logger.error("callTool failed: \(error, privacy: .public)")
        }
        toolCallInProgress = false
    }

    // MARK: - Resource Reading

    func readResource() async {
        guard let client, let resource = selectedResource else { return }
        resourceReadInProgress = true
        resourceContents = []
        lastError = nil

        do {
            resourceContents = try await client.readResource(uri: resource.uri)
        } catch {
            lastError = "readResource: \(error)"
            Self.logger.error("readResource failed: \(error, privacy: .public)")
        }
        resourceReadInProgress = false
    }

    // MARK: - Prompts

    func getPrompt() async {
        guard let client, let prompt = selectedPrompt else { return }
        promptGetInProgress = true
        promptResult = nil
        lastError = nil

        do {
            promptResult = try await client.getPrompt(name: prompt.name, arguments: promptArguments)
        } catch {
            lastError = "getPrompt: \(error)"
            Self.logger.error("getPrompt failed: \(error, privacy: .public)")
        }
        promptGetInProgress = false
    }

    func selectPrompt(_ prompt: MCPPrompt) {
        selectedPrompt = prompt
        promptResult = nil
        // Pre-populate argument keys
        promptArguments = [:]
        for arg in prompt.arguments ?? [] {
            promptArguments[arg.name] = ""
        }
    }

    // MARK: - Ping

    func ping() async -> Bool {
        guard let client else { return false }
        do {
            return try await client.ping()
        } catch {
            lastError = "ping: \(error)"
            Self.logger.error("ping failed: \(error, privacy: .public)")
            return false
        }
    }

    // MARK: - Notifications

    private func consumeNotifications() async {
        guard let client else { return }
        let stream = await client.notifications
        for await notification in stream {
            notifications.insert(
                NotificationEntry(timestamp: Date(), notification: notification),
                at: 0
            )
            // Cap at 200 entries
            if notifications.count > 200 {
                notifications = Array(notifications.prefix(200))
            }
        }
    }

    init() {
        // Persistent by default. Making a user authorise on every launch trains them to
        // click through consent screens without reading them, which is the opposite of what
        // consent screens are for.
        serverURL = lastServer.recalled ?? ""

        do {
            oauthSession = try MCPOAuthSession.persistent()
            credentialsPersist = true
        } catch {
            // Working-but-forgetful beats not starting. The banner in the UI is what keeps
            // this from being a silent downgrade.
            Self.logger.error(
                "credential storage unavailable, falling back to memory: \(String(describing: error), privacy: .public)")
            oauthSession = MCPOAuthSession(storage: InMemoryClientStorage())
            credentialsPersist = false
        }
    }

    // MARK: - OAuth

    /// Signs in to the MCP server named in `serverURL`.
    ///
    /// Everything that could be got wrong — the state, the PKCE verifier, the redirect port,
    /// the authorization code — stays inside `MCPOAuthSession`. This method's whole job is
    /// opening a browser and reporting what happened.
    func signInWithOAuth() async {
        // Parsed into components and checked before it becomes a URL. This string is typed
        // by hand into a text field and is about to name the host an OAuth flow runs
        // against; `https` is required because every secret in that flow crosses it.
        guard let components = URLComponents(string: serverURL),
              components.scheme?.lowercased() == "https",
              let host = components.host, !host.isEmpty,
              let url = components.url else {
            oauthState = .failed("Enter an https:// server URL first")
            return
        }

        // Every browser sign-in leaves another dynamic registration behind at the server, so
        // a stored session is tried first. Silent when it fails: the sign-in below is the
        // answer to every reason it might.
        if await restoreSession(for: url) {
            oauthState = .signedIn
            return
        }

        oauthState = .awaitingBrowser
        do {
            try await oauthSession.signIn(
                server: url,
                clientName: "MCP Explorer",
                openURL: { authorizationURL in
                    #if os(macOS)
                    NSWorkspace.shared.open(authorizationURL)
                    #endif
                })
            oauthState = .signedIn
        } catch {
            Self.logger.error("OAuth sign-in failed: \(String(describing: error), privacy: .public)")
            oauthState = .failed(Self.describe(error))
        }
    }

    /// Restores a session at launch, against the server remembered from the last one.
    ///
    /// This is what §15 of the restore proposal asked for and could not have: at the time,
    /// the URL field was empty at launch, so there was nothing to restore against. Silent
    /// either way — at launch the user has asked for nothing, and the sign-in button is the
    /// remedy for every reason this can fail.
    func restoreRememberedSession() async {
        // The same bar as sign-in: this string names the host an OAuth flow's endpoints were
        // discovered from, and it came off disk rather than out of the field.
        guard let components = URLComponents(string: serverURL),
              components.scheme?.lowercased() == "https",
              let host = components.host, !host.isEmpty,
              let url = components.url else {
            return
        }
        await restoreSession(for: url)
    }

    /// Restores a session stored on an earlier launch, without opening a browser.
    ///
    /// Silent on failure by design. Every reason this can fail — nothing stored, half stored,
    /// a store that will not open — has the same answer for a user: the sign-in button, which
    /// is already there. Reporting it would mean showing an error to someone who has not asked
    /// for anything yet.
    ///
    /// - Parameter url: The MCP server to restore a session for.
    /// - Returns: `true` if the session is now signed in.
    @discardableResult
    func restoreSession(for url: URL) async -> Bool {
        if oauthState == .signedIn { return true }
        do {
            let restored = try await oauthSession.resume(server: url)
            if restored { oauthState = .signedIn }
            return restored
        } catch {
            // Logged, not shown. A stored session that cannot be restored is not an error the
            // user caused, and the sign-in button is the same remedy either way.
            Self.logger.error(
                "restoring a stored session failed: \(String(describing: error), privacy: .public)")
            return false
        }
    }

    /// Forgets the credential, and revokes it where the server allows.
    func signOutOfOAuth() async {
        do {
            try await oauthSession.signOut()
        } catch {
            // The local credential is gone either way; a server that could not be reached
            // must not leave the app claiming to be signed in.
            Self.logger.error("Revocation failed: \(String(describing: error), privacy: .public)")
        }
        oauthState = .signedOut
    }

    /// Turns an error into something an operator can act on.
    ///
    /// Each of these has a different remedy, and a single "sign-in failed" would hide which.
    private static func describe(_ error: Error) -> String {
        switch error {
        case MCPOAuthError.noAuthorizationServer:
            return "This server does not advertise OAuth."
        case MCPOAuthError.registrationUnavailable:
            return "This server does not allow clients to register themselves."
        case MCPOAuthError.discovery(.pkceUnsupported):
            return "This server does not support PKCE, which is required."
        case MCPOAuthError.discovery(.endpointOutsideIssuer(let endpoint)):
            return "The server pointed sign-in at another host (\(endpoint)). Refused."
        case MCPOAuthError.discovery(.insecureEndpoint(let endpoint)):
            return "The server offered a non-HTTPS endpoint (\(endpoint)). Refused."
        case LoopbackError.timedOut:
            return "Timed out waiting for the browser."
        case CallbackError.stateMismatch:
            return "The sign-in response did not match this request. Refused."
        case CallbackError.provider(let oauthError):
            return oauthError.detail ?? oauthError.standardDescription
        default:
            return String(describing: error)
        }
    }
}
