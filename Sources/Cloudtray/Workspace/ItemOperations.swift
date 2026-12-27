import CloudtrayKit
import Foundation
import StorageKit

/// Files that an upload, copy or move would replace.
struct KeyConflict {
    let check: UploadConflictCheck
    /// Where they are, for the question.
    let place: String
    /// Continues without the given keys.
    let proceed: (_ skipping: Set<String>) -> Void
}

/// Uploads, copies and moves into any folder of the storage, whether or not the window shows it.
extension WorkspaceModel {
    /// Folder operations refuse to enumerate more keys than this (memory and safety bound).
    static let enumerationLimit = 1_000_000

    private func refuseIfReadOnly() -> Bool {
        guard isReadOnly else { return false }
        showToast(StorageError.readOnly.message, isError: true)
        return true
    }

    /// Expands rows into objects (folders enumerate every key under their prefix).
    func expand(_ rows: [ListingRow], in bucket: String) async throws -> [ObjectEntry] {
        var objects: [ObjectEntry] = []
        for row in rows {
            switch row.kind {
            case .object:
                objects.append(ObjectEntry(key: row.key, size: row.size, lastModified: row.lastModified, eTag: row.eTag, storageClass: row.storageClass))
            case .version:
                if let version = row.version, !version.isDeleteMarker {
                    objects.append(ObjectEntry(key: version.key, size: version.size, lastModified: version.lastModified, eTag: version.eTag))
                }
            case .folder:
                try await ObjectEnumerator(storage: storage).forEachPage(bucket: bucket, prefix: row.key) { page in
                    objects.append(contentsOf: page)
                    guard objects.count <= Self.enumerationLimit else {
                        throw StorageError.invalidRequest("More than \(Self.enumerationLimit.formatted()) objects are involved; work on a smaller folder.")
                    }
                    window?.updateBusy("Counting… \(objects.count.formatted()) objects")
                    return true
                }
            }
        }
        return objects
    }

    // MARK: Into this storage

    func upload(_ urls: [URL], bucket: String, prefix: String) {
        guard !urls.isEmpty, !refuseIfReadOnly() else { return }
        window?.runBusy("Preparing upload…") { [self] in
            let entries = try await Task.detached(priority: .userInitiated) { try UploadPlanner.plan(urls, destinationPrefix: prefix) }.value
            guard !entries.isEmpty else {
                showToast("Nothing to upload (hidden files and links are skipped).")
                return
            }
            let items = entries.map { entry in
                TransferItem(kind: .upload(file: entry.file, bucket: bucket, key: entry.key,
                                           options: ObjectWriteOptions(contentType: ContentTypes.guess(forKey: entry.key))), size: entry.size)
            }
            try await enqueue(items, title: { $0.count == 1 ? $0[0].displayName : "\($0.count.formatted()) files" },
                              direction: .upload, bucket: bucket, prefix: prefix)
        }
    }

