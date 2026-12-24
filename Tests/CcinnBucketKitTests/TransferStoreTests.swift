@testable import CcinnBucketKit
import Foundation
import StorageKit
import Testing

@Suite("Saved transfers")
struct TransferStoreTests {
    private let directory = FileManager.default.temporaryDirectory.appendingPathComponent("ccinnbucket-saved-\(UUID().uuidString)")
    private let account = StorageAccount(kind: .minio, name: "test", accessKeyID: "k", color: .cyan)

    private static func upload(_ name: String) -> TransferItem {
        TransferItem(kind: .upload(file: URL(fileURLWithPath: "/tmp/\(name)"), bucket: "b", key: name,
                                   options: ObjectWriteOptions(contentType: "text/plain", userMetadata: ["a": "1"])), size: 400)
    }

    private static func job(_ items: [TransferItem], title: String = "job") -> SavedTransferJob {
        SavedTransferJob(title: title, subtitle: "", direction: .upload, continues: true, createdAt: Date(timeIntervalSince1970: 1),
                         items: items.compactMap { SavedTransferJob.Item($0, checkpoint: nil) })
    }

    private static func waitUntil(_ condition: @Sendable () async -> Bool) async throws {
        for _ in 0..<1_000 {
            if await condition() { return }
            try await Task.sleep(nanoseconds: 5_000_000)
        }
        Issue.record("condition not met in time")
    }

    @Test("an interrupted job continues in a new queue with its checkpoint and without finished items")
    func survivesRestart() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let first = FakeExecutor()
        let queue = TransferQueue(executor: first, itemConcurrency: 2)
        await queue.enqueue(title: "big", direction: .upload, items: [Self.upload("slow-a"), Self.upload("f-b")])
        let paused = await queue.enqueue(title: "paused", direction: .upload, items: [Self.upload("slow-p")])
        try await Self.waitUntil { first.log.withLock { $0.finished.contains("f-b") && $0.started.contains("slow-p") } }
        await queue.pause(paused)
        await queue.suspendAll()
        #expect(first.log.withLock { $0.running == 0 && $0.discarded.isEmpty })
        let old = TransferStore(directory: directory, account: account)
        try await old.save(queue.unfinishedJobs())
        await old.close()

        let saved = try await TransferStore(directory: directory, account: account).claim()
        #expect(saved.map(\.title) == ["big", "paused"])
        #expect(saved.map(\.continues) == [true, false])
        let second = FakeExecutor()
        second.releaseSlow.withLock { $0 = true }
        let restored = TransferQueue(executor: second)
        await restored.restore(saved)
        try await Self.waitUntil { await restored.snapshot().jobs.first?.status == .completed }
        #expect(second.log.withLock { $0.started } == ["slow-a"])
        #expect(second.log.withLock { $0.checkpointsSeen["slow-a"]?.uploadID } == "u-slow-a")
        #expect(await restored.snapshot().jobs.last?.status == .paused)
        #expect(await restored.unfinishedJobs().map(\.title) == ["paused"])
    }

    @Test("a live connection's transfers are not taken; an ended one's are, once")
    func ownership() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let owner = TransferStore(directory: directory, account: account)
        try await owner.save([Self.job([Self.upload("x")])])
        let other = TransferStore(directory: directory, account: account)
        #expect(try await other.claim().isEmpty)
        await owner.close()
        #expect(try await other.claim().count == 1)
        #expect(try await TransferStore(directory: directory, account: account).claim().isEmpty)
        try await other.save([])
        await other.close()
        let account = account
        let folder = directory.appendingPathComponent("transfers/\(account.id.uuidString)")
        #expect(try FileManager.default.contentsOfDirectory(atPath: folder.path).isEmpty)
    }

    @Test("transfers stay behind when the account now points at another service")
    func otherEndpoint() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let old = TransferStore(directory: directory, account: account)
        try await old.save([Self.job([Self.upload("x")])])
        await old.close()
        var moved = account
        moved.endpoint = "https://other.example.com"
        #expect(try await TransferStore(directory: directory, account: moved).claim().isEmpty)
        #expect(try await TransferStore(directory: directory, account: account).claim().count == 1)
    }

    @Test("copies, moves and deletions are not saved")
    func onlyUploadsAndDownloads() async throws {
        let queue = TransferQueue(executor: FakeExecutor())
        let request = CopyObjectRequest(sourceBucket: "b", sourceKey: "slow-c", destinationBucket: "b", destinationKey: "d")
        await queue.enqueue(title: "move", direction: .move, items: [TransferItem(kind: .copy(request, size: 4, deleteSource: true), size: 4)])
        await queue.suspendAll()
        #expect(await queue.unfinishedJobs().isEmpty)
    }

    @Test("a restored download never replaces a file that appeared meanwhile, and a finished one is dropped")
    func reconcilesDownloads() throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        func download(_ name: String) -> TransferItem {
            TransferItem(kind: .download(bucket: "b", key: name, versionID: nil, destination: directory.appendingPathComponent(name)), size: 4)
        }
        try Data("done".utf8).write(to: directory.appendingPathComponent("done.txt"))
        try Data("mine!".utf8).write(to: directory.appendingPathComponent("taken.txt"))
        try Data("part".utf8).write(to: directory.appendingPathComponent("taken.txt.ccinnbucket-partial"))
        try Data("{}".utf8).write(to: directory.appendingPathComponent("taken.txt.ccinnbucket-partial.json"))
        let job = try #require(Self.job([download("done.txt"), download("taken.txt"), download("new.txt")]).reconciled())
        let destinations = job.items.compactMap { item -> String? in
            if case let .download(_, _, _, destination) = item.work { destination.lastPathComponent } else { nil }
        }
        #expect(destinations == ["taken 2.txt", "new.txt"])
        #expect(FileManager.default.fileExists(atPath: directory.appendingPathComponent("taken 2.txt.ccinnbucket-partial").path))
        #expect(FileManager.default.fileExists(atPath: directory.appendingPathComponent("taken 2.txt.ccinnbucket-partial.json").path))
        #expect(try String(contentsOf: directory.appendingPathComponent("taken.txt"), encoding: .utf8) == "mine!")
    }
}
