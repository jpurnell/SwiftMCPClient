#if canImport(FoundationNetworking)
import Foundation
// `URLRequest` and `HTTPURLResponse` live here on Linux rather than in Foundation.
import FoundationNetworking
import AsyncHTTPClient
import Logging
import NIOCore
import NIOHTTP1
import SwiftOAuthCore
import SwiftOAuthClient

/// How an OAuth request is made on Linux: on `AsyncHTTPClient`, not on `URLSession`.
///
/// Everything ``OAuthHTTP`` says holds here — the redirect policy, the size limit, no cookie
/// and nothing cached — but the size limit could not be kept on `URLSession`. swift-corelibs-
/// foundation queues each chunk it receives as an operation on the delegate's queue and goes on
/// reading; the delegate learns that the body passed the limit when that queue reaches the chunk
/// that crossed it, and the cancel it then asks for waits behind the reading. On a busy machine
/// a server that never stops sending was read for hundreds of megabytes before the transfer
/// stopped (peak memory of a test process: 670 to 960 MB, against 220 to 310 when it did not),
/// so a limit of one mebibyte was one in time and not in bytes.
///
/// `AsyncHTTPClient` hands the body over as a stream that is read as it is consumed, so the loop
/// below sees a chunk, counts it, and asks for the next only if it is under the limit. At the
/// limit it stops asking and the transfer is cancelled with at most one chunk of read-ahead.
extension OAuthHTTP {

    /// How long a connection attempt, and then each wait for the next piece of a response, may
    /// take. `URLSession`'s own default for an idle request is 60 seconds.
    private static let linuxIdleTimeout: TimeAmount = .seconds(60)

    /// Sends one request under a redirect policy and reads no more than a limit of its answer.
    ///
    /// - Parameters:
    ///   - request: The request: method, headers and body.
    ///   - policy: What a redirect may do to it.
    ///   - purpose: What the request is, in a few words, for the error and the log.
    ///   - limit: The most bytes of response body to accept.
    /// - Returns: The response body and the response.
    /// - Throws: ``MCPError/redirectRejected(destination:reason:)``,
    ///   ``MCPError/responseTooLarge(limit:reason:)`` or ``MCPError/connectionFailed(reason:)``,
    ///   as ``data(for:policy:purpose:limit:)`` documents.
    static func boundedData(
        for request: URLRequest,
        policy: RedirectPolicy,
        purpose: String,
        limit: Int
    ) async throws -> (Data, URLResponse) {
        guard let url = request.url else {
            throw MCPError.connectionFailed(reason: "The \(purpose) request has no URL")
        }
        // A client for the one request, as a session was: nothing is kept between requests, and
        // no cookie jar exists to carry a `Set-Cookie` from one hop to the next.
        var configuration = HTTPClient.Configuration()
        configuration.redirectConfiguration = .disallow
        configuration.timeout = .init(connect: linuxIdleTimeout, read: linuxIdleTimeout)
        // By default a connection that cannot be made is tried again until the deadline, so an
        // endpoint that refuses connections is reported a minute later; `URLSession` reported
        // it at once. This is one request, and the person waiting on it is better told.
        configuration.connectionPool.retryConnectionEstablishment = false
        let client = HTTPClient(configuration: configuration)
        do {
            let answer = try await send(request, to: url, on: client, policy: policy, purpose: purpose, limit: limit)
            // silent: the answer is in hand; a client that fails to shut down has nothing to add
            try? await client.shutdown()
            return answer
        } catch {
            // silent: the error being thrown is the one that matters
            try? await client.shutdown()
            throw error
        }
    }

    private static func send(
        _ request: URLRequest,
        to url: URL,
        on client: HTTPClient,
        policy: RedirectPolicy,
        purpose: String,
        limit: Int
    ) async throws -> (Data, URLResponse) {
        var current = url
        var method = HTTPMethod(rawValue: request.httpMethod ?? "GET")

        // The first request and then one per redirect followed. The bound is the loop's own: a
        // server cannot keep this going by continuing to answer `3xx`.
        for hop in 0...maximumRedirects {
            var outgoing = HTTPClientRequest(url: current.absoluteString)
            outgoing.method = method
            for (name, value) in request.allHTTPHeaderFields ?? [:] {
                outgoing.headers.replaceOrAdd(name: name, value: value)
            }
            if let body = request.httpBody, method != .GET, method != .HEAD {
                outgoing.body = .bytes(body)
            }

            let response: HTTPClientResponse
            do {
                response = try await client.execute(outgoing, deadline: .now() + linuxIdleTimeout)
            } catch {
                throw MCPError.connectionFailed(reason: TransportFailure.reason(for: error, reaching: url))
            }

            if SameOriginRedirects.redirectStatuses.contains(response.status.code),
               let location = response.headers.first(name: "Location") {
                let status = Int(response.status.code)
                let resolution = HTTPOrigin.resolve(location, relativeTo: current, heldTo: url)
                let from = HTTPOrigin.description(of: url)
                func refusal(_ cause: Exchange.Refusal.Cause) -> MCPError {
                    refuse(
                        Exchange.Refusal(
                            status: status, from: from, destination: Self.destination(of: resolution, from: current),
                            cause: cause),
                        policy: policy, purpose: purpose)
                }
                // Nothing is sent to wherever it points, and the response that said so is let go
                // unread: its client is shut down by whoever called this.
                guard policy == .withinOrigin, case .sameOrigin(let next) = resolution else {
                    throw refusal(.policy)
                }
                guard hop < maximumRedirects else { throw refusal(.tooMany) }
                current = next
                // A redirect of a `POST` is only ever followed to the same request, and none is
                // under `.never`; the one made under `.withinOrigin` is a `GET` and stays one.
                if status == 303 { method = .GET }
                continue
            }

            return try await collect(response, from: current, reaching: url, purpose: purpose, limit: limit)
        }

        // Unreachable: the last pass above either returned or threw. Stated as the refusal it
        // would be rather than left for the compiler to wonder about.
        throw refuse(
            Exchange.Refusal(
                status: 0, from: HTTPOrigin.description(of: url), destination: HTTPOrigin.noOrigin, cause: .tooMany),
            policy: policy, purpose: purpose)
    }

