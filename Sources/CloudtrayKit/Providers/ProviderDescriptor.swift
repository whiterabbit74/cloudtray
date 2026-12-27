import Foundation
import StorageKit
import StorageSigning

/// Everything the app has to know about a service outside `StorageKit`: how it is presented, how one signs in and how its
/// client is built. The list of services is `AccountKind`; its `descriptor` is an exhaustive switch, so a new case does not
/// compile until it has a descriptor.
public struct ProviderDescriptor: Sendable {
    public enum SignIn: Sendable {
        /// An access key and secret typed by the user, sent to an endpoint in a region.
        case accessKeys(AccessKeyPreset)
        /// Signing in on the service's website.
        case oauth(OAuthService)
        /// The user's own server: an address, a user name and a password or key (`ServerLogin`).
        case server
    }

    public var displayName: String
    public var symbolName: String
    public var signIn: SignIn
    /// The service tells how much space is used (`ObjectStorage.usage`), so the home screen may ask for it.
    public var reportsUsage = false
    /// Saves the account's session token when the service replaces it.
    public typealias SaveToken = @Sendable (String) -> Void
    /// Builds the client. Called for every connection, so it must not do any I/O.
    public var makeStorage: @Sendable (StorageAccount, SigningCredentials, @escaping SaveToken) throws -> any ObjectStorage

    public init(displayName: String, symbolName: String, signIn: SignIn,
                makeStorage: @escaping @Sendable (StorageAccount, SigningCredentials, @escaping SaveToken) throws -> any ObjectStorage) {
        self.displayName = displayName
        self.symbolName = symbolName
        self.signIn = signIn
        self.makeStorage = makeStorage
    }

    /// A service that is signed in to on its website.
    static func drive(_ displayName: String, symbolName: String, _ service: OAuthService,
                      make: @escaping @Sendable (OAuthClient, OAuthTokens, @escaping @Sendable (OAuthTokens) -> Void) -> any ObjectStorage) -> ProviderDescriptor {
        var descriptor = ProviderDescriptor(displayName: displayName, symbolName: symbolName, signIn: .oauth(service)) { _, credentials, saveToken in
            guard let tokens = credentials.sessionToken.flatMap(OAuthTokens.init(storedValue:)) else {
                throw StorageError(kind: .invalidRequest, code: "SignInExpired", message: "Open the account's settings and sign in.")
            }
            return make(OAuthClient(id: credentials.accessKeyID, secret: credentials.secretAccessKey), tokens) { saveToken($0.storedValue) }
        }
        descriptor.reportsUsage = true
        return descriptor
    }
}

/// Defaults of a service that is reached with an access key (every field stays editable in the account).
public struct AccessKeyPreset: Sendable {
    public var dialect: StorageProvider = .s3
    /// The user must type an endpoint (AWS and OSS derive it from the region).
    public var requiresEndpoint = true
    public var endpointPlaceholder = ""
    public var defaultEndpoint = ""
    public var defaultRegion = "us-east-1"
    public var defaultAddressing = AddressingStyle.path
    /// Common regions offered in the region picker (free text is always allowed).
    public var suggestedRegions = ["us-east-1"]
    /// New buckets can be created in any of the suggested regions.
    public var createsBucketsInAnyRegion = false
}

extension StorageAccount {
    /// The client for this account; read-only accounts are wrapped so that no change reaches the service.
    /// - Parameter saveToken: keeps a session token that the service replaced (see `AccountRepository.tokenSaver`).
    public func makeStorage(credentials: SigningCredentials, saveToken: @escaping ProviderDescriptor.SaveToken) throws -> any ObjectStorage {
        let storage = try kind.descriptor.makeStorage(self, credentials, saveToken)
        return isReadOnly ? ReadOnlyStorage(storage) : storage
    }
}
