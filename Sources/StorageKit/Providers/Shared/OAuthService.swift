import Foundation

/// The OAuth 2 endpoints and rules of a service that is signed in to on its website.
public struct OAuthService: Sendable, Hashable {
    public var authorizationURL: URL
    public var tokenURL: URL
    public var scopes: [String]
    /// Extra parameters of the authorization page.
    public var authorizationParameters: [String: String]
    /// Loopback port the browser returns to; `nil` lets the system choose (services that accept any port).
    public var redirectPort: UInt16?
    /// The token endpoint insists on the client secret.
    public var needsClientSecret: Bool
    /// Where the user creates the OAuth client, and how, in a few words.
    public var clientSetupURL: URL
    public var clientSetupHint: String

    public init(authorizationURL: URL, tokenURL: URL, scopes: [String], authorizationParameters: [String: String] = [:],
                redirectPort: UInt16? = nil, needsClientSecret: Bool = false, clientSetupURL: URL, clientSetupHint: String) {
        self.authorizationURL = authorizationURL
        self.tokenURL = tokenURL
        self.scopes = scopes
        self.authorizationParameters = authorizationParameters
        self.redirectPort = redirectPort
        self.needsClientSecret = needsClientSecret
        self.clientSetupURL = clientSetupURL
        self.clientSetupHint = clientSetupHint
    }

    /// Where the browser returns to after the sign-in.
    public func redirectURI(port: UInt16) -> String { "http://127.0.0.1:\(port)/" }
}
