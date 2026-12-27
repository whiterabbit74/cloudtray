import AppKit
import CloudtrayKit
import Observation
import StorageKit
import SwiftUI

/// The storages that are mounted as disks. They have connections of their own, so they stay when windows close, and go when
/// the app quits.
@MainActor
@Observable
final class DiskStore {
    enum State {
        case mounting
        case mounted(DiskMount)
        case failed(String)
    }

    private(set) var states: [UUID: State] = [:]
    private let accounts: AccountStore
    @ObservationIgnored private var tasks: [UUID: Task<Void, Never>] = [:]
    @ObservationIgnored private var leftovers: Task<Void, Never>?
    @ObservationIgnored private var activity: (any NSObjectProtocol)?

    init(accounts: AccountStore) { self.accounts = accounts }

    var isEmpty: Bool { states.isEmpty }

    func url(of id: UUID) -> URL? {
        if case let .mounted(mount)? = states[id] { mount.url } else { nil }
    }

    /// Mounts what was mounted the last time.
    func start() {
        leftovers = Task { await DiskMount.removeLeftovers() }
        accounts.onChange = { [weak self] id, account in self?.accountChanged(id, account) }
        NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.didUnmountNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.findEjected() }
        }
        for account in accounts.accounts where account.isDisk { mount(account) }
    }

    func setDisk(_ isDisk: Bool, for id: UUID) {
        guard var account = accounts.account(id: id) else { return }
        if isDisk {
            account.isDisk = true
            accounts.update(account)
            mount(account)
        } else {
            Task {
                guard await eject(id, asking: true), var latest = accounts.account(id: id) else { return }
                latest.isDisk = false
                accounts.update(latest)
            }
        }
    }

    func mount(_ account: StorageAccount) {
        let id = account.id
        switch states[id] {
        case .mounting?, .mounted?: return
        case .failed?, nil: break
        }
        states[id] = .mounting
        tasks[id] = Task {
            do {
                await leftovers?.value
                guard let credentials = accounts.repository.credentials(for: account) else {
                    throw StorageError.invalidRequest("Edit the storage and sign in or enter its password.")
                }
                let opened = try await AccountOpener.open(account: account, credentials: credentials, saveToken: accounts.repository.tokenSaver(for: account))
                let onlyBucket = !opened.storage.capabilities.supports(.bucketManagement) && opened.buckets.count == 1 ? opened.buckets[0].name : nil
                let volume = try DiskVolume(storage: opened.storage, buckets: opened.buckets, onlyBucket: onlyBucket, partSize: account.partSizeBytes)
                let mount = try await DiskMount.mount(volume, name: account.displayName)
                guard !Task.isCancelled else {
                    _ = await mount.unmount(force: true)
                    return
                }
                states[id] = .mounted(mount)
            } catch {
                guard !Task.isCancelled else { return }
                states[id] = .failed(describe(error))
            }
            tasks[id] = nil
            updateActivity()
        }
    }

    /// - Returns: false when the disk is in use and the user would rather keep it.
    private func eject(_ id: UUID, asking: Bool) async -> Bool {
        if let task = tasks.removeValue(forKey: id) {
            task.cancel()
            await task.value
        }
        // Forgotten first: `findEjected` would take this for the user's ejecting in Finder, and the disk would not come back.
        let state = states.removeValue(forKey: id)
        if case let .mounted(mount)? = state, await !mount.unmount(force: false) {
            if asking {
                let alert = NSAlert()
                alert.messageText = "“\(accounts.account(id: id)?.displayName ?? mount.url.lastPathComponent)” is in use."
                alert.informativeText = "A program has files open on this disk. Changes that are not saved yet would be lost."
                alert.addButton(withTitle: "Eject Anyway")
                alert.addButton(withTitle: "Cancel")
                guard alert.runModal() == .alertFirstButtonReturn else {
                    states[id] = state
                    return false
                }
            }
            _ = await mount.unmount(force: true)
            mount.stop()
        }
        updateActivity()
        return true
    }

    /// Before quitting; the disks come back with the next start.
    func ejectAll(asking: Bool) async -> Bool {
        for id in Array(states.keys) {
            guard await eject(id, asking: asking) else { return false }
        }
        return true
    }

    private func accountChanged(_ id: UUID, _ account: StorageAccount?) {
        guard states[id] != nil || account?.isDisk == true else { return }
        Task {
            guard await eject(id, asking: account != nil) else { return }
            if let account, account.isDisk { mount(account) }
        }
    }

    /// A disk ejected in Finder is not wanted any more.
    private func findEjected() {
        for (id, state) in states {
            guard case let .mounted(mount) = state, !mount.isMounted else { continue }
            mount.stop()
            states[id] = nil
            if var account = accounts.account(id: id) {
                account.isDisk = false
                accounts.update(account)
            }
        }
        updateActivity()
    }

    /// App Nap would make every program that reads from a disk wait.
    private func updateActivity() {
        let isServing = states.values.contains { if case .mounted = $0 { true } else { false } }
        if isServing, activity == nil {
            activity = ProcessInfo.processInfo.beginActivity(options: .userInitiatedAllowingIdleSystemSleep, reason: "Serving disks")
        } else if !isServing, let running = activity {
            ProcessInfo.processInfo.endActivity(running)
            activity = nil
        }
    }
}

/// Next to a storage that is a disk: opens it in Finder, or tells what is wrong and tries again.
struct DiskButton: View {
    let account: StorageAccount

    var body: some View {
        let disks = AppServices.shared.disks
        switch disks.states[account.id] {
        case .mounting?: ProgressView().controlSize(.mini).help("Connecting the disk…")
        case let .mounted(mount)?:
            button("externaldrive.fill", "Open the disk in Finder") { NSWorkspace.shared.open(mount.url) }
        case let .failed(message)?:
            button("externaldrive.badge.exclamationmark", "The disk is not available: \(message) Click to try again.") { disks.mount(account) }
                .foregroundStyle(.orange)
        case nil: EmptyView()
        }
    }

    private func button(_ symbol: String, _ help: String, action: @escaping () -> Void) -> some View {
        Button(action: action) { Image(systemName: symbol) }
            .buttonStyle(.plain)
            .foregroundStyle(.secondary)
            .help(help)
            .accessibilityLabel(help)
    }
}
