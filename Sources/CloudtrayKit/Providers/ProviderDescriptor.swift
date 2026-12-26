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
    }

    public var displayName: String
    public var symbolName: String
    public var signIn: SignIn
    /// Builds the client. Called for every connection, so it must not do any I/O.
    public var makeStorage: @Sendable (StorageAccount, SigningCredentials) throws -> any ObjectStorage

    public init(displayName: String, symbolName: String, signIn: SignIn,
                makeStorage: @escaping @Sendable (StorageAccount, SigningCredentials) throws -> any ObjectStorage) {
        self.displayName = displayName
        self.symbolName = symbolName
        self.signIn = signIn
        self.makeStorage = makeStorage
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
    public func makeStorage(credentials: SigningCredentials) throws -> any ObjectStorage {
        let storage = try kind.descriptor.makeStorage(self, credentials)
        return isReadOnly ? ReadOnlyStorage(storage) : storage
    }
}
