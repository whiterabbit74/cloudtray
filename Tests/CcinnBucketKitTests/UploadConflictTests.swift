import CcinnBucketKit
import Foundation
import StorageKit
import Testing

@Suite("Upload conflict check")
struct UploadConflictTests {
    private static func check(_ keys: [String], _ storage: FakeStorage, limit: Int = 200_000) async throws -> UploadConflictCheck {
        try await UploadConflictCheck.run(keys: keys, under: "in/", bucket: "b", storage: storage, listingLimit: limit)
    }

    @Test("existing keys are found one by one and by listing")
    func findsExisting() async throws {
        let storage = FakeStorage()
        storage.put("b", "in/a.txt", "x")
        storage.put("b", "in/dir/7", "x")
        #expect(try await Self.check(["in/a.txt", "in/new"], storage) == UploadConflictCheck(existing: ["in/a.txt"]))
        let many = (0..<30).map { "in/dir/\($0)" } + ["in/a.txt"]
        #expect(try await Self.check(many, storage) == UploadConflictCheck(existing: ["in/a.txt", "in/dir/7"]))
    }

    @Test("a refused check is not taken for a free key")
    func refused() async throws {
        let storage = FakeStorage()
        storage.state.withLock { $0.headError = StorageError(kind: .service, code: nil, message: "Forbidden", statusCode: 403) }
        #expect(try await Self.check(["in/a"], storage) == UploadConflictCheck(unverified: ["in/a"]))
    }

    @Test("a failed check stops the upload")
    func failed() async throws {
        let storage = FakeStorage()
        storage.state.withLock { $0.headError = StorageError(kind: .service, code: "InternalError", message: "oops", statusCode: 500) }
        await #expect(throws: StorageError.self) { _ = try await Self.check(["in/a"], storage) }
    }

    @Test("keys beyond the listing limit are unverified")
    func listingLimit() async throws {
        let storage = FakeStorage()
        for index in 0..<1_500 { storage.put("b", "in/dir/\(String(format: "%05d", index))", "x") }
        let keys = (0..<30).map { "in/dir/\(String(format: "%05d", $0 * 50))" }
        let result = try await Self.check(keys, storage, limit: 1_000)
        #expect(result.existing.count == 20)
        #expect(result.unverified.count == 10)
    }
}
