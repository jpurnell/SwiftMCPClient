import Foundation
import Testing
import NIOCore
import NIOPosix

/// An address that refuses connections and that no other test's server can be given.
///
/// The tests of "connection refused" used to start a listener, note its port and close it.
/// That leaves the port free for the next test to start a listener on, and whichever test did
/// answered a request meant to be refused. Parallel tests make that a matter of when, not if.
/// A socket bound and left unlistened cannot stand in: Linux refuses a connection to it, and
/// macOS drops it and lets the connect time out.
@Suite("A closed port refuses at once")
struct ClosedPortTests {

    @Test("A connection to it is refused, not left to time out")
    func refuses() async throws {
        let started = ContinuousClock.now
        var caught: (any Error)?
        do {
            let channel = try await ClientBootstrap(group: MultiThreadedEventLoopGroup.singleton)
                .connect(host: "127.0.0.1", port: ClosedPort.number).get()
            try await channel.close()
        } catch {
            caught = error
        }
        let error = try #require(caught, "something is listening on port \(ClosedPort.number)")
        #expect(ContinuousClock.now - started < .seconds(3), "it took too long to be a refusal: \(error)")
        #expect("\(error)".lowercased().contains("refused"), "not a refusal: \(error)")
    }

    @Test("Its URL carries the path and query it is given")
    func url() throws {
        let url = try ClosedPort.url(scheme: "http", path: "/a/b", query: "x=1")
        #expect(url.absoluteString == "http://127.0.0.1:\(ClosedPort.number)/a/b?x=1")
    }

    @Test("A listener started on any port is never given it")
    func listenersGetOtherPorts() async throws {
        for _ in 0..<20 {
            let server = try await FaultStubServer.start(.silent)
            let port = try await server.port
            #expect(port != ClosedPort.number)
            await server.stop()
        }
    }
}
