import Foundation
import StorageKit

/// An unfinished upload or download job as saved between launches. Holds local paths and object keys, never credentials.
public struct SavedTransferJob: Codable, Sendable, Equatable {
    public enum Work: Codable, Sendable, Equatable {
        case upload(file: URL, bucket: String, key: String, options: ObjectWriteOptions)
        case download(bucket: String, key: String, versionID: String?, destination: URL)
    }

    public struct Item: Codable, Sendable, Equatable {
        public var work: Work
        public var size: Int64
        public var checkpoint: UploadCheckpoint?

        init?(_ item: TransferItem, checkpoint: UploadCheckpoint?) {
            switch item.kind {
            case let .upload(file, bucket, key, options): work = .upload(file: file, bucket: bucket, key: key, options: options)
            case let .download(bucket, key, versionID, destination):
                work = .download(bucket: bucket, key: key, versionID: versionID, destination: destination)
            case .copy, .relay, .delete: return nil
            }
            size = item.size
            self.checkpoint = checkpoint
        }

        var item: TransferItem {
            switch work {
            case let .upload(file, bucket, key, options): TransferItem(kind: .upload(file: file, bucket: bucket, key: key, options: options), size: size)
            case let .download(bucket, key, versionID, destination):
                TransferItem(kind: .download(bucket: bucket, key: key, versionID: versionID, destination: destination), size: size)
            }
        }

        /// What was transferred before the interruption (shown until the job continues).
        var transferredBytes: Int64 {
            switch work {
            case .upload: checkpoint?.uploadedBytes ?? 0
            case let .download(_, _, _, destination): ObjectDownloader.resumableBytes(for: destination)
            }
        }
    }

    public var title: String
    public var subtitle: String
    public var direction: TransferDirection
    /// It was running (not paused by the user or failed), so it continues when restored.
    public var continues: Bool
    public var createdAt: Date
    public var items: [Item]

    /// Fits saved downloads to what is on disk now. A file that appeared at a destination is never replaced: the download
    /// (with its partial file) moves to a free name. A complete file means the app stopped right after finishing it.
    func reconciled(fileManager: FileManager = .default) -> SavedTransferJob? {
        var job = self
        job.items = items.compactMap { entry in
            guard case let .download(bucket, key, versionID, destination) = entry.work,
                  let attributes = try? fileManager.attributesOfItem(atPath: destination.path) else { return entry }
            let partial = ObjectDownloader.partialURL(for: destination)
            let hasPartial = fileManager.fileExists(atPath: partial.path)
            if !hasPartial, (attributes[.size] as? NSNumber)?.int64Value == entry.size { return nil }
            let free = LocalPathMapper.uniqueURL(for: destination, fileManager: fileManager)
            if hasPartial {
                try? fileManager.moveItem(at: partial, to: ObjectDownloader.partialURL(for: free))
                try? fileManager.moveItem(at: ObjectDownloader.sidecarURL(for: destination), to: ObjectDownloader.sidecarURL(for: free))
            }
            var moved = entry
            moved.work = .download(bucket: bucket, key: key, versionID: versionID, destination: free)
            return moved
        }
        return job.items.isEmpty ? nil : job
    }
}

/// Keeps the unfinished transfers of one connected window on disk, so they survive quitting and crashes.
///
/// Every connection writes its own file and holds a lock (`flock`) next to it. The system drops the lock when the process
/// ends, however it ends; the next connection to the same account takes over files nobody holds. Two windows therefore
/// never run the same transfer.
public actor TransferStore {
    private struct Contents: Codable {
        var version = 1
        /// Where the transfers belong. An account pointed at another service must not receive them.
        var endpoint: String
        var jobs: [SavedTransferJob]
    }

    private let folder: URL
    private let endpoint: String
    private let id = UUID()
    private var descriptor: Int32 = -1
    private var lastSaved: Data?
    private var isClosed = false

    /// - Parameter directory: the app's data folder (`AccountRepository.directory`).
    public init(directory: URL, account: StorageAccount) {
        folder = Self.folder(in: directory, accountID: account.id)
        endpoint = "\(account.kind.rawValue) \(account.effectiveEndpointDescription)"
    }

    private static func folder(in directory: URL, accountID: UUID) -> URL {
        directory.appendingPathComponent("transfers", isDirectory: true).appendingPathComponent(accountID.uuidString, isDirectory: true)
    }

    /// Forgets the saved transfers of a deleted account.
    public static func removeAll(in directory: URL, accountID: UUID) {
        try? FileManager.default.removeItem(at: folder(in: directory, accountID: accountID))
    }

    private func file(_ name: String) -> URL { folder.appendingPathComponent(name + ".json") }
    private func lock(_ name: String) -> URL { folder.appendingPathComponent(name + ".lock") }

    private static func acquire(_ url: URL) -> Int32? {
        let descriptor = open(url.path, O_RDWR | O_CREAT | O_CLOEXEC, 0o600)
        guard descriptor >= 0 else { return nil }
        guard flock(descriptor, LOCK_EX | LOCK_NB) == 0 else {
            Darwin.close(descriptor)
            return nil
        }
        return descriptor
    }

    /// Takes over the transfers that earlier connections to this account left behind. They are saved under this
    /// connection before the old files go, so a crash in between loses nothing.
    public func claim() throws -> [SavedTransferJob] {
        let names = ((try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? [])
            .filter { $0.hasSuffix(".json") }.map { String($0.dropLast(5)) }.filter { $0 != id.uuidString }.sorted()
        var jobs: [SavedTransferJob] = []
        var taken: [(name: String, descriptor: Int32)] = []
        defer { for entry in taken { Darwin.close(entry.descriptor) } }
        for name in names {
            guard let descriptor = Self.acquire(lock(name)) else { continue }
            guard let data = try? Data(contentsOf: file(name)), let contents = try? JSONDecoder().decode(Contents.self, from: data),
                  contents.version == 1, contents.endpoint == endpoint else {
                Darwin.close(descriptor)
                continue
            }
            taken.append((name, descriptor))
            jobs += contents.jobs.compactMap { $0.reconciled() }
        }
        guard !taken.isEmpty else { return [] }
        jobs.sort { $0.createdAt < $1.createdAt }
        try save(jobs)
        for entry in taken {
            unlink(file(entry.name).path)
            unlink(lock(entry.name).path)
        }
        return jobs
    }

    /// Replaces what is saved for this connection (nothing left: no file).
    public func save(_ jobs: [SavedTransferJob]) throws {
        guard !isClosed else { return }
        guard !jobs.isEmpty else {
            if lastSaved != nil { unlink(file(id.uuidString).path) }
            lastSaved = nil
            // The lock goes too: an app that is killed while idle would leave it behind forever.
            if descriptor >= 0 {
                unlink(lock(id.uuidString).path)
                Darwin.close(descriptor)
                descriptor = -1
            }
            return
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let data = try encoder.encode(Contents(endpoint: endpoint, jobs: jobs))
        guard data != lastSaved else { return }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        if descriptor < 0 {
            guard let acquired = Self.acquire(lock(id.uuidString)) else {
                throw StorageError.localFile("Could not lock the list of unfinished transfers.")
            }
            descriptor = acquired
        }
        let url = file(id.uuidString)
        try data.write(to: url, options: .atomic)
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
        lastSaved = data
    }

    /// Lets the next connection take over what is saved.
    public func close() {
        guard !isClosed else { return }
        isClosed = true
        if descriptor >= 0 {
            Darwin.close(descriptor)
            descriptor = -1
        }
    }
}
