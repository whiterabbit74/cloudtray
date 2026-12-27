import Foundation
import os
import StorageKit

/// Files and folders of one storage that are being dragged.
public struct DragItems: Sendable, Hashable {
    public enum Action: Sendable, Hashable {
        case copy
        case move
    }

    public var accountID: UUID
    public var bucket: String
    public var rows: [ListingRow]

    public init(accountID: UUID, bucket: String, rows: [ListingRow]) {
        self.accountID = accountID
        self.bucket = bucket
        self.rows = rows
    }

    /// What dropping on a folder does, like in Finder: a move inside a storage (a copy when `copies`), a copy to another
    /// one. `nil`: the items cannot go there, because they are there already or the folder is inside one of them.
    public func action(onto id: UUID, bucket destination: String, prefix: String, copies: Bool, sourceIsReadOnly: Bool) -> Action? {
        guard !rows.isEmpty else { return nil }
        if id == accountID, destination == bucket {
            if rows.contains(where: { $0.isFolder && prefix.hasPrefix($0.key) }) { return nil }
            if rows.allSatisfy({ $0.key == prefix + $0.name + ($0.isFolder ? "/" : "") }) { return nil }
        }
        // Moving a version would delete it from the object's history.
        return id != accountID || copies || sourceIsReadOnly || rows.contains { $0.kind == .version } ? .copy : .move
    }
}

/// The storage a file is read from when it is copied into another one.
public final class StorageSource: Sendable, Hashable {
    public let storage: any ObjectStorage

    public init(_ storage: any ObjectStorage) {
        self.storage = storage
    }

    public static func == (left: StorageSource, right: StorageSource) -> Bool { left === right }
    public func hash(into hasher: inout Hasher) { hasher.combine(ObjectIdentifier(self)) }
}

/// Copies a file between two storages by way of a temporary file. A paused copy continues with what is on disk.
struct StorageRelay {
    let executor: StorageTransferExecutor

    static func temporaryFile(for id: UUID) -> URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("cloudtray-relay", isDirectory: true).appendingPathComponent(id.uuidString)
    }

    func copy(_ item: TransferItem, source: StorageSource, from: ObjectReference, bucket sourceBucket: String, to key: String, bucket: String,
              checkpoint: UploadCheckpoint?, progress: @escaping TransferProgressHandler,
              onCheckpoint: @escaping @Sendable (UploadCheckpoint) -> Void) async throws {
        let options = ObjectWriteOptions(contentType: ContentTypes.guess(forKey: key))
        if key.hasSuffix("/") {
            _ = try await executor.storage.putObject(bucket: bucket, key: key, body: Data(),
                                                     options: ObjectWriteOptions(contentType: "application/x-directory"), progress: nil)
            return
        }
        let file = Self.temporaryFile(for: item.id)
        // Bytes pass twice, down and up: each counts half.
        let halves = HalvedProgress(progress)
        if FileManager.default.fileExists(atPath: file.path) {
            halves.add(item.size)
        } else {
            try await ObjectDownloader(storage: source.storage, limiter: executor.limiter, chunkSize: executor.downloadChunkSize,
                                       concurrency: executor.partConcurrency)
                .download(bucket: sourceBucket, key: from.key, versionID: from.versionID, to: file, progress: halves.add)
        }
        _ = try await ObjectUploader(storage: executor.storage, limiter: executor.limiter, partConcurrency: executor.partConcurrency)
            .upload(file: file, bucket: bucket, key: key, options: options, partSize: executor.partSize, checkpoint: checkpoint,
                    progress: halves.add, onCheckpoint: onCheckpoint)
        try? FileManager.default.removeItem(at: file)
    }

    static func discard(_ id: UUID) {
        let file = temporaryFile(for: id)
        ObjectDownloader.discardPartial(for: file)
        try? FileManager.default.removeItem(at: file)
    }
}

/// Passes on half of the bytes it is told about, without losing odd ones.
private final class HalvedProgress: Sendable {
    private let total = OSAllocatedUnfairLock(initialState: Int64(0))
    private let report: TransferProgressHandler

    init(_ report: @escaping TransferProgressHandler) { self.report = report }

    @Sendable func add(_ delta: Int64) {
        let half = total.withLock { total in
            let before = total / 2
            total += delta
            return total / 2 - before
        }
        report(half)
    }
}