    /// Names where a redirect pointed, by origin.
    private static func destination(of resolution: HTTPOrigin.Resolution, from base: URL) -> String {
        switch resolution {
        case .sameOrigin(let url): return HTTPOrigin.description(of: url)
        case .carriesUserinfo(let origin), .otherOrigin(let origin): return origin
        case .notAURL: return HTTPOrigin.noOrigin
        }
    }

    /// Reads a response's body up to the limit and no further.
    private static func collect(
        _ response: HTTPClientResponse,
        from url: URL,
        reaching origin: URL,
        purpose: String,
        limit: Int
    ) async throws -> (Data, URLResponse) {
        func tooLarge() -> MCPError {
            // logging: swift-log has no privacy annotations; the limit, the purpose and the endpoint's origin — nothing the server sent
            Logger(label: "MCPClient.OAuthHTTP").error(
                "Stopped reading a \(purpose) response from \(HTTPOrigin.description(of: origin)): larger than \(limit) bytes")
            return MCPResponseLimits.exceeded(limit, reading: "\(purpose) response", from: origin)
        }

        // A length declared over the limit is refused before any of the body is read.
        if let declared = response.headers.first(name: "Content-Length").flatMap({ Int($0) }), declared > limit {
            throw tooLarge()
        }

        var body = Data()
        do {
            for try await chunk in response.body {
                // The next chunk is not asked for until this one has been counted.
                guard body.count + chunk.readableBytes <= limit else { throw tooLarge() }
                body.append(contentsOf: chunk.readableBytesView)
            }
        } catch let error as MCPError {
            throw error
        } catch {
            throw MCPError.connectionFailed(reason: TransportFailure.reason(for: error, reaching: origin))
        }

        var fields: [String: String] = [:]
        for header in response.headers {
            fields[header.name] = fields[header.name].map { "\($0), \(header.value)" } ?? header.value
        }
        guard let http = HTTPURLResponse(
            url: url, statusCode: Int(response.status.code), httpVersion: "HTTP/1.1", headerFields: fields) else {
            throw MCPError.connectionFailed(reason: "The \(purpose) response from \(HTTPOrigin.description(of: origin)) could not be read")
        }
        return (body, http)
    }
}

extension MCPOAuthTokenTransport {

    /// Posts a token or revocation form and returns the body and response, whatever the status.
    ///
    /// The request `URLSessionTokenTransport` makes, made through ``OAuthHTTP`` so that it is
    /// read the way every other OAuth response is: no redirect followed, and no more than the
    /// limit read, counted as the body arrives.
    static func post(
        endpoint: URL,
        parameters: [String: String],
        credentials: ClientCredentials,
        method: ClientAuthenticationMethod
    ) async throws -> (Data, HTTPURLResponse) {
        var request = URLRequest(url: endpoint)
        request.httpMethod = "POST"
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json", forHTTPHeaderField: "Accept")

        var form = parameters
        switch method {
        case .clientSecretBasic:
            let pair = "\(credentials.clientID):\(credentials.clientSecret)"
            request.setValue("Basic \(Data(pair.utf8).base64EncodedString())", forHTTPHeaderField: "Authorization")
        case .clientSecretPost:
            form["client_id"] = credentials.clientID
            form["client_secret"] = credentials.clientSecret
        case .none, .tlsClientAuth, .selfSignedTLSClientAuth:
            // As `URLSessionTokenTransport` does: the identifier only. A client certificate
            // cannot be presented from here, and no secret is sent beside one.
            form["client_id"] = credentials.clientID
        }
        request.httpBody = Data(formEncode(form).utf8)

        let (data, response) = try await OAuthHTTP.data(for: request, policy: .never, purpose: "token")
        guard let http = response as? HTTPURLResponse else {
            throw OAuthError.serverError("the token endpoint did not answer with HTTP")
        }
        return (data, http)
    }

    /// Throws unless the status is a `2xx`, with the provider's own reason when it gave one.
    static func requireSuccess(_ http: HTTPURLResponse, _ data: Data) throws {
        guard (200..<300).contains(http.statusCode) else {
            guard let body = try? JSONDecoder().decode(OAuthErrorResponse.self, from: data) else {
                throw OAuthError.serverError("HTTP \(http.statusCode)")
            }
            throw body.oauthError
        }
    }

    /// Percent-encodes form parameters, sorted by key so the body is the same every time.
    private static func formEncode(_ parameters: [String: String]) -> String {
        var allowed = CharacterSet.alphanumerics
        allowed.insert(charactersIn: "-._~")
        return parameters
            .sorted { $0.key < $1.key }
            .map { key, value in
                let name = key.addingPercentEncoding(withAllowedCharacters: allowed) ?? key
                let text = value.addingPercentEncoding(withAllowedCharacters: allowed) ?? value
                return "\(name)=\(text)"
            }
            .joined(separator: "&")
    }
}
#endif
