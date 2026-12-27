import Foundation
import StorageKit

/// Whether (and how) AI clients may use an account through the MCP server.
public enum MCPAccess: String, Codable, CaseIterable, Identifiable, Sendable, Comparable {
    case disabled
    case readOnly
    case readWrite

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .disabled: "Off"
        case .readOnly: "Read-only"
        case .readWrite: "Read & write"
        }
    }

    private var rank: Int {
        switch self {
        case .disabled: 0
        case .readOnly: 1
        case .readWrite: 2
        }
    }

    public static func < (lhs: MCPAccess, rhs: MCPAccess) -> Bool { lhs.rank < rhs.rank }
}

public enum AccountColor: String, Codable, CaseIterable, Identifiable, Sendable {
    case none, red, orange, yellow, green, mint, teal, cyan, blue, indigo, purple, pink, gray
    public var id: String { rawValue }
}

/// How an account signs in to a server of one's own. The address is the account's `endpoint`, the user name its
/// `accessKeyID`, and the password (or the key's passphrase) its secret.
public struct ServerLogin: Codable, Hashable, Sendable {
    public var usesKey = false
    /// Empty: the keys that `ssh` finds by itself.
    public var keyFile = ""
    /// The only folder to show; empty for the home folder and the whole server.
    public var folder = ""
    /// `known_hosts` lines the user has confirmed.
    public var hostKeys: [String] = []

    public init() {}
}

/// Which service an account talks to. Presets only choose sensible defaults; every field stays editable.
public enum AccountKind: String, Codable, CaseIterable, Identifiable, Sendable {
    case amazonS3
    case minio
    case cloudflareR2
    case cephRGW
    case wasabi
    case tencentCOS
    case otherS3
    case alibabaOSS
    case googleDrive
    case yandexDisk
    case sftp

    public var id: String { rawValue }

    public var descriptor: ProviderDescriptor {
        switch self {
        case .amazonS3: .amazonS3
        case .minio: .minio
        case .cloudflareR2: .cloudflareR2
        case .cephRGW: .cephRGW
        case .wasabi: .wasabi
        case .tencentCOS: .tencentCOS
        case .otherS3: .otherS3
        case .alibabaOSS: .alibabaOSS
        case .googleDrive: .googleDrive
        case .yandexDisk: .yandexDisk
        case .sftp: .sftp
        }
    }

    public var displayName: String { descriptor.displayName }
    public var symbolName: String { descriptor.symbolName }

    /// Presets of services reached with an access key.
    public var accessKeys: AccessKeyPreset? {
        if case let .accessKeys(preset) = descriptor.signIn { preset } else { nil }
    }

    /// Set for services that are signed in to on their website.
    public var oauth: OAuthService? {
        if case let .oauth(service) = descriptor.signIn { service } else { nil }
    }

    /// The user's own server, reached by address and user name.
    public var isServer: Bool {
        if case .server = descriptor.signIn { true } else { false }
    }

    /// The object-store API the service speaks (`nil` for services with their own API).
    public var provider: StorageProvider? { accessKeys?.dialect }
}

/// A saved storage account. Never contains secrets: the secret access key and session token live in a
/// `SecretStore` (the Keychain).
public struct StorageAccount: Codable, Identifiable, Hashable, Sendable {
    public static let defaultPartSizeMiB = 8

    public var id: UUID
    public var name: String
    public var color: AccountColor
    public var isFavorite: Bool
    public var kind: AccountKind
    /// Empty for AWS / OSS region-derived endpoints.
    public var endpoint: String
    public var region: String
    public var addressing: AddressingStyle
    public var ossEndpointKind: OSSEndpointKind
    public var ossSignatureVersion: OSSSignatureVersion
    /// OSS: `endpoint` is a custom domain bound to `customDomainBucket`.
    public var usesCustomDomain: Bool
    public var customDomainBucket: String
    public var listAPIVersion: ListAPIVersion
    public var accessKeyID: String
    public var defaultBucket: String
    /// Refuse every operation that changes data.
    public var isReadOnly: Bool
    public var server = ServerLogin()
    public var partSizeMiB: Int
    /// AI access through the MCP server (off unless the user opts in).
    public var mcpAccess: MCPAccess
    /// Mounted as a disk whenever the app runs, so it is in Finder's sidebar.
    public var isDisk = false
    public var createdAt: Date
    public var lastConnectedAt: Date?

    public init(id: UUID = UUID(), kind: AccountKind, name: String = "", accessKeyID: String = "", color: AccountColor = .cyan) {
        self.id = id
        self.name = name
        self.color = color
        isFavorite = false
        self.kind = kind
        let preset = kind.accessKeys
        endpoint = preset?.defaultEndpoint ?? ""
        region = preset?.defaultRegion ?? ""
        addressing = preset?.defaultAddressing ?? .virtualHosted
        ossEndpointKind = .public
        ossSignatureVersion = .v4
        usesCustomDomain = false
        customDomainBucket = ""
        listAPIVersion = .automatic
        self.accessKeyID = accessKeyID
        defaultBucket = ""
        isReadOnly = false
        partSizeMiB = Self.defaultPartSizeMiB
        mcpAccess = .disabled
        createdAt = Date()
        lastConnectedAt = nil
    }

