import CloudtrayKit
import Foundation
import Observation
import StorageKit
import StorageSigning

/// Connects an account.
enum AccountOpener {
    struct Opened: Sendable {
        let storage: any ObjectStorage
        let buckets: [BucketInfo]
    }

    /// Connects by listing buckets; when listing is denied but a default bucket is set, checks that bucket instead.
    static func open(account: StorageAccount, credentials: SigningCredentials, saveToken: @escaping ProviderDescriptor.SaveToken) async throws -> Opened {
        let storage = try account.makeStorage(credentials: credentials, saveToken: saveToken)
        do {
            let buckets = try await storage.listBuckets()
            return Opened(storage: storage, buckets: buckets)
        } catch let error as StorageError where error.isAccessDenied && !account.defaultBucket.isEmpty {
            try await storage.headBucket(account.defaultBucket)
            return Opened(storage: storage, buckets: [BucketInfo(name: account.defaultBucket)])
        }
    }
}

/// What a window opened by this process connects with. Kept in memory only (see `WindowHandoff`).
struct WindowConnection {
    let account: StorageAccount
    let credentials: SigningCredentials
}

struct Toast: Equatable, Identifiable {
    let id = UUID()
    let message: String
    let isError: Bool
}

/// State of one window: the place it shows, the way there, and a connection to every storage opened in it.
@MainActor
@Observable
final class WindowSession {
    enum Sheet: Identifiable {
        case account(AccountDraft)
        case importCredentials
        case createBucket(WorkspaceModel)
        case deleteBucket(WorkspaceModel, BucketInfo)
        case bucketSettings(WorkspaceModel, String)

        var id: String {
            switch self {
            case .account: "account"
            case .importCredentials: "import"
            case .createBucket: "create"
            case let .deleteBucket(_, bucket): "delete-" + bucket.name
            case let .bucketSettings(_, bucket): "settings-" + bucket
            }
        }
    }

    private(set) var history = NavigationHistory(start: .home)
    private(set) var workspaces: [UUID: WorkspaceModel] = [:]
    /// Why a storage could not be connected.
    private(set) var connectErrors: [UUID: String] = [:]
    var sheet: Sheet?
    /// Export or import of connections, shown as a sheet over whatever the window shows.
    var connectionTransfer: ConnectionTransferRequest?
    var showInspector = true
    var showTransfers = false
    /// Files that would be replaced: the user decides.
    var conflict: KeyConflict?
    /// Progress text while an operation is being prepared (cancellable).
    private(set) var busyMessage: String?
    private var busyTask: Task<Void, Never>?
    private(set) var toast: Toast?
    let tree = StorageTree()

    let store: AccountStore
    /// Accounts that are not saved (launch arguments).
    private var unsavedAccounts: [StorageAccount] = []
    private var connecting: [UUID: Task<WorkspaceModel?, Never>] = [:]
    private var toastTask: Task<Void, Never>?
    /// Shared by every window of this process: hands accounts and credentials to the windows they open.
    private let handoff: WindowHandoff<WindowConnection>

    init(store: AccountStore, handoff: WindowHandoff<WindowConnection>) {
        self.store = store
        self.handoff = handoff
        tree.window = self
    }

    // MARK: Storages

    /// Everything on the home screen, favourites first.
    var accounts: [StorageAccount] {
        (unsavedAccounts + store.accounts).sorted {
            $0.isFavorite != $1.isFavorite ? $0.isFavorite : $0.displayName.localizedStandardCompare($1.displayName) == .orderedAscending
        }
    }

    func account(id: UUID) -> StorageAccount? { store.account(id: id) ?? unsavedAccounts.first { $0.id == id } }
    func isConnecting(_ id: UUID) -> Bool { connecting[id] != nil }

    /// The connection to an account, made when there is none yet.
    /// - Parameter credentials: used by launch arguments and new windows; never persisted.
    @discardableResult
    func connect(_ account: StorageAccount, credentials override: SigningCredentials? = nil) async -> WorkspaceModel? {
        let id = account.id
        if let workspace = workspaces[id] { return workspace }
        if let running = connecting[id] { return await running.value }
        connectErrors[id] = nil
        guard let credentials = override ?? storedCredentials(for: account) else { return nil }
        if self.account(id: id) == nil { unsavedAccounts.append(account) }
        let task = Task { () -> WorkspaceModel? in
            do {
                let opened = try await AccountOpener.open(account: account, credentials: credentials, saveToken: store.repository.tokenSaver(for: account))
                guard !Task.isCancelled else { return nil }
                connecting[id] = nil
                store.markConnected(id)
                // Only saved accounts can be connected again, so only their transfers are kept.
                let transferStore = store.account(id: id).map { TransferStore(directory: store.repository.directory, account: $0) }
                let workspace = WorkspaceModel(account: account, credentials: credentials, storage: opened.storage, buckets: opened.buckets,
                                               transferStore: transferStore, window: self)
                workspaces[id] = workspace
                AppServices.shared.usage.refresh(workspace)
                return workspace
            } catch {
                guard !Task.isCancelled else { return nil }
                connecting[id] = nil
                connectErrors[id] = describe(error)
                return nil
            }
        }
        connecting[id] = task
        return await task.value
    }

    /// Connects the drives, so the home screen can tell how much space they have.
    func connectForUsage() {
        guard !SnapshotTool.isRequested else { return } // Pictures show the remembered space.
        for account in accounts where account.kind.descriptor.reportsUsage && workspaces[account.id] == nil && connectErrors[account.id] == nil {
            Task { await connect(account) }
        }
    }

