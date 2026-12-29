// swift-tools-version: 6.2
// legibility:description: A Swift 6 client library for the Model Context Protocol (MCP), enabling Swift applications to connect to MCP servers over HTTP/SSE, WebSocket, or stdio.
import PackageDescription

var targets: [Target] = [
    .target(
        name: "MCPClient",
        dependencies: [
            .product(name: "SwiftOAuthClient", package: "swift-oauth"),
            .product(name: "MCP", package: "swift-mcp-sdk"),
            .product(name: "Crypto", package: "swift-crypto"),
            .product(name: "SwiftOAuthCore", package: "swift-oauth"),
            .product(name: "AsyncHTTPClient", package: "async-http-client"),
            .product(name: "NIOCore", package: "swift-nio"),
            .product(name: "NIOPosix", package: "swift-nio"),
            .product(name: "NIOHTTP1", package: "swift-nio"),
            // The transports import NIOSSL to say what a TLS connection trusts. It arrived
            // transitively for as long as nothing here named a type of its own; `ServerTrust`
            // does, so the dependency is declared rather than borrowed.
            .product(name: "NIOSSL", package: "swift-nio-ssl"),
            .product(name: "WebSocketKit", package: "websocket-kit"),
            // `WebSocketErrorCode`, to tell a message that went past its limit from a socket that
            // simply closed. Reached through WebSocketKit until the transport named a type of its own.
            .product(name: "NIOWebSocket", package: "swift-nio"),
            // The registration file's format: a versioned header with the key's ID, a key derived
            // per write, a key commitment and the context (swiftmcpclient, registration-store), so
            // swift-oauth's credential file under the same key does not open as registrations.
            .product(name: "SwiftSealedStore", package: "SwiftSealedStore"),
            // The Keychain, for the one key that seals the credential files. Apple-only:
            // there is no Keychain on Linux, and SwiftKeychain imports Security. tvOS and
            // watchOS are left out because SwiftKeychain does not support them.
            .product(
                name: "SwiftKeychain", package: "SwiftKeychain",
                condition: .when(platforms: [.macOS, .iOS, .visionOS])),
        ],
        // Declared rather than left implicit. SwiftPM does not claim this catalog on a
        // plain build and warns that it is unhandled; the obvious quietening — `exclude` —
        // silently drops all eight hand-written guides from the generated documentation,
        // leaving symbol pages only. Verified by generating both ways and looking for them.
        resources: [
            .copy("MCPClient.docc")
        ],
        swiftSettings: [
            .swiftLanguageMode(.v6)
        ]
    ),
    .testTarget(
        name: "MCPClientTests",
        dependencies: [
            "MCPClient",
            // The transports' authorization behaviour is wire behaviour: which header a
            // request actually carried, and what happened after the server refused one.
            // Asserting that needs a server, so the tests stand one up on loopback.
            .product(name: "NIOCore", package: "swift-nio"),
            .product(name: "NIOPosix", package: "swift-nio"),
            .product(name: "NIOHTTP1", package: "swift-nio"),
            // A WebSocket peer that finishes the upgrade and then sends frames, so the
            // WebSocket transport is exercised on a connection that works.
            .product(name: "NIOWebSocket", package: "swift-nio"),
            // What a redirect does to a request is decided on an `HTTPClientRequest`, and the
            // tests of that decision build one.
            .product(name: "AsyncHTTPClient", package: "async-http-client"),
            // What a transport trusts is also wire behaviour: whether a handshake with a
            // given certificate completes. The tests stand up a TLS server on loopback and
            // mint its certificates at run time, so no private key is ever committed.
            .product(name: "NIOSSL", package: "swift-nio-ssl"),
            .product(name: "X509", package: "swift-certificates"),
            .product(name: "SwiftASN1", package: "swift-asn1"),
            .product(name: "Crypto", package: "swift-crypto"),
            .product(name: "SwiftSealedStore", package: "SwiftSealedStore"),
            // `InMemoryKeychain`, so the credential key's tests never touch the real Keychain.
            .product(
                name: "SwiftKeychain", package: "SwiftKeychain",
                condition: .when(platforms: [.macOS, .iOS, .visionOS])),
        ]
    ),
]