    /// Copies or moves rows of `sourceBucket` inside the storage (folders keep their name).
    func transfer(_ rows: [ListingRow], from sourceBucket: String, to bucket: String, prefix: String, move: Bool, renameTo: String? = nil) {
        guard !rows.isEmpty, !refuseIfReadOnly() else { return }
        if move, rows.contains(where: { $0.kind == .version }) {
            showToast("Versions can be copied or restored, not moved.", isError: true)
            return
        }
        if rows.contains(where: { $0.kind == .version }), rows.contains(where: { $0.kind != .version }) {
            showToast("Select either versions or current objects, not both.", isError: true)
            return
        }
        for row in rows where row.isFolder && bucket == sourceBucket && prefix.hasPrefix(row.key) {
            showToast("Cannot \(move ? "move" : "copy") “\(row.name)” into itself.", isError: true)
            return
        }
        window?.runBusy("Preparing…") { [self] in
            var items: [TransferItem] = []
            let movesWholeFolders = move && capabilities.supports(.nativeFolders)
            for row in rows {
                let newBase = prefix + (renameTo ?? row.name) + (row.isFolder ? "/" : "")
                if movesWholeFolders {
                    if bucket == sourceBucket, newBase == row.key { continue }
                    items.append(TransferItem(kind: .copy(CopyObjectRequest(sourceBucket: sourceBucket, sourceKey: row.key, destinationBucket: bucket,
                                                                            destinationKey: newBase), size: row.size, deleteSource: true), size: row.size))
                    continue
                }
                for object in try await expand([row], in: sourceBucket) {
                    let destinationKey = row.isFolder ? KeyRewrite.moved(key: object.key, from: row.key, to: newBase) : newBase
                    if bucket == sourceBucket && destinationKey == object.key { continue }
                    let request = CopyObjectRequest(sourceBucket: sourceBucket, sourceKey: object.key,
                                                    sourceVersionID: row.kind == .version ? row.version?.versionID : nil,
                                                    destinationBucket: bucket, destinationKey: destinationKey)
                    items.append(TransferItem(kind: .copy(request, size: object.size, deleteSource: move), size: object.size))
                }
            }
            guard !items.isEmpty else {
                showToast("Nothing to \(move ? "move" : "copy").")
                return
            }
            let verb = renameTo != nil ? "Renaming" : (move ? "Moving" : "Copying")
            // Moving in place never replaces anything: the service refuses it.
            try await enqueue(items, title: { rows.count == 1 ? "\(verb) \(rows[0].name)" : "\(verb) \($0.count.formatted()) objects" },
                              direction: move ? .move : .copy, bucket: bucket, prefix: prefix, checksConflicts: !movesWholeFolders)
        }
    }

    /// Copies files and folders of another storage into this one.
    func receive(_ dragged: DragItems, from source: WorkspaceModel, bucket: String, prefix: String) {
        guard !refuseIfReadOnly() else { return }
        window?.runBusy("Preparing…") { [self] in
            let origin = StorageSource(source.storage)
            var items: [TransferItem] = []
            for row in dragged.rows {
                let newBase = prefix + row.name + (row.isFolder ? "/" : "")
                var objects = try await source.expand([row], in: dragged.bucket)
                if objects.isEmpty, row.isFolder { objects = [ObjectEntry(key: row.key, size: 0)] }
                for object in objects {
                    let key = row.isFolder ? KeyRewrite.moved(key: object.key, from: row.key, to: newBase) : newBase
                    items.append(TransferItem(kind: .relay(from: origin, sourceBucket: dragged.bucket,
                                                           source: ObjectReference(key: object.key, versionID: row.version?.versionID),
                                                           bucket: bucket, key: key), size: object.size))
                }
            }
            guard !items.isEmpty else {
                showToast("Nothing to copy.")
                return
            }
            try await enqueue(items, title: { dragged.rows.count == 1 ? "Copying \(dragged.rows[0].name)" : "Copying \($0.count.formatted()) files" },
                              direction: .copy, bucket: bucket, prefix: prefix)
            window?.showTransfers = true
        }
    }

    /// Starts the transfer, after asking about files it would replace.
    private func enqueue(_ items: [TransferItem], title: @escaping ([TransferItem]) -> String, direction: TransferDirection,
                         bucket: String, prefix: String, checksConflicts: Bool = true) async throws {
        let place = "\(bucket)/\(prefix)"
        func start(_ items: [TransferItem]) async {
            guard !items.isEmpty else { return }
            await transfers.enqueue(title: title(items), subtitle: "to \(place)", direction: direction, items: items)
            if direction == .upload { window?.showTransfers = true }
        }
        let keys = checksConflicts ? items.compactMap(\.destinationKey).filter { !$0.hasSuffix("/") } : []
        let check = keys.isEmpty ? UploadConflictCheck() : try await UploadConflictCheck.run(keys: keys, under: prefix, bucket: bucket, storage: storage)
        try Task.checkCancellation()
        if check.isClear { return await start(items) }
        window?.conflict = KeyConflict(check: check, place: place) { skipped in
            Task { await start(skipped.isEmpty ? items : items.filter { !skipped.contains($0.destinationKey ?? "") }) }
        }
    }
}

extension TransferItem {
    /// The key an item writes.
    var destinationKey: String? {
        switch kind {
        case let .upload(_, _, key, _), let .relay(_, _, _, _, key): key
        case let .copy(request, _, _): request.destinationKey
        case .download, .delete: nil
        }
    }
}
