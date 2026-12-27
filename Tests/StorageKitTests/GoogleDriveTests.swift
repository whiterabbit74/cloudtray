import Foundation
import os
import Testing
@testable import StorageKit

struct GoogleDriveTests {
    private let drive = FakeGoogleDrive()
    private let bucket = "My Drive"

    private func temporaryFile(_ data: Data = Data()) throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("cloudtray-test-\(UUID().uuidString)")
        try data.write(to: url)
        return url
    }

    private func isCode(_ code: String) -> (any Error) -> Bool { { ($0 as? StorageError)?.code == code } }

    @Test func drivesAreBuckets() async throws {
        #expect(try await drive.storage().0.listBuckets().map(\.name) == ["My Drive", "Team"])
    }

    @Test func listsFoldersDuplicatesSlashesAndDocuments() async throws {
        drive.add("f", "Photos", type: FakeGoogleDrive.folder)
        drive.add("1", "a.txt", "old")
        drive.add("2", "a.txt", "newer")
        drive.add("3", "in/out", "x")
        drive.add("4", "Plan", type: "application/vnd.google-apps.document")
        let (storage, _) = drive.storage()
        let page = try await storage.listObjects(ListObjectsRequest(bucket: bucket))
        #expect(page.commonPrefixes == ["Photos/"])
        #expect(Set(page.objects.map(\.key)) == ["a.txt", "a ⟨2⟩.txt", "in\u{2215}out", "Plan.docx"])
        // Every listed key leads back to its own item.
        for (key, text) in [("a.txt", "old"), ("a ⟨2⟩.txt", "newer"), ("in\u{2215}out", "x"), ("Plan.docx", "converted")] {
            let data = try await storage.getObject(bucket: bucket, key: key, versionID: nil, range: nil, maxBytes: 100).data
            #expect(String(decoding: data, as: UTF8.self) == text)
            #expect(try await storage.headObject(bucket: bucket, key: key, versionID: nil).size == Int64(text.count))
        }
    }

    @Test func pagesFilterAndRecursion() async throws {
        drive.add("f", "dir", type: FakeGoogleDrive.folder)
        drive.add("g", "sub", in: "f", type: FakeGoogleDrive.folder)
        drive.add("h", "deep.txt", in: "g")
        for index in 0..<5 { drive.add("n\(index)", "n\(index)", in: "f") }
        let (storage, _) = drive.storage()
        func keys(_ request: ListObjectsRequest) async throws -> [String] {
            var request = request
            var keys: [String] = []
            repeat {
                let page = try await storage.listObjects(request)
                keys += page.objects.map(\.key)
                request.token = page.nextToken
            } while request.token != nil
            return keys
        }
        let filtered = try await keys(ListObjectsRequest(bucket: bucket, prefix: "dir/n", maxKeys: 2))
        #expect(filtered == (0..<5).map { "dir/n\($0)" })
        for limit in [2, 1000] {
            let all = try await keys(ListObjectsRequest(bucket: bucket, prefix: "dir/", delimiter: nil, maxKeys: limit))
            #expect(all.sorted() == (["dir/", "dir/sub/", "dir/sub/deep.txt"] + filtered).sorted())
        }
        let missing = try await storage.listObjects(ListObjectsRequest(bucket: bucket, prefix: "none/", delimiter: nil))
        #expect(missing.objects.isEmpty && !missing.isTruncated)
    }

    @Test func parallelUploadsCreateOneFolderAndReplaceKeepsTheFile() async throws {
        let (storage, _) = drive.storage()
        try await withThrowingTaskGroup(of: Void.self) { group in
            for index in 0..<4 {
                group.addTask { _ = try await storage.putObject(bucket: bucket, key: "new/deep/\(index)", body: Data("x".utf8), options: .init(), progress: nil) }
            }
            try await group.waitForAll()
        }
        #expect(drive.items(named: "new").count == 1 && drive.items(named: "deep").count == 1)
        _ = try await storage.putObject(bucket: bucket, key: "new/deep/0", body: Data("second".utf8), options: .init(), progress: nil)
        #expect(drive.items(named: "0").map { String(decoding: $0.data, as: UTF8.self) } == ["second"])
    }

    @Test func brokenUploadContinuesWhereItStopped() async throws {
        let data = Data((0..<(11 << 20)).map { UInt8(truncatingIfNeeded: $0 / 7) })
        let file = try temporaryFile(data)
        defer { try? FileManager.default.removeItem(at: file) }
        let (storage, transport) = drive.storage()
        drive.state.withLock { $0.breakUploadAfter = 3 << 20 }
        let sent = OSAllocatedUnfairLock<Int64>(initialState: 0)
        _ = try await ObjectUploader(storage: storage, limiter: AsyncLimiter(limit: 4))
            .upload(file: file, bucket: bucket, key: "big.bin", options: .init(), partSize: 5 << 20, progress: { delta in sent.withLock { $0 += delta } },
                    onCheckpoint: { _ in })
        #expect(drive.items(named: "big.bin").first?.data == data)
        #expect(sent.withLock { $0 } == Int64(data.count))
        #expect(transport.requests.contains { $0.header("content-range") == "bytes \(3 << 20)-\((5 << 20) - 1)/\(data.count)" })
    }

    @Test func pausedUploadResumesFromTheServersOffset() async throws {
        let data = Data(repeating: 7, count: 12 << 20)
        let (first, _) = drive.storage()
        let id = try await first.createMultipartUpload(bucket: bucket, key: "p", options: .init(), layout: UploadLayout(totalSize: 12 << 20, partSize: 5 << 20))
        _ = try await first.uploadPart(bucket: bucket, key: "p", uploadID: id, partNumber: 1, body: data.prefix(5 << 20), progress: nil)
        // Part 2 arrived only partly before the app quit.
        drive.state.withLock { $0.uploads[0].received.append(Data(repeating: 7, count: 1 << 20)) }
        let (second, _) = drive.storage()
        #expect(try await second.listParts(bucket: bucket, key: "p", uploadID: id).map(\.partNumber) == [1])
        for (number, size) in [(2, 5 << 20), (3, 2 << 20)] {
            _ = try await second.uploadPart(bucket: bucket, key: "p", uploadID: id, partNumber: number, body: Data(repeating: 7, count: size), progress: nil)
        }
        _ = try await second.completeMultipartUpload(bucket: bucket, key: "p", uploadID: id, parts: [])
        #expect(drive.items(named: "p").first?.data == data)
        // A saved transfer must not be able to send the token elsewhere.
        await #expect(performing: { try await second.listParts(bucket: bucket, key: "p", uploadID: "5:5:https://evil.example/googleapis.com") },
                      throws: isCode("NoSuchUpload"))
    }

    @Test func downloadNoticesAChangedFile() async throws {
        drive.add("1", "a.txt", "original")
        let target = try temporaryFile()
        defer { try? FileManager.default.removeItem(at: target) }
        let (storage, _) = drive.storage()
        let downloader = ObjectDownloader(storage: storage, limiter: AsyncLimiter(limit: 4))
        try await downloader.download(bucket: bucket, key: "a.txt", versionID: nil, to: target, progress: { _ in })
        #expect(try String(contentsOf: target, encoding: .utf8) == "original")
        drive.state.withLock { $0.replaceDuringDownload = Data("replaced".utf8) }
        await #expect(performing: { try await downloader.download(bucket: bucket, key: "a.txt", versionID: nil, to: target, progress: { _ in }) },
                      throws: isCode("PreconditionFailed"))
        #expect(try String(contentsOf: target, encoding: .utf8) == "original")
    }

    @Test func movesInPlaceNeverReplacesAndDeletesToTrash() async throws {
        drive.add("f", "from", type: FakeGoogleDrive.folder)
        drive.add("t", "to", type: FakeGoogleDrive.folder)
        drive.add("1", "a", in: "f")
        drive.add("2", "a", in: "t")
        drive.add("d", "Plan", in: "f", type: "application/vnd.google-apps.document")
        let (storage, _) = drive.storage()
        func move(_ source: String, _ destination: String) async throws {
            try await storage.moveObject(CopyObjectRequest(sourceBucket: bucket, sourceKey: source, destinationBucket: bucket, destinationKey: destination))
        }
        await #expect(performing: { try await move("from/a", "to/a") }, throws: isCode("AlreadyExists"))
        await #expect(throws: StorageError.self) { try await move("from/", "from/inside/") }
        // A copy replaces, and the old file can be restored from the trash.
        _ = try await storage.copyObject(CopyObjectRequest(sourceBucket: bucket, sourceKey: "from/a", destinationBucket: bucket, destinationKey: "to/a"))
        #expect(drive.item("2")?.isTrashed == true && drive.item("1")?.isTrashed == false)
        #expect(drive.items(named: "a").filter { $0.parent == "t" && !$0.isTrashed }.count == 1)
        try await move("from/a", "to/b")
        #expect(drive.item("1")?.name == "b" && drive.item("1")?.parent == "t")
        try await move("from/Plan.docx", "from/New.docx")
        #expect(drive.item("d")?.name == "New")
        // The old path of a moved folder is forgotten at once.
        try await move("from/", "to/moved/")
        #expect(drive.item("f")?.parent == "t")
        #expect(try await storage.listObjects(ListObjectsRequest(bucket: bucket, prefix: "from/")).objects.isEmpty)
        try await storage.deleteObject(bucket: bucket, key: "to/", versionID: nil)
        #expect(drive.item("t")?.isTrashed == true)
        await #expect(throws: StorageError.self) { try await storage.deleteObject(bucket: bucket, key: "", versionID: nil) }
    }

    @Test func googleDocumentsAreNotOverwritten() async throws {
        drive.add("d", "Plan", type: "application/vnd.google-apps.document")
        let (storage, _) = drive.storage()
        await #expect(throws: StorageError.self) {
            try await storage.putObject(bucket: bucket, key: "Plan.docx", body: Data("x".utf8), options: .init(), progress: nil)
        }
    }

    @Test func expiredTokenIsRenewedOnceAndRateLimitsAreWaitedOut() async throws {
        drive.add("1", "a.txt")
        drive.state.withLock { $0.validToken = "token-2" }
        let (storage, _) = drive.storage()
        async let first = storage.listBuckets()
        async let second = storage.listBuckets()
        _ = try await (first, second)
        #expect(drive.state.withLock { $0.refreshes } == 1)
        drive.state.withLock { $0.rateLimitNext = 2 }
        #expect(try await storage.listObjects(ListObjectsRequest(bucket: bucket)).objects.map(\.key) == ["a.txt"])
    }
}