    private func storedCredentials(for account: StorageAccount) -> SigningCredentials? {
        if let credentials = store.repository.credentials(for: account) { return credentials }
        connectErrors[account.id] = account.kind.oauth == nil ? "No \(account.kind.isServer ? "password" : "secret access key") is stored for “\(account.displayName)”. Edit the storage and enter it."
            : "“\(account.displayName)” is not signed in. Edit the storage and sign in."
        return nil
    }

    /// Ends the connection to one storage. Also stops a connect in progress.
    func disconnect(_ id: UUID) {
        connecting.removeValue(forKey: id)?.cancel()
        if workspaces[id] != nil { cancelBusy() }
        workspaces.removeValue(forKey: id)?.shutdown()
        connectErrors[id] = nil
        tree.forget(id)
        if place.accountID == id { go(to: .home) }
    }

    /// The window was closed.
    func disconnectAll() {
        cancelBusy()
        for id in Set(workspaces.keys).union(connecting.keys) { disconnect(id) }
    }

    func hasActiveTransfers(_ id: UUID? = nil) -> Bool {
        workspaces.contains { (id == nil || $0.key == id) && $0.value.transfers.activeCount > 0 }
    }

    /// Asks first when that would interrupt transfers.
    func confirmDisconnect(_ id: UUID, action: String) -> Bool {
        LiveTransfers.confirmInterrupting(workspaces[id].map { [$0.transfers] } ?? [], action: action)
    }

    // MARK: Places

    var place: StoragePlace { history.current }
    /// The storage the window shows, once it is connected.
    var workspace: WorkspaceModel? { place.accountID.flatMap { workspaces[$0] } }
    /// The browser of the folder the window shows.
    var browser: BrowserModel? {
        guard case let .folder(_, bucket, _) = place, let browser = workspace?.browser, browser.bucket == bucket else { return nil }
        return browser
    }

    /// The place above the current one (a drive's root is directly below home).
    var enclosingPlace: StoragePlace? {
        guard let parent = place.parent else { return nil }
        if case .storage = parent, workspace?.onlyBucket != nil { return .home }
        return parent
    }

    func go(to place: StoragePlace) {
        history.visit(place)
        arrive()
    }

    func goBack() { if history.goBack() != nil { arrive() } }
    func goForward() { if history.goForward() != nil { arrive() } }
    func goUp() { if let place = enclosingPlace { go(to: place) } }

    /// The browser already shows `place`.
    func didVisit(_ place: StoragePlace) {
        guard place.accountID == self.place.accountID else { return }
        history.visit(place)
        tree.reveal(place)
    }

    /// Shows the current place, connecting its storage first.
    func arrive() {
        guard let id = place.accountID else { return }
        guard let workspace = workspaces[id] else {
            guard let account = account(id: id) else { return go(to: .home) }
            Task { if await connect(account) != nil, place.accountID == id { arrive() } }
            return
        }
        defer { tree.reveal(place) }
        switch place {
        case .home: break
        case .storage:
            guard let bucket = workspace.onlyBucket else { return }
            history.replaceCurrent(with: .folder(id, bucket: bucket, prefix: ""))
            workspace.show(bucket: bucket, prefix: "")
        case let .folder(_, bucket, prefix): workspace.show(bucket: bucket, prefix: prefix)
        }
    }

    // MARK: Windows

    /// Connects a window opened by a request with the account and credentials handed to it, and returns `true`.
    /// Only requests made by this process have them: for a window that macOS restores from an earlier run this returns
    /// `false` and the window is treated like a new, empty one.
    func connect(_ request: WindowRequest) -> Bool {
        guard let connection = handoff.take(request) else { return false }
        Task {
            // Even when connecting fails: the storage's page tells why.
            await connect(connection.account, credentials: connection.credentials)
            go(to: .storage(connection.account.id))
        }
        return true
    }

    /// A request for another window that shows a storage, with the credentials in use here or, before it is connected, the
    /// saved ones. When they are missing the storage shows why, and no window opens.
    func windowRequest(for id: UUID) -> WindowRequest? {
        guard let account = account(id: id), let credentials = workspaces[id]?.credentials ?? storedCredentials(for: account) else { return nil }
        return handoff.request(for: id, payload: WindowConnection(account: account, credentials: credentials))
    }

    // MARK: Preparing operations

    /// Runs `body` with a cancellable "busy" message (counting objects etc.).
    func runBusy(_ message: String, _ body: @escaping @MainActor () async throws -> Void) {
        busyTask?.cancel()
        busyMessage = message
        busyTask = Task {
            do {
                try await body()
            } catch {
                let wrapped = StorageError.wrap(error)
                if !wrapped.isCancellation { showToast(wrapped.description, isError: true) }
            }
            // A cancelled operation must not hide the message of the one that replaced it.
            if !Task.isCancelled { busyMessage = nil }
        }
    }

    func cancelBusy() {
        busyTask?.cancel()
        busyMessage = nil
    }

    func updateBusy(_ message: String) { if busyMessage != nil, !Task.isCancelled { busyMessage = message } }

    // MARK: Notifications

    func showToast(_ message: String, isError: Bool = false) {
        toast = Toast(message: message, isError: isError)
        toastTask?.cancel()
        toastTask = Task {
            try? await Task.sleep(nanoseconds: isError ? 6_000_000_000 : 3_000_000_000)
            guard !Task.isCancelled else { return }
            toast = nil
        }
    }
}

/// User-facing text for any error.
func describe(_ error: any Error) -> String {
    if let error = error as? StorageError { return error.description }
    if let error = error as? any LocalizedError, let description = error.errorDescription { return description }
    return error.localizedDescription
}
