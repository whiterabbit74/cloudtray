import Foundation
import os
import StorageSigning

/// One request to a drive's API.
struct DriveRequest: Sendable {
    var method = "GET"
    var url: URL
    var headers: [HTTPHeader] = []
    var body: Data?
    /// Streamed from disk instead of `body`.
    var bodyFile: URL?
    /// Repeating the request cannot do its work twice. Others are repeated only when the service refused them unprocessed.
    var isIdempotent = true
    var sink: ResponseSink = .memory(limit: ResponseSink.defaultMemoryLimit)
    var progress: TransferProgressHandler?
    var accepted: Set<Int> = []
    /// Signed links carry their own permission; the user's token must not travel to them.
    var isAuthorized = true
}

/// Sends requests with the user's access token, renews it when it is refused and repeats what is safe to repeat.
struct DriveHTTP: Sendable {
    let transport: any HTTPTransport
    let tokens: OAuthTokenSource
    /// `Bearer` or whatever the service calls it.
    let scheme: String
    let retryPolicy: RetryPolicy
    /// Reads the service's error document.
    let readError: @Sendable (HTTPResponse) -> StorageError

    func send(_ request: DriveRequest) async throws -> HTTPResponse {
        var attempts = 0
        var rejectedToken: String?
        while true {
            attempts += 1
            let failure: StorageError
            var isUnprocessed = false
            do {
                var headers = request.headers
                var token: String?
                if request.isAuthorized {
                    let current = try await tokens.accessToken(rejected: rejectedToken)
                    token = current
                    headers.append(HTTPHeader("Authorization", "\(scheme) \(current)"))
                }
                let reported = OSAllocatedUnfairLock<Int64>(initialState: 0)
                var progress: TransferProgressHandler?
                if let handler = request.progress {
                    progress = { delta in
                        reported.withLock { $0 += delta }
                        handler(delta)
                    }
                }
                func rollback() {
                    let sent = reported.withLock { $0 }
                    if sent != 0 { request.progress?(-sent) }
                }
                let response: HTTPResponse
                do {
                    response = try await transport.send(HTTPRequest(method: request.method, url: request.url, headers: headers, body: request.body, bodyFile: request.bodyFile),
                                                        sink: request.sink, progress: progress)
                } catch {
                    rollback()
                    throw error
                }
                if response.isSuccess || request.accepted.contains(response.statusCode) { return response }
                rollback()
                if response.statusCode == 401, let token, rejectedToken == nil {
                    rejectedToken = token
                    attempts -= 1
                    continue
                }
                failure = readError(response)
                isUnprocessed = failure.statusCode == 429
            } catch {
                failure = StorageError.wrap(error)
            }
            guard request.isIdempotent || isUnprocessed, retryPolicy.shouldRetry(failure, attemptsMade: attempts) else { throw failure }
            do {
                try await retryPolicy.sleep(retryPolicy.delay(forAttempt: attempts - 1))
            } catch {
                throw StorageError.cancelled
            }
        }
    }

    func json<Value: Decodable>(_ type: Value.Type, _ request: DriveRequest) async throws -> Value {
        try Self.decode(type, try await send(request).body)
    }

    static func decode<Value: Decodable>(_ type: Value.Type, _ data: Data) throws -> Value {
        do {
            return try JSONDecoder().decode(type, from: data)
        } catch {
            throw StorageError.invalidResponse("The service sent an answer that could not be read.")
        }
    }

    static func url(_ base: String, _ query: [QueryParameter] = []) throws -> URL {
        guard let url = URL(string: query.isEmpty ? base : base + "?" + PercentEncoding.queryString(query)) else {
            throw StorageError.invalidRequest("Could not build a URL for this request.")
        }
        return url
    }
}
