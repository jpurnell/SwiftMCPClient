import Foundation
import Testing

/// Where a connection is refused, for the tests that need one to be.
///
/// Port 1 on loopback: the tests' own servers listen on a port the system assigns, which is
/// never this one, so nothing of theirs can come to answer here. See ``ClosedPortTests``.
enum ClosedPort {

    /// The port number.
    static let number = 1

    /// A URL at the closed port.
    static func url(scheme: String, path: String, query: String? = nil) throws -> URL {
        var components = URLComponents()
        components.scheme = scheme
        components.host = "127.0.0.1"
        components.port = number
        components.path = path
        components.query = query
        return try #require(components.url)
    }
}
