import CloudtrayKit
import Foundation
import Observation
import StorageKit

/// Used and free space of every storage as last seen, kept on disk so the home screen has it at once.
@MainActor
@Observable
final class UsageStore {
    private struct Entry: Codable {
        var usage: StorageUsage
        var date: Date
    }

    /// Reported by the service: one small request.
    private static let reportedLifetime: TimeInterval = 5 * 60
    /// Added up from listings, which object storage bills.
    private static let measuredLifetime: TimeInterval = 24 * 3_600
    private static let automaticPages = 3
    private static let automaticBuckets = 20

    /// By account and bucket.
    private var entries: [UUID: [String: Entry]] = [:]
    /// Buckets being counted on request.
    private(set) var measuring: Set<BucketID> = []
    private var refreshing: Set<UUID> = []
    private let file: URL

    struct BucketID: Hashable {
        var account: UUID
        var bucket: String
    }

    init(directory: URL) {
        file = directory.appendingPathComponent("usage.json")
        if let data = try? Data(contentsOf: file) { entries = (try? JSONDecoder().decode([UUID: [String: Entry]].self, from: data)) ?? [:] }
    }

    func usage(of bucket: String, in account: UUID) -> StorageUsage? { entries[account]?[bucket]?.usage }

    /// The whole storage: a drive's own figure, or the sum of the buckets counted so far.
    func total(of account: UUID) -> StorageUsage? {
        guard let usages = entries[account]?.sorted(by: { $0.key < $1.key }).map(\.value.usage), !usages.isEmpty else { return nil }
        if let limited = usages.first(where: { $0.total != nil }) { return limited }
        return StorageUsage(used: usages.reduce(0) { $0 &+ $1.used }, isPartial: usages.contains(where: \.isPartial))
    }

    /// Asks the service, or counts a little of every bucket when it does not tell.
    func refresh(_ workspace: WorkspaceModel, isForced: Bool = false) {
        let id = workspace.account.id
        guard !refreshing.contains(id) else { return }
        refreshing.insert(id)
        let storage = workspace.storage
        let names = workspace.buckets.map(\.name)
        let reports = workspace.account.kind.descriptor.reportsUsage
        Task {
            entries[id] = entries[id]?.filter { names.contains($0.key) }
            for bucket in names.prefix(reports ? .max : Self.automaticBuckets) {
                let age = entries[id]?[bucket].map { -$0.date.timeIntervalSinceNow } ?? .infinity
                // A change never triggers another count: that could cost a request per upload.
                guard age > (reports ? (isForced ? 0 : Self.reportedLifetime) : Self.measuredLifetime) else { continue }
                let usage = reports ? try? await storage.usage(of: bucket) : try? await storage.measureUsage(of: bucket, maxPages: Self.automaticPages)
                // A complete count, even an old one, says more than the beginning of a new one.
                if let usage, !usage.isPartial || entries[id]?[bucket]?.usage.isPartial != false { entries[id, default: [:]][bucket] = Entry(usage: usage, date: Date()) }
            }
            refreshing.remove(id)
            save()
        }
    }

    /// Counts a bucket to the end.
    func measure(_ bucket: String, in workspace: WorkspaceModel) {
        let id = BucketID(account: workspace.account.id, bucket: bucket)
        guard measuring.insert(id).inserted else { return }
        Task {
            do {
                let usage = try await workspace.storage.measureUsage(of: bucket, maxPages: .max)
                entries[id.account, default: [:]][bucket] = Entry(usage: usage, date: Date())
                save()
            } catch {
                workspace.showToast(describe(error), isError: true)
            }
            measuring.remove(id)
        }
    }

    func forget(_ account: UUID) {
        entries[account] = nil
        save()
    }

    private func save() {
        guard let data = try? JSONEncoder().encode(entries) else { return }
        try? data.write(to: file, options: .atomic)
    }
}

extension StorageUsage {
    /// "3 GB free of 15 GB", or "12 GB used" without a limit.
    var shortDescription: String {
        if let free, let total { return "\(SizeFormat.bytes(free)) free of \(SizeFormat.bytes(total))" }
        return "\(isPartial ? "More than " : "")\(SizeFormat.bytes(used)) used"
    }

    var fullDescription: String {
        guard total != nil else { return shortDescription }
        return "\(SizeFormat.bytes(used)) used · \(shortDescription)"
    }
}
