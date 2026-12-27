import CloudtrayKit
import Foundation
import os
import StorageKit
import Testing

@Suite("Drag and drop")
struct DragItemsTests {
    @Test("a drop moves inside a storage, copies between storages and never puts a folder into itself")
    func actions() {
        let (here, there) = (UUID(), UUID())
        let items = DragItems(accountID: here, bucket: "b", rows: [.folder("a/x/", prefix: "a/"), .object(ObjectEntry(key: "a/f.txt", size: 1), prefix: "a/")])
        func drop(_ id: UUID, _ bucket: String, _ prefix: String, copies: Bool = false, readOnly: Bool = false) -> DragItems.Action? {
            items.action(onto: id, bucket: bucket, prefix: prefix, copies: copies, sourceIsReadOnly: readOnly)
        }
        #expect(drop(here, "b", "") == .move)
        #expect(drop(here, "b", "", copies: true) == .copy)
        #expect(drop(here, "b", "", readOnly: true) == .copy)
        #expect(drop(here, "c", "a/") == .move)
        #expect(drop(there, "b", "a/") == .copy)
        #expect(drop(here, "b", "a/") == nil, "already there")
        #expect(drop(here, "b", "a/x/") == nil, "into itself")
        #expect(drop(here, "b", "a/x/deep/", copies: true) == nil, "into itself")
        #expect(drop(here, "b", "a/xy/") == .move)
    }

    @Test("a file and an empty folder are copied to another storage; progress adds up and nothing is left on disk")
    func relay() async throws {
        let (source, destination) = (FakeStorage(), FakeStorage())
        let text = String(repeating: "x", count: 1_001)
        source.put("from", "a/f.txt", text)
        let file = TransferItem(kind: .relay(from: StorageSource(source), sourceBucket: "from", source: ObjectReference(key: "a/f.txt"),
                                             bucket: "to", key: "z/f.txt"), size: 1_001)
        let folder = TransferItem(kind: .relay(from: StorageSource(source), sourceBucket: "from", source: ObjectReference(key: "a/e/"),
                                               bucket: "to", key: "z/e/"), size: 0)
        let executor = StorageTransferExecutor(storage: destination)
        let progress = OSAllocatedUnfairLock(initialState: Int64(0))
        for item in [file, folder] {
            try await executor.execute(item, checkpoint: nil, progress: { delta in progress.withLock { $0 += delta } }, onCheckpoint: { _ in })
        }
        #expect(destination.stored("to", "z/f.txt")?.data == Data(text.utf8))
        #expect(destination.stored("to", "z/e/") != nil)
        #expect(source.stored("from", "a/f.txt") != nil)
        #expect(progress.withLock { $0 } == 1_001)
        let leftovers = try FileManager.default.contentsOfDirectory(atPath: FileManager.default.temporaryDirectory.appendingPathComponent("cloudtray-relay").path)
        #expect(!leftovers.contains { $0.hasPrefix(file.id.uuidString) })
    }
}