#if os(macOS)
targets.append(
    .executableTarget(
        name: "MCPExplorer",
        dependencies: [
            "MCPClient",
            .product(name: "SwiftOAuthClient", package: "swift-oauth"),
            .product(name: "SwiftOAuthCore", package: "swift-oauth")
        ],
        swiftSettings: [
            .swiftLanguageMode(.v6)
        ]
    )
)
// The Explorer's own logic — what it remembers between launches, and how it decides
// whether to restore a session — is testable without a window on screen.
targets.append(
    .testTarget(
        name: "MCPExplorerTests",
        dependencies: ["MCPExplorer"],
        swiftSettings: [
            .swiftLanguageMode(.v6)
        ]
    )
)
// Survey utility, not a product: connects with the persisted OAuth session and dumps
// the server's tool catalog as JSON. MCPExplorer's tool list is a browsing surface;
// auditing 69 tool schemas needs them in a file.
targets.append(
    .executableTarget(
        name: "MCPDump",
        dependencies: ["MCPClient"],
        swiftSettings: [
            .swiftLanguageMode(.v6)
        ]
    )
)
#endif

let package = Package(
    name: "SwiftMCPClient",
    platforms: [
        .macOS(.v14),
        .iOS(.v17),
        .tvOS(.v17),
        .watchOS(.v10)
    ],
    products: [
        .library(name: "MCPClient", targets: ["MCPClient"]),
    ],
    dependencies: [
        // OAuth for MCP servers that require it. An MCP client is pointed at a server by a
        // user and has no pre-registered credentials, so it needs discovery and dynamic
        // registration rather than a token someone pasted in.
        //
        // `swift-oauth`, not `SwiftOAuth`. SwiftPM takes a package's identity from the last
        // path component of its URL, so the two repositories are two packages holding one
        // library — and a dependency graph reaching both fails to resolve. This is the public
        // export, and it is the one SwiftMCPServer resolves.
        //
        // An open range on the latest release, not a pin. A lower bound that is itself a
        // prerelease admits prereleases, so `from:` can name a beta. The old `exact:` was
        // written for a different reason (a floating 0.x that did not compile against this
        // client); see the CHANGELOG, 0.17.0.
        .package(url: "https://github.com/jpurnell/swift-oauth", from: "1.2.0"),
        // The protocol surface, shared with SwiftMCPServer rather than written twice. The
        // wire types are where duplication costs most: every specification revision would
        // otherwise be implemented once here and once there, and the two would drift in ways
        // only a live server would reveal.
        //
        // An open range inside the 2026 calendar major (1.0.0): a package that depends on this
        // client and on SwiftMCPServer, which names the same SDK, is not forced onto one tag.
        // The SDK's types appear in this client's public interface (`MCPTask`, `Discover`,
        // `InputRequest`), so a 2027 major here is a major release of this package too.
        //
        // `swift-mcp-sdk`, not `swift-sdk` — the same identity problem as above. Both are
        // public and both carry this tag, so the choice is not about access: it is that a
        // package can only be one of them, and anything depending on this client and on
        // SwiftMCPServer together must agree on which.
        .package(url: "https://github.com/jpurnell/swift-mcp-sdk", from: "2026.7.28"),
        .package(url: "https://github.com/swift-server/async-http-client.git", from: "1.24.0"),
        // Already present transitively via websocket-kit; declared because the OAuth loopback
        // listener uses it directly.
        .package(url: "https://github.com/apple/swift-nio.git", from: "2.105.0"),
        .package(url: "https://github.com/apple/swift-crypto.git", from: "5.1.2"),
        // SwiftSealedStore's migration #2: the registration file's format. Brings SwiftSecureFileStore.
        .package(url: "https://github.com/jpurnell/SwiftSealedStore.git", from: "1.0.0"),
        // Already present transitively via async-http-client and websocket-kit; declared
        // because `ServerTrust` builds a `TLSConfiguration` directly.
        .package(url: "https://github.com/apple/swift-nio-ssl.git", from: "2.37.6"),
        // Test-only: mints the self-signed and private-CA certificates the trust tests
        // handshake against. Both were already in the graph through async-http-client's
        // dependencies; neither reaches the library target.
        .package(url: "https://github.com/apple/swift-certificates.git", from: "1.18.0"),
        .package(url: "https://github.com/apple/swift-asn1.git", from: "1.6.0"),
        .package(url: "https://github.com/vapor/websocket-kit.git", from: "2.15.0"),
        .package(url: "https://github.com/swiftlang/swift-docc-plugin", from: "1.4.3"),
        // Where the credential store's key lives, in place of SecItem code written here. No
        // traits: the core store and `KeychainKey` are all this needs, and SwiftPM resolves
        // nothing a disabled trait names.
        .package(url: "https://github.com/jpurnell/SwiftKeychain.git", from: "1.0.0"),
    ],
    targets: targets
)