struct OAuthTests {
    private let service = GoogleDriveStorage.signIn

    @Test func signInAcceptsOnlyItsOwnAnswer() async throws {
        let transport = FakeTransport(responses: [HTTPResponse(statusCode: 200, body: Data(#"{"access_token":"a","refresh_token":"r","expires_in":60}"#.utf8))])
        let signIn = OAuthSignIn(service: service, client: OAuthClient(id: "client", secret: ""), transport: transport, timeout: 20)
        let statuses = OSAllocatedUnfairLock<[Int]>(initialState: [])
        let tokens = try await signIn.run { page in
            let items = URLComponents(url: page, resolvingAgainstBaseURL: false)?.queryItems ?? []
            func value(_ name: String) -> String { items.first { $0.name == name }?.value ?? "" }
            #expect(value("code_challenge_method") == "S256" && value("access_type") == "offline")
            for state in ["forged", value("state")] {
                guard let url = URL(string: "\(value("redirect_uri"))?code=c%2F1&state=\(state)"),
                      let (_, response) = try? await URLSession.shared.data(from: url) else { continue }
                statuses.withLock { $0.append((response as? HTTPURLResponse)?.statusCode ?? 0) }
            }
        }
        #expect(statuses.withLock { $0 } == [400, 200])
        #expect(tokens.refreshToken == "r" && OAuthTokens(storedValue: tokens.storedValue)?.accessToken == "a")
        let body = String(decoding: transport.requests.first?.body ?? Data(), as: UTF8.self)
        #expect(body.contains("code=c%2F1") && body.contains("code_verifier=") && !body.contains("client_secret"))
    }

    @Test func replacedRefreshTokenIsReported() async throws {
        let transport = FakeTransport(responses: [HTTPResponse(statusCode: 200, body: Data(#"{"access_token":"a2","refresh_token":"r2","expires_in":3600}"#.utf8)),
                                                  HTTPResponse(statusCode: 400, body: Data(#"{"error":"invalid_grant"}"#.utf8))])
        let saved = OSAllocatedUnfairLock<OAuthTokens?>(initialState: nil)
        let source = OAuthTokenSource(endpoint: OAuthTokenEndpoint(service: service, client: OAuthClient(id: "c", secret: "s"), transport: transport),
                                      tokens: OAuthTokens(refreshToken: "r1"), onNewRefreshToken: { tokens in saved.withLock { $0 = tokens } })
        #expect(try await source.accessToken() == "a2")
        #expect(saved.withLock { $0?.refreshToken } == "r2")
        await #expect(performing: { try await source.accessToken(rejected: "a2") }, throws: { ($0 as? StorageError)?.code == "SignInExpired" })
    }
}
