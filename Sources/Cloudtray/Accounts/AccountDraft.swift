import AppKit
import CloudtrayKit
import Foundation
import Observation
import StorageKit
import StorageSigning

/// Editable copy of an account plus its secrets, with "Test connection".
@MainActor
@Observable
final class AccountDraft {
    enum TestState: Equatable {
        case idle
        case running
        case succeeded(String)
        case failed(String)
    }

    /// A server whose key the user has to confirm before anything is sent to it.
    struct UnconfirmedServer {
        let keys: [SSHServer.HostKey]
        /// Another key was trusted before.
        let isChanged: Bool
        /// Whom the keys belong to: the address may be edited while the question is shown.
        let endpoint: String
        let onSuccess: (() -> Void)?
    }

    let accountID: UUID?
    /// The stored account when the editor opened (for three-way merging on save).
    let base: StorageAccount
    var account: StorageAccount
    var secretAccessKey: String
    var sessionToken: String
    var testState: TestState = .idle
    var unconfirmedServer: UnconfirmedServer?
    private var testTask: Task<Void, Never>?
    private(set) var isSigningIn = false
    private var signInTask: Task<Void, Never>?
    private let repository: AccountRepository
    /// The token as last read from or written to the Keychain.
    private var storedToken: String

    init(account existing: StorageAccount?, store: AccountStore, kind: AccountKind = .amazonS3) {
        repository = store.repository
        accountID = existing?.id
        let initial = existing ?? StorageAccount(kind: kind)
        base = initial
        account = initial
        secretAccessKey = existing.flatMap(store.secretAccessKey(for:)) ?? ""
        let token = existing.flatMap(store.sessionToken(for:)) ?? ""
        sessionToken = token
        storedToken = token
    }

    /// Switches provider preset, keeping name, colour and keys but resetting provider-specific defaults.
    func apply(kind: AccountKind) {
        guard kind != account.kind else { return }
        // Keys carry over between object stores only: a secret of one service must never be sent to another.
        let keepsKeys = kind.accessKeys != nil && account.kind.accessKeys != nil
        if !keepsKeys {
            secretAccessKey = ""
            sessionToken = ""
        }
        var updated = StorageAccount(id: account.id, kind: kind, name: account.name, accessKeyID: keepsKeys ? account.accessKeyID : "",
                                     color: account.color)
        updated.isFavorite = account.isFavorite
        updated.isReadOnly = account.isReadOnly
        updated.createdAt = account.createdAt
        updated.lastConnectedAt = account.lastConnectedAt
        updated.partSizeMiB = account.partSizeMiB
        account = updated
        testState = .idle
        cancelSignIn()
    }

    /// A sign-in belongs to the client it was made with.
    func changeClient(id: String) {
        guard id != account.accessKeyID else { return }
        account.accessKeyID = id
        sessionToken = ""
        cancelSignIn()
    }

    var validationErrors: [String] {
        var errors = account.validationErrors
        if account.kind.oauth != nil {
            if sessionToken.isEmpty { errors.append("Sign in to connect") }
        } else if secretAccessKey.trimmingCharacters(in: .whitespaces).isEmpty {
            if account.needsSecret { errors.append(account.kind.isServer ? "Enter the password" : "Enter the secret access key") }
        }
        return errors
    }

    var isValid: Bool { validationErrors.isEmpty }

    var credentials: SigningCredentials {
        SigningCredentials(accessKeyID: account.accessKeyID.trimmingCharacters(in: .whitespaces),
                           // Spaces around a password can be part of it.
                           secretAccessKey: secretAccessKey.trimmingCharacters(in: account.kind.isServer ? .newlines : .whitespacesAndNewlines),
                           sessionToken: sessionToken.trimmingCharacters(in: .whitespacesAndNewlines))
    }

    /// Whether the user changed any field since the editor opened.
    var hasEdits: Bool { account != base }

    /// The token to save. An untouched one is read again: a connection may have renewed it since the editor opened.
    var tokenToSave: String? {
        sessionToken == storedToken ? repository.sessionToken(for: account) ?? credentials.sessionToken : credentials.sessionToken
    }

    func didSave() { storedToken = sessionToken }

    /// The account to save: the user's edits applied on top of the newest stored version.
    func accountToSave(latest: StorageAccount?) -> StorageAccount {
        guard let latest else { return normalizedAccount() }
        return StorageAccount.merged(base: base, edited: normalizedAccount(), latest: latest)
    }

