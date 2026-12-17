import Foundation
import Testing
@testable import MCPClient

/// A transport dropped while connected.
///
/// `AsyncHTTPClient` traps in `deinit` (in a debug build) if a client was never shut down, so
/// without a `deinit` of its own a transport released without `disconnect()` took the whole
/// process with it. These tests fail that way: by crashing the test run.
@Suite("Transports — released while connected")
struct TransportReleaseTests {

    /// Waits, briefly, for whatever still holds the object to let go.
    private static func waitForRelease(_ isReleased: () -> Bool) async throws {
        for _ in 0..<500 where !isReleased() {
            try await Task.sleep(for: .milliseconds(10))
        }
    }

    @Test("Streamable HTTP: released without disconnect(), it shuts its HTTP client down",
          .timeLimit(.minutes(1)))
    func streamable() async throws {
        weak var released: StreamableHTTPTransport?
        do {
            let transport = StreamableHTTPTransport(
                url: try requireURL("http://127.0.0.1:9/mcp"), openServerStream: false)
            try await transport.connect()
            released = transport
        }
        try await Self.waitForRelease { released == nil }
        #expect(released == nil, "the transport was never released, so nothing was exercised")
    }

    @Test("HTTP+SSE: released without disconnect(), it shuts its HTTP client down",
          .timeLimit(.minutes(1)))
    func legacy() async throws {
        let server = try await RedirectStubServer.start(kind: .legacySSE)
        weak var released: HTTPSSETransport?
        do {
            let transport = HTTPSSETransport(url: try await server.url(path: "/sse"))
            try await transport.connect()
            released = transport
        }
        try await Self.waitForRelease { released == nil }
        #expect(released == nil, "the transport was never released, so nothing was exercised")
        await server.stop()
    }
}