    enum CodingKeys: String, CodingKey {
        case id, name, color, isFavorite, kind, endpoint, region, addressing, ossEndpointKind, ossSignatureVersion, usesCustomDomain,
             customDomainBucket, listAPIVersion, accessKeyID, defaultBucket, isReadOnly, server, partSizeMiB, mcpAccess, isDisk, createdAt, lastConnectedAt
    }

    /// Lenient decoding: fields added in later versions fall back to the preset defaults.
    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let kind = try container.decode(AccountKind.self, forKey: .kind)
        self.init(id: try container.decode(UUID.self, forKey: .id), kind: kind)
        name = try container.decodeIfPresent(String.self, forKey: .name) ?? ""
        color = (try? container.decodeIfPresent(AccountColor.self, forKey: .color)) ?? .cyan
        isFavorite = try container.decodeIfPresent(Bool.self, forKey: .isFavorite) ?? false
        endpoint = try container.decodeIfPresent(String.self, forKey: .endpoint) ?? endpoint
        region = try container.decodeIfPresent(String.self, forKey: .region) ?? region
        addressing = (try? container.decodeIfPresent(AddressingStyle.self, forKey: .addressing)) ?? addressing
        ossEndpointKind = (try? container.decodeIfPresent(OSSEndpointKind.self, forKey: .ossEndpointKind)) ?? .public
        ossSignatureVersion = (try? container.decodeIfPresent(OSSSignatureVersion.self, forKey: .ossSignatureVersion)) ?? .v4
        usesCustomDomain = try container.decodeIfPresent(Bool.self, forKey: .usesCustomDomain) ?? false
        customDomainBucket = try container.decodeIfPresent(String.self, forKey: .customDomainBucket) ?? ""
        listAPIVersion = (try? container.decodeIfPresent(ListAPIVersion.self, forKey: .listAPIVersion)) ?? .automatic
        accessKeyID = try container.decodeIfPresent(String.self, forKey: .accessKeyID) ?? ""
        defaultBucket = try container.decodeIfPresent(String.self, forKey: .defaultBucket) ?? ""
        isReadOnly = try container.decodeIfPresent(Bool.self, forKey: .isReadOnly) ?? false
        server = (try? container.decodeIfPresent(ServerLogin.self, forKey: .server)) ?? ServerLogin()
        partSizeMiB = try container.decodeIfPresent(Int.self, forKey: .partSizeMiB) ?? Self.defaultPartSizeMiB
        mcpAccess = (try? container.decodeIfPresent(MCPAccess.self, forKey: .mcpAccess)) ?? .disabled
        isDisk = try container.decodeIfPresent(Bool.self, forKey: .isDisk) ?? false
        createdAt = try container.decodeIfPresent(Date.self, forKey: .createdAt) ?? Date()
        lastConnectedAt = try container.decodeIfPresent(Date.self, forKey: .lastConnectedAt)
    }

    public var displayName: String {
        let trimmed = name.trimmingCharacters(in: .whitespaces)
        if !trimmed.isEmpty { return trimmed }
        if kind.isServer, let host = SSHServer.parse(endpoint)?.host { return host }
        guard let preset = kind.accessKeys else { return kind.displayName }
        return preset.requiresEndpoint ? (StorageEndpoint(string: endpoint)?.host ?? kind.displayName) : "\(kind.displayName) · \(region)"
    }

    /// One-line description for lists: endpoint (or region) and access key.
    public var summary: String {
        var parts = [effectiveEndpointDescription]
        if !accessKeyID.isEmpty { parts.append(kind.isServer ? accessKeyID : Self.mask(accessKeyID)) }
        return parts.joined(separator: " · ")
    }

    static func mask(_ key: String) -> String {
        key.count > 8 ? String(key.prefix(4)) + "…" + String(key.suffix(4)) : key
    }

    /// The endpoint requests go to (before per-bucket region routing), or the service's name when it has only one.
    public var effectiveEndpointDescription: String {
        if kind.isServer { return endpoint.trimmingCharacters(in: .whitespaces) }
        guard let provider = kind.provider else { return kind.displayName }
        if let parsed = StorageEndpoint(string: endpoint), !endpoint.trimmingCharacters(in: .whitespaces).isEmpty {
            return parsed.description
        }
        switch provider {
        case .s3:
            let region = region.isEmpty ? "us-east-1" : region
            return region.hasPrefix("cn-") ? "https://s3.\(region).amazonaws.com.cn" : "https://s3.\(region).amazonaws.com"
        case .oss:
            let region = region.isEmpty ? "cn-hangzhou" : region
            switch ossEndpointKind {
            case .public: return "https://oss-\(region).aliyuncs.com"
            case .internal: return "https://oss-\(region)-internal.aliyuncs.com"
            case .accelerate: return "https://oss-accelerate.aliyuncs.com"
            }
        }
    }

    /// Without a secret there is nothing to connect with. Drives need their sign-in instead, and keys may have no passphrase.
    public var needsSecret: Bool { kind.oauth == nil && !(kind.isServer && server.usesKey) }

    /// The connection of an account on the user's own server; nil while its fields make no sense.
    public func sshServer(secret: String) -> SSHServer? {
        SSHServer(address: endpoint, user: accessKeyID.trimmingCharacters(in: .whitespaces),
                  authentication: server.usesKey ? .key(file: server.keyFile.isEmpty ? nil : server.keyFile) : .password,
                  secret: secret, hostKeys: server.hostKeys)
    }

    /// Problems that prevent connecting, for inline form validation.
    public var validationErrors: [String] {
        var errors: [String] = []
        if kind.isServer {
            if endpoint.trimmingCharacters(in: .whitespaces).isEmpty { return ["Enter the server's address"] }
            return sshServer(secret: "") == nil ? ["The address or the user name is not valid"] : []
        }
        guard let preset = kind.accessKeys else {
            return accessKeyID.trimmingCharacters(in: .whitespaces).isEmpty ? ["Enter the OAuth client ID"] : []
        }
        let trimmedEndpoint = endpoint.trimmingCharacters(in: .whitespaces)
        if preset.requiresEndpoint, trimmedEndpoint.isEmpty {
            errors.append("Enter the endpoint URL")
        } else if !trimmedEndpoint.isEmpty, StorageEndpoint(string: trimmedEndpoint) == nil {
            errors.append("The endpoint is not a valid http(s) URL")
        }
        if region.trimmingCharacters(in: .whitespaces).isEmpty { errors.append("Enter the region") }
        if accessKeyID.trimmingCharacters(in: .whitespaces).isEmpty { errors.append("Enter the access key ID") }
        if kind.provider == .oss, usesCustomDomain {
            if trimmedEndpoint.isEmpty { errors.append("Enter the custom domain") }
            if customDomainBucket.trimmingCharacters(in: .whitespaces).isEmpty { errors.append("Enter the bucket bound to the custom domain") }
        }
        if !(5...Self.maximumPartSizeMiB).contains(partSizeMiB) { errors.append("Part size must be between 5 and \(Self.maximumPartSizeMiB) MiB") }
        return errors
    }

    public struct ConfigurationError: Error, LocalizedError, Sendable {
        public let messages: [String]
        public var errorDescription: String? { messages.joined(separator: "\n") }
    }

    /// Connection settings of an object store.
    public func storageConfiguration() throws -> StorageConfiguration {
        guard let provider = kind.provider else { throw ConfigurationError(messages: ["\(kind.displayName) is not an object store"]) }
        let errors = validationErrors.filter { $0 != "Enter the access key ID" }
        guard errors.isEmpty else { throw ConfigurationError(messages: errors) }
        let trimmedEndpoint = endpoint.trimmingCharacters(in: .whitespaces)
        let parsedEndpoint = trimmedEndpoint.isEmpty ? nil : StorageEndpoint(string: trimmedEndpoint)
        return StorageConfiguration(provider: provider, endpoint: parsedEndpoint, region: region.trimmingCharacters(in: .whitespaces),
                                    addressing: addressing, ossEndpointKind: ossEndpointKind,
                                    customDomainBucket: provider == .oss && usesCustomDomain ? customDomainBucket.trimmingCharacters(in: .whitespaces) : nil,
                                    ossSignatureVersion: ossSignatureVersion, listAPIVersion: listAPIVersion)
    }

    public var partSizeBytes: Int64 { Int64(min(max(partSizeMiB, 5), Self.maximumPartSizeMiB)) << 20 }

    /// Parts are held in memory while uploading; this keeps them comfortably bounded.
    public static let maximumPartSizeMiB = 512

    /// Three-way merge for saving an editor draft: fields the user changed (`edited` vs `base`) win; every other
    /// field keeps its newest stored value (`latest`), so changes made elsewhere (AI access, favourites, last use)
    /// are not reverted by a stale draft.
    public static func merged(base: StorageAccount, edited: StorageAccount, latest: StorageAccount) -> StorageAccount {
        var result = latest
        func take<Value: Equatable>(_ keyPath: WritableKeyPath<StorageAccount, Value>) {
            if edited[keyPath: keyPath] != base[keyPath: keyPath] { result[keyPath: keyPath] = edited[keyPath: keyPath] }
        }
        take(\.name)
        take(\.color)
        take(\.isFavorite)
        take(\.kind)
        take(\.endpoint)
        take(\.region)
        take(\.addressing)
        take(\.ossEndpointKind)
        take(\.ossSignatureVersion)
        take(\.usesCustomDomain)
        take(\.customDomainBucket)
        take(\.listAPIVersion)
        take(\.accessKeyID)
        take(\.defaultBucket)
        take(\.isReadOnly)
        take(\.server)
        take(\.partSizeMiB)
        take(\.mcpAccess)
        return result
    }
}