    func normalizedAccount() -> StorageAccount {
        var normalized = account
        normalized.name = account.name.trimmingCharacters(in: .whitespaces)
        normalized.endpoint = account.endpoint.trimmingCharacters(in: .whitespaces)
        normalized.region = account.region.trimmingCharacters(in: .whitespaces)
        normalized.accessKeyID = account.accessKeyID.trimmingCharacters(in: .whitespaces)
        normalized.defaultBucket = account.defaultBucket.trimmingCharacters(in: .whitespaces)
        normalized.customDomainBucket = account.customDomainBucket.trimmingCharacters(in: .whitespaces)
        normalized.server.folder = account.server.folder.trimmingCharacters(in: .whitespaces)
        return normalized
    }

    /// Confirmed keys belong to the address they were seen at.
    func changeServer(address: String) {
        guard address != account.endpoint else { return }
        account.endpoint = address
        account.server.hostKeys = []
    }

    /// The passphrase of a key must not reach the server as a password.
    func changeServerSignIn(usesKey: Bool) {
        guard usesKey != account.server.usesKey else { return }
        account.server.usesKey = usesKey
        secretAccessKey = ""
    }

    /// - Parameter onSuccess: called when the connection works.
    func test(onSuccess: (() -> Void)? = nil) {
        testTask?.cancel()
        let account = normalizedAccount()
        let credentials = credentials
        let isStoredToken = credentials.sessionToken == repository.sessionToken(for: account)
        let saveStored = repository.tokenSaver(for: account)
        let saveToken: ProviderDescriptor.SaveToken = { [weak self] token in
            if isStoredToken { saveStored(token) }
            Task { @MainActor in
                if self?.sessionToken == credentials.sessionToken { self?.sessionToken = token }
            }
        }
        testState = .running
        testTask = Task {
            do {
                let opened = try await AccountOpener.open(account: account, credentials: credentials, saveToken: saveToken)
                guard !Task.isCancelled else { return }
                var message = "Connected to \(account.effectiveEndpointDescription)"
                if account.kind.accessKeys != nil { message += " · \(opened.buckets.count.formatted()) bucket\(opened.buckets.count == 1 ? "" : "s")" }
                if account.kind.provider == .s3 { message += " · region \(account.region)" }
                if account.kind.accessKeys != nil, credentials.isTemporary { message += " · temporary credentials" }
                testState = .succeeded(message)
                onSuccess?()
            } catch let error as StorageError where [SSHServer.unknownHostKey, SSHServer.hostKeyChanged].contains(error.code) {
                await askAboutServer(account, credentials, isChanged: error.code == SSHServer.hostKeyChanged, onSuccess: onSuccess)
            } catch {
                guard !Task.isCancelled else { return }
                testState = .failed(describe(error))
            }
        }
    }

    private func askAboutServer(_ account: StorageAccount, _ credentials: SigningCredentials, isChanged: Bool, onSuccess: (() -> Void)?) async {
        do {
            let keys = try await account.sshServer(secret: "")?.fetchHostKeys() ?? []
            guard !Task.isCancelled else { return }
            testState = .idle
            unconfirmedServer = UnconfirmedServer(keys: keys, isChanged: isChanged, endpoint: account.endpoint, onSuccess: onSuccess)
        } catch {
            guard !Task.isCancelled else { return }
            testState = .failed(describe(error))
        }
    }

    func trust(_ server: UnconfirmedServer) {
        guard normalizedAccount().endpoint == server.endpoint else { return }
        account.server.hostKeys = server.keys.map(\.line)
        test(onSuccess: server.onSuccess)
    }

    /// Signs in on the service's website; the tokens are saved to the Keychain with the account.
    func signIn() {
        guard let service = account.kind.oauth else { return }
        signInTask?.cancel()
        let kind = account.kind
        let client = OAuthClient(id: credentials.accessKeyID, secret: credentials.secretAccessKey)
        isSigningIn = true
        testState = .idle
        signInTask = Task {
            do {
                let tokens = try await OAuthSignIn(service: service, client: client).run { url in
                    _ = await MainActor.run { NSWorkspace.shared.open(url) }
                }
                guard !Task.isCancelled, account.kind == kind else { return }
                sessionToken = tokens.storedValue
                isSigningIn = false
                NSApp.activate()
                test()
            } catch {
                guard !Task.isCancelled else { return }
                isSigningIn = false
                testState = .failed(describe(error))
            }
        }
    }

    func cancelSignIn() {
        signInTask?.cancel()
        signInTask = nil
        isSigningIn = false
    }

    func cancelTest() {
        testTask?.cancel()
        testTask = nil
        testState = .idle
    }
}
