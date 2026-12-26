import Foundation
import StorageSigning

/// The OAuth client the user created for the app at the service.
public struct OAuthClient: Sendable, Hashable {
    public var id: String
    /// Optional: PKCE protects the sign-in of services that do not need it.
    public var secret: String

    public init(id: String, secret: String) {
        self.id = id
        self.secret = secret
    }
}

/// What a sign-in leaves behind. Kept in the Keychain as one secret (`storedValue`).
public struct OAuthTokens: Codable, Sendable, Hashable, CustomStringConvertible {
    public var refreshToken: String
    public var accessToken: String?
    public var expiresAt: Date?

    public init(refreshToken: String, accessToken: String? = nil, expiresAt: Date? = nil) {
        self.refreshToken = refreshToken
        self.accessToken = accessToken
        self.expiresAt = expiresAt
    }

    public init?(storedValue: String) {
        guard let tokens = try? JSONDecoder().decode(OAuthTokens.self, from: Data(storedValue.utf8)), !tokens.refreshToken.isEmpty else { return nil }
        self = tokens
    }

    public var storedValue: String { (try? JSONEncoder().encode(self)).map { String(decoding: $0, as: UTF8.self) } ?? "" }
    public var description: String { "OAuthTokens(<redacted>)" }
}

/// Requests to a service's token endpoint.
struct OAuthTokenEndpoint: Sendable {
    let service: OAuthService
    let client: OAuthClient
    let transport: any HTTPTransport

    private struct Answer: Decodable {
        var access_token: String?
        var refresh_token: String?
        var expires_in: Double?
        var error: String?
        var error_description: String?
    }

    func exchange(code: String, verifier: String, redirectURI: String) async throws -> OAuthTokens {
        let answer = try await request(["grant_type": "authorization_code", "code": code, "code_verifier": verifier, "redirect_uri": redirectURI])
        guard let refreshToken = answer.refresh_token else {
            throw StorageError.invalidResponse("The service did not allow lasting access (no refresh token). Sign in again.")
        }
        return tokens(answer, refreshToken: refreshToken)
    }

    func refresh(_ refreshToken: String) async throws -> OAuthTokens {
        let answer = try await request(["grant_type": "refresh_token", "refresh_token": refreshToken])
        // Some services replace the refresh token with every use.
        return tokens(answer, refreshToken: answer.refresh_token ?? refreshToken)
    }

    private func tokens(_ answer: Answer, refreshToken: String) -> OAuthTokens {
        OAuthTokens(refreshToken: refreshToken, accessToken: answer.access_token,
                    expiresAt: Date().addingTimeInterval(answer.expires_in ?? 3600))
    }

    private func request(_ fields: [String: String]) async throws -> Answer {
        var fields = fields
        fields["client_id"] = client.id
        if !client.secret.isEmpty { fields["client_secret"] = client.secret }
        let body = OAuthForm.encode(fields)
        let response = try await transport.send(HTTPRequest(
            method: "POST", url: service.tokenURL, headers: [.init("Content-Type", "application/x-www-form-urlencoded"), .init("Accept", "application/json")],
            body: Data(body.utf8)))
        let answer = try? JSONDecoder().decode(Answer.self, from: response.body)
        if response.isSuccess, let answer, answer.access_token != nil { return answer }
        if answer?.error == "invalid_grant" {
            throw StorageError(kind: .service, code: "SignInExpired",
                               message: "The sign-in has expired or was revoked. Open the account's settings and sign in again.", statusCode: 401)
        }
        let message = [answer?.error_description, answer?.error].compactMap { $0 }.first ?? "The service refused the sign-in."
        throw StorageError(kind: .service, code: answer?.error, message: message, statusCode: response.statusCode)
    }
}

enum OAuthForm {
    static func encode(_ fields: [String: String]) -> String {
        PercentEncoding.queryString(fields.sorted { $0.key < $1.key }.map { QueryParameter($0.key, $0.value) })
    }
}

/// Hands out a valid access token; parallel requests share one refresh.
actor OAuthTokenSource {
    private let endpoint: OAuthTokenEndpoint
    private var tokens: OAuthTokens
    private var refreshing: Task<OAuthTokens, any Error>?
    /// Called when the service replaced the refresh token: the old one may stop working, so the new one must be saved.
    private let onNewRefreshToken: @Sendable (OAuthTokens) -> Void

    init(endpoint: OAuthTokenEndpoint, tokens: OAuthTokens, onNewRefreshToken: @escaping @Sendable (OAuthTokens) -> Void) {
        self.endpoint = endpoint
        self.tokens = tokens
        self.onNewRefreshToken = onNewRefreshToken
    }

    /// - Parameter rejected: a token the service has just refused; never handed out again.
    func accessToken(rejected: String? = nil) async throws -> String {
        if let token = tokens.accessToken, token != rejected, let expiry = tokens.expiresAt, expiry.timeIntervalSinceNow > 60 { return token }
        let task: Task<OAuthTokens, any Error>
        if let refreshing {
            task = refreshing
        } else {
            let endpoint = endpoint
            let refreshToken = tokens.refreshToken
            task = Task { try await endpoint.refresh(refreshToken) }
            refreshing = task
        }
        do {
            let fresh = try await task.value
            if refreshing == task {
                refreshing = nil
                let isRotated = fresh.refreshToken != tokens.refreshToken
                tokens = fresh
                if isRotated { onNewRefreshToken(fresh) }
            }
            return fresh.accessToken ?? ""
        } catch {
            if refreshing == task { refreshing = nil }
            throw error
        }
    }
}
