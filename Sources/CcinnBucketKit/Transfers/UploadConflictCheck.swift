import Foundation
import StorageKit

/// Finds out which destination keys of an upload are already taken, before anything is replaced.
public struct UploadConflictCheck: Sendable, Equatable {
    /// Keys that exist.
    public var existing: Set<String>
    /// Keys whose existence could not be determined (no permission to look, or too many objects to list).
    public var unverified: Set<String>

    public init(existing: Set<String> = [], unverified: Set<String> = []) {
        self.existing = existing
        self.unverified = unverified
    }

    public var isClear: Bool { existing.isEmpty && unverified.isEmpty }

    /// Up to this many files are checked one by one; more are checked by listing.
    static let individualLimit = 20

    /// "Not found" is the only answer that means a key is free. A refused check leaves the key unverified, so the user
    /// decides (write-only keys can upload but not look); any other failure is thrown and nothing is uploaded.
    public static func run(keys: [String], under destination: String, bucket: String, storage: any ObjectStorage,
                           listingLimit: Int = 200_000) async throws -> UploadConflictCheck {
        var result = UploadConflictCheck()
        let wanted = Set(keys)
        if wanted.count <= individualLimit {
            for key in wanted {
                do {
                    _ = try await storage.headObject(bucket: bucket, key: key, versionID: nil)
                    result.existing.insert(key)
                } catch let error as StorageError where error.isNotFound {
                    continue
                } catch let error as StorageError where error.isAccessDenied {
                    result.unverified.insert(key)
                }
            }
            return result
        }
        let roots = Dictionary(grouping: wanted) { key -> String in
            let relative = key.dropFirst(destination.count)
            return relative.firstIndex(of: "/").map { destination + relative[...$0] } ?? destination
        }
        var seen = 0
        for (root, rootKeys) in roots {
            var isComplete = true
            do {
                try await ObjectEnumerator(storage: storage).forEachPage(bucket: bucket, prefix: root) { page in
                    guard seen < listingLimit else {
                        isComplete = false
                        return false
                    }
                    seen += page.count
                    for object in page where wanted.contains(object.key) { result.existing.insert(object.key) }
                    return true
                }
            } catch let error as StorageError where error.isAccessDenied {
                isComplete = false
            }
            if !isComplete { result.unverified.formUnion(rootKeys) }
        }
        result.unverified.subtract(result.existing)
        return result
    }
}
