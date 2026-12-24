import CcinnBucketKit
import Foundation
import Observation
import os
import StorageKit

/// Main-actor mirror of the `TransferQueue`, sampled ~8 times per second while transfers are active.
@MainActor
@Observable
final class TransfersModel {
    let queue: TransferQueue
    private(set) var snapshot = TransferQueueSnapshot.empty
    var onJobFinished: ((TransferJob) -> Void)?

    private var pollTask: Task<Void, Never>?
    private var reportedFinished = Set<UUID>()

    /// Where unfinished transfers are saved (`nil` for connections that are not saved accounts).
    private let store: TransferStore?
    /// Nothing is written before earlier transfers were read, or an empty queue would replace them.
    private var isRestored = false
    private var saveTask: Task<Void, Never>?
    private var suspension: Task<Void, Never>?
    private static let log = Logger(subsystem: "io.github.whiteccinn.ccinnbucket", category: "transfers")

    init(storage: any ObjectStorage, partSize: Int64, store: TransferStore?) {
        self.store = store
        let executor = StorageTransferExecutor(storage: storage, limiter: AsyncLimiter(limit: 8), partSize: partSize, partConcurrency: 4)
        queue = TransferQueue(executor: executor, maxConcurrentJobs: 3, itemConcurrency: 4)
        LiveTransfers.shared.add(self)
    }

    /// Unfinished uploads and downloads continue at the next connection.
    var isSaved: Bool { store != nil }

    var jobs: [TransferJob] { snapshot.jobs }
    var activeCount: Int { snapshot.jobs.filter { !$0.status.isFinished && $0.status != .paused }.count }
    var hasJobs: Bool { !snapshot.jobs.isEmpty }

    /// Overall progress of unfinished jobs (nil when idle).
    var overallFraction: Double? {
        let active = snapshot.jobs.filter { $0.status == .running || $0.status == .queued }
        guard !active.isEmpty else { return nil }
        let total = active.reduce(Int64(0)) { $0 &+ $1.totalBytes }
        let done = active.reduce(Int64(0)) { $0 &+ $1.transferredBytes }
        return total > 0 ? Double(done) / Double(total) : 0
    }

    @discardableResult
    func enqueue(title: String, subtitle: String, direction: TransferDirection, items: [TransferItem]) async -> UUID {
        let id = await queue.enqueue(title: title, subtitle: subtitle, direction: direction, items: items)
        startPolling()
        return id
    }

    func pause(_ id: UUID) { Task { await queue.pause(id); await refresh() } }
    func resume(_ id: UUID) { Task { await queue.resume(id); startPolling() } }
    func cancel(_ id: UUID) { Task { await queue.cancel(id); await refresh() } }
    func retry(_ id: UUID) { Task { await queue.retry(id); startPolling() } }
    func remove(_ id: UUID) { Task { await queue.remove(id); await refresh() } }
    func clearFinished() { Task { await queue.clearFinished(); await refresh() } }

    func startPolling() {
        guard pollTask == nil else { return }
        pollTask = Task { [weak self] in
            var idleTicks = 0
            while !Task.isCancelled {
                guard let self else { return }
                await self.refresh()
                if self.snapshot.jobs.contains(where: { $0.status == .running || $0.status == .queued }) {
                    idleTicks = 0
                } else {
                    idleTicks += 1
                    if idleTicks > 3 { break }
                }
                try? await Task.sleep(nanoseconds: 125_000_000)
            }
            self?.pollTask = nil
        }
    }

    func refresh() async {
        let next = await queue.snapshot()
        snapshot = next
        LiveTransfers.shared.update()
        saveSoon()
        for job in next.jobs where job.status.isFinished && !reportedFinished.contains(job.id) {
            reportedFinished.insert(job.id)
            if case .failed = job.status { LiveTransfers.shared.jobFailed() }
            onJobFinished?(job)
        }
    }

    func shutdown() {
        _ = suspend()
    }

    // MARK: Saving

    /// Brings back transfers that an earlier connection to this account did not finish.
    /// - Returns: how many jobs came back.
    func restore() async -> Int {
        guard let store, !isRestored, suspension == nil else { return 0 }
        do {
            let saved = try await store.claim()
            await queue.restore(saved)
            isRestored = true
            if !saved.isEmpty { startPolling() }
            return saved.count
        } catch {
            Self.log.error("Could not restore transfers: \(error.localizedDescription, privacy: .public)")
            isRestored = true
            return 0
        }
    }

    /// Saves within a second; calls in between are merged. Slow saves (very long queues) are spaced further apart.
    private func saveSoon() {
        guard store != nil, isRestored, saveTask == nil, suspension == nil else { return }
        saveTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(1))
            let started = ContinuousClock.now
            await self?.save()
            try? await Task.sleep(for: min((ContinuousClock.now - started) * 10, .seconds(60)))
            self?.saveTask = nil
        }
    }

    private func save() async {
        guard let store, isRestored else { return }
        do {
            try await store.save(queue.unfinishedJobs())
        } catch {
            Self.log.error("Could not save transfers: \(error.localizedDescription, privacy: .public)")
        }
    }

    /// Ends the queue for good: pauses what is running, saves it and releases it to the next connection.
    /// Nobody could continue the transfers of an unsaved connection, so those are cancelled and cleaned up.
    func suspend() -> Task<Void, Never> {
        if let suspension { return suspension }
        pollTask?.cancel()
        pollTask = nil
        let task = Task {
            if let store {
                await queue.suspendAll()
                await save()
                await store.close()
            } else {
                await queue.cancelAll()
            }
            await refresh()
            LiveTransfers.shared.remove(self)
        }
        suspension = task
        return task
    }
}
