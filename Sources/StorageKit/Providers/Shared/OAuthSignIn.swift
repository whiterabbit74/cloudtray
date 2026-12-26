import CryptoKit
import Foundation
import Network
import os
import StorageSigning

/// Signs in on the service's website (authorization code with PKCE): opens the browser and receives the answer on a
/// loopback port, so the app never sees the user's password.
public struct OAuthSignIn: Sendable {
    public let service: OAuthService
    public let client: OAuthClient
    let transport: any HTTPTransport
    let timeout: TimeInterval

    public init(service: OAuthService, client: OAuthClient, transport: any HTTPTransport = URLSessionTransport(), timeout: TimeInterval = 300) {
        self.service = service
        self.client = client
        self.transport = transport
        self.timeout = timeout
    }

    /// - Parameter openBrowser: shows the page where the user signs in.
    public func run(openBrowser: @escaping @Sendable (URL) async -> Void) async throws -> OAuthTokens {
        let verifier = try Self.randomToken()
        let state = try Self.randomToken()
        let receiver = LoopbackReceiver(state: state)
        defer { receiver.stop() }
        let port = try await receiver.start(port: service.redirectPort)
        let redirectURI = service.redirectURI(port: port)
        await openBrowser(authorizationPage(state: state, verifier: verifier, redirectURI: redirectURI))
        let code = try await withThrowingTaskGroup(of: String.self) { group in
            group.addTask { try await receiver.code() }
            group.addTask {
                try await Task.sleep(for: .seconds(timeout))
                throw StorageError(kind: .transport, message: "The sign-in was not finished in the browser. Try again.")
            }
            defer { group.cancelAll() }
            guard let code = try await group.next() else { throw StorageError.cancelled }
            return code
        }
        return try await OAuthTokenEndpoint(service: service, client: client, transport: transport)
            .exchange(code: code, verifier: verifier, redirectURI: redirectURI)
    }

    func authorizationPage(state: String, verifier: String, redirectURI: String) -> URL {
        var fields = service.authorizationParameters
        fields["response_type"] = "code"
        fields["client_id"] = client.id
        fields["redirect_uri"] = redirectURI
        fields["state"] = state
        fields["code_challenge"] = Self.base64URL(Data(SHA256.hash(data: Data(verifier.utf8))))
        fields["code_challenge_method"] = "S256"
        if !service.scopes.isEmpty { fields["scope"] = service.scopes.joined(separator: " ") }
        var components = URLComponents(url: service.authorizationURL, resolvingAgainstBaseURL: false)
        components?.percentEncodedQuery = OAuthForm.encode(fields)
        return components?.url ?? service.authorizationURL
    }

    private static func randomToken() throws -> String {
        var bytes = [UInt8](repeating: 0, count: 32)
        guard SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes) == errSecSuccess else {
            throw StorageError.invalidRequest("Could not create a random sign-in key.")
        }
        return base64URL(Data(bytes))
    }

    static func base64URL(_ data: Data) -> String {
        data.base64EncodedString().replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
    }
}

/// A one-page web server on 127.0.0.1 that waits for the browser to come back with the authorization code.
final class LoopbackReceiver: Sendable {
    private struct State {
        var listener: NWListener?
        var result: Result<String, any Error>?
        var waiter: CheckedContinuation<String, any Error>?
    }

    private let expectedState: String
    private let state = OSAllocatedUnfairLock(uncheckedState: State())
    private let queue = DispatchQueue(label: "Cloudtray.OAuthSignIn")

    init(state: String) {
        expectedState = state
    }

