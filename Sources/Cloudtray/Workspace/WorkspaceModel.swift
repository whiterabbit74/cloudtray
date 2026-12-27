import CloudtrayKit
import Foundation
import Observation
import StorageKit
import StorageSigning

/// One connected account in one window: buckets, the open bucket's browser and transfers.
@MainActor
@Observable
final class WorkspaceModel {
    let account: StorageAccount
    /// The credentials this window connected with, kept in memory only so another window can reuse them
    /// (New Window with This Connection) when they are not in the Keychain.
    let credentials: SigningCredentials
    let storage: any ObjectStorage
    let transfers: TransfersModel
    /// Files dragged out of the app.
    let promises = PromisedFiles()

    private(set) var buckets: [BucketInfo]
    private(set) var isLoadingBuckets = false
    private(set) var bucketsError: String?
    private(set) var browser: BrowserModel?
    /// The window that shows this account.
    private(set) weak var window: WindowSession?
    private var bucketsTask: Task<Void, Never>?

    init(account: StorageAccount, credentials: SigningCredentials, storage: any ObjectStorage, buckets: [BucketInfo],
         transferStore: TransferStore?, window: WindowSession) {
        self.window = window
        self.account = account
        self.credentials = credentials
        self.storage = storage
        self.buckets = buckets.sorted { $0.name < $1.name }
        transfers = TransfersModel(storage: storage, partSize: account.partSizeBytes, store: transferStore)
        transfers.onJobFinished = { [weak self] job in self?.transferFinished(job) }
        promises.workspace = self
        Task { await restoreTransfers() }
    }

    var isReadOnly: Bool { account.isReadOnly || storage.isReadOnly }
    var capabilities: StorageCapabilities { storage.capabilities }

    /// The bucket that is all of the storage (a drive): it is opened directly instead of being shown as a folder.
    var onlyBucket: String? { !capabilities.supports(.bucketManagement) && buckets.count == 1 ? buckets[0].name : nil }

    func region(of bucket: String) -> String? {
        buckets.first { $0.name == bucket }?.region ?? storage.knownRegion(of: bucket)
    }

    // MARK: Buckets

    func refreshBuckets() {
        bucketsTask?.cancel()
        isLoadingBuckets = true
        bucketsError = nil
        bucketsTask = Task {
            do {
                let list = try await storage.listBuckets()
                guard !Task.isCancelled else { return }
                buckets = list.sorted { $0.name < $1.name }
            } catch {
                if !Task.isCancelled { bucketsError = describe(error) }
            }
            isLoadingBuckets = false
        }
    }

    /// Goes to a folder in the window.
    func open(bucket: String, prefix: String = "") {
        window?.go(to: .folder(account.id, bucket: bucket, prefix: prefix))
    }

    /// Makes the browser show a folder; the window decides when.
    func show(bucket: String, prefix: String) {
        if let browser, browser.bucket == bucket {
            browser.show(prefix)
            return
        }
        browser?.cancelWork()
        let model = BrowserModel(bucket: bucket, prefix: prefix, workspace: self)
        browser = model
        model.reload()
    }

    /// The browser went to a folder by itself.
    func didVisit(bucket: String, prefix: String) {
        window?.didVisit(.folder(account.id, bucket: bucket, prefix: prefix))
    }

    /// The browser knows every folder in `prefix`, which saves the sidebar a request.
    func didList(bucket: String, prefix: String, folders: [String]) {
        window?.tree.update(.folder(account.id, bucket: bucket, prefix: prefix), folders: folders)
    }

    func createBucket(name: String, region: String?) async -> Bool {
        do {
            try await storage.createBucket(name, region: region)
            buckets.append(BucketInfo(name: name, creationDate: Date(), region: region ?? account.region))
            buckets.sort { $0.name < $1.name }
            window?.tree.refresh(account.id)
            showToast("Created bucket “\(name)”")
            open(bucket: name)
            return true
        } catch {
            showToast(describe(error), isError: true)
            return false
        }
    }

    func deleteBucket(_ bucket: BucketInfo) async {
        do {
            try await storage.deleteBucket(bucket.name)
            buckets.removeAll { $0.name == bucket.name }
            if browser?.bucket == bucket.name {
                browser?.cancelWork()
                browser = nil
                if window?.workspace === self { window?.go(to: .storage(account.id)) }
            }
            window?.tree.refresh(account.id)
            showToast("Deleted bucket “\(bucket.name)”")
        } catch let error as StorageError where error.code == "BucketNotEmpty" {
            showToast("“\(bucket.name)” is not empty. Delete its objects (and versions) first.", isError: true)
        } catch {
            showToast(describe(error), isError: true)
        }
    }

    // MARK: Transfers

    private func restoreTransfers() async {
        let count = await transfers.restore()
        guard count > 0 else { return }
        window?.showTransfers = true
        showToast(count == 1 ? "Restored 1 unfinished transfer" : "Restored \(count.formatted()) unfinished transfers")
    }

    private func transferFinished(_ job: TransferJob) {
        if case .failed = job.status {
            showToast("\(job.title): \(job.failures.first?.message ?? "failed")", isError: true)
        } else if job.status == .completed, job.direction == .download {
            showToast("Downloaded \(job.title)")
        } else if job.status == .completed {
            browser?.refreshSoon()
            window?.tree.refresh(account.id)
            AppServices.shared.usage.refresh(self, isForced: true)
        }
    }

    func showToast(_ message: String, isError: Bool = false) { window?.showToast(message, isError: isError) }

    func shutdown() {
        bucketsTask?.cancel()
        browser?.cancelWork()
        transfers.shutdown()
    }
}
