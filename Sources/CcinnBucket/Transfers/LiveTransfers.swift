import AppKit
import CcinnBucketKit

/// The transfers of all windows together, visible or hidden: what quitting has to wait for and what the system must know.
@MainActor
final class LiveTransfers {
    static let shared = LiveTransfers()

    private var models: [ObjectIdentifier: TransfersModel] = [:]
    private var activity: (any NSObjectProtocol)?
    private var badge: String?
    private var hasUnseenFailure = false

    var isEmpty: Bool { models.isEmpty }
    var hasActive: Bool { models.values.contains { $0.activeCount > 0 } }

    func add(_ model: TransfersModel) { models[ObjectIdentifier(model)] = model }

    func remove(_ model: TransfersModel) {
        models[ObjectIdentifier(model)] = nil
        update()
    }

    /// Called whenever a model has a new snapshot.
    func update() {
        // Without this App Nap slows a hidden app down and the Mac goes to sleep in the middle of a transfer.
        if hasActive, activity == nil {
            activity = ProcessInfo.processInfo.beginActivity(options: .userInitiated, reason: "Transferring files")
        } else if !hasActive, let running = activity {
            ProcessInfo.processInfo.endActivity(running)
            activity = nil
        }
        let label = DockBadge.label(for: models.values.flatMap(\.jobs), hasUnseenFailure: hasUnseenFailure)
        if label != badge {
            badge = label
            NSApp.dockTile.badgeLabel = label
        }
    }

    /// A failure in the background leaves a mark on the Dock icon until the app is looked at.
    func jobFailed() {
        guard !NSApp.isActive else { return }
        hasUnseenFailure = true
        update()
    }

    func appBecameActive() {
        hasUnseenFailure = false
        update()
    }

    /// Pauses and saves everything. A server that does not answer cannot hold up quitting for longer than `timeout`:
    /// what was saved during the transfer is enough to continue.
    func suspendAll(timeout: Duration = .seconds(10)) async {
        let suspensions = models.values.map { $0.suspend() }
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            var isDone = false
            func finish() {
                guard !isDone else { return }
                isDone = true
                continuation.resume()
            }
            Task {
                for suspension in suspensions { await suspension.value }
                finish()
            }
            Task {
                try? await Task.sleep(for: timeout)
                finish()
            }
        }
    }

    /// Asks before transfers are interrupted. Returns `true` when there are none.
    static func confirmInterrupting(_ models: [TransfersModel], action: String) -> Bool {
        let jobs = models.flatMap(\.jobs).filter { $0.status == .running || $0.status == .queued }
        guard !jobs.isEmpty else { return true }
        let resumable = jobs.contains { $0.direction == .upload || $0.direction == .download } && models.contains(where: \.isSaved)
        let stops = jobs.contains { ![.upload, .download].contains($0.direction) } || !models.allSatisfy(\.isSaved)
        let alert = NSAlert()
        alert.messageText = jobs.count == 1 ? "A transfer is still in progress." : "\(jobs.count.formatted()) transfers are still in progress."
        alert.informativeText = [
            resumable ? "Uploads and downloads continue where they stopped the next time you connect to this account." : nil,
            stops ? "Operations that cannot be continued later (copying, moving, deleting) stop halfway." : nil,
        ].compactMap(\.self).joined(separator: " ")
        alert.addButton(withTitle: action)
        alert.addButton(withTitle: "Cancel")
        return alert.runModal() == .alertFirstButtonReturn
    }

    func confirmInterruptingAll(action: String) -> Bool { Self.confirmInterrupting(Array(models.values), action: action) }
}