    /// Starts listening and returns the port.
    func start(port: UInt16?) async throws -> UInt16 {
        let parameters = NWParameters.tcp
        // Loopback only: nothing on the network can reach the receiver.
        parameters.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: port.flatMap(NWEndpoint.Port.init(rawValue:)) ?? .any)
        parameters.allowLocalEndpointReuse = true
        let listener = try NWListener(using: parameters)
        listener.newConnectionHandler = { [weak self] connection in self?.serve(connection) }
        state.withLockUnchecked { $0.listener = listener }
        let resumed = OSAllocatedUnfairLock(initialState: false)
        return try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<UInt16, any Error>) in
            @Sendable func finish(_ result: Result<UInt16, any Error>) {
                let isFirst = resumed.withLock { done in
                    defer { done = true }
                    return !done
                }
                if isFirst { continuation.resume(with: result) }
            }
            listener.stateUpdateHandler = { [weak listener] update in
                switch update {
                case .ready: finish(.success(listener?.port?.rawValue ?? 0))
                case let .failed(error), let .waiting(error):
                    finish(.failure(StorageError(kind: .transport, message: "Could not wait for the browser: \(error.localizedDescription)")))
                case .cancelled: finish(.failure(StorageError.cancelled))
                default: break
                }
            }
            listener.start(queue: queue)
        }
    }

    func stop() {
        state.withLockUnchecked { state -> NWListener? in
            defer { state.listener = nil }
            return state.listener
        }?.cancel()
    }

    func code() async throws -> String {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let ready = state.withLockUnchecked { state -> Result<String, any Error>? in
                    if state.result == nil { state.waiter = continuation }
                    return state.result
                }
                if let ready { continuation.resume(with: ready) }
            }
        } onCancel: {
            finish(.failure(StorageError.cancelled))
        }
    }

    private func finish(_ result: Result<String, any Error>) {
        state.withLockUnchecked { state -> CheckedContinuation<String, any Error>? in
            guard state.result == nil else { return nil }
            state.result = result
            defer { state.waiter = nil }
            return state.waiter
        }?.resume(with: result)
    }

    private func serve(_ connection: NWConnection) {
        connection.start(queue: queue)
        receive(connection, Data())
    }

    private func receive(_ connection: NWConnection, _ received: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 16 << 10) { [weak self] data, _, isComplete, error in
            let request = received + (data ?? Data())
            guard let self, error == nil, request.count <= 16 << 10 else { return connection.cancel() }
            // The request line is all that matters.
            guard let end = request.firstRange(of: Data("\r\n".utf8)) else {
                return isComplete ? connection.cancel() : self.receive(connection, request)
            }
            let answer = self.answer(to: String(decoding: request[..<end.lowerBound], as: UTF8.self))
            let page = "<!doctype html><meta charset=utf-8><title>Cloudtray</title><body style=\"font:17px -apple-system;text-align:center;padding-top:20vh\">\(answer.text)"
            let head = "HTTP/1.1 \(answer.status)\r\nContent-Type: text/html; charset=utf-8\r\nContent-Length: \(page.utf8.count)\r\nConnection: close\r\n\r\n"
            connection.send(content: Data((head + page).utf8), completion: .contentProcessed { _ in
                connection.cancel()
                if let result = answer.result { self.finish(result) }
            })
        }
    }

    /// The page to show, and the outcome when the request is the genuine answer to this sign-in.
    func answer(to requestLine: String) -> (status: String, text: String, result: Result<String, any Error>?) {
        let parts = requestLine.split(separator: " ")
        guard parts.count >= 2, parts[0] == "GET", let components = URLComponents(string: String(parts[1])), components.path == "/" else {
            return ("404 Not Found", "Not found", nil)
        }
        let values = Dictionary((components.queryItems ?? []).map { ($0.name, $0.value ?? "") }, uniquingKeysWith: { first, _ in first })
        // Any page can send the browser here; only the answer that carries our secret state counts.
        guard values["state"] == expectedState else { return ("400 Bad Request", "This is not the sign-in Cloudtray is waiting for.", nil) }
        if let code = values["code"], !code.isEmpty {
            return ("200 OK", "Signed in. You can close this page and return to Cloudtray.", .success(code))
        }
        let isRefused = values["error"] == "access_denied"
        return ("200 OK", "The sign-in was not completed. You can close this page.",
                .failure(StorageError(kind: .service, code: values["error"], message: isRefused ? "Access was not allowed in the browser."
                    : values["error_description"] ?? "The service refused the sign-in.")))
    }
}
