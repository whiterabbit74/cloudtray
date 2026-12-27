import CryptoKit
import Foundation
import os
import Testing
@testable import StorageKit

/// A small Yandex.Disk: paths, temporary links, background operations and a trash.
private final class FakeYandexDisk: Sendable {
    struct State: Sendable {
        /// Content by path below the root; nil for folders.
        var items: [String: Data?] = [:]
        var trash: [String] = []
        var polls = 0
        var failUploads = 0
        /// Requests that carried the token to a server that must not see it.
        var leaks = 0
    }

    let state: OSAllocatedUnfairLock<State>

    init(folders: [String] = [], files: [String: String] = [:]) {
        var items: [String: Data?] = [:]
        for folder in folders { items.updateValue(nil, forKey: folder) }
        for (path, text) in files { items.updateValue(Data(text.utf8), forKey: path) }
        state = OSAllocatedUnfairLock(initialState: State(items: items))
    }

    var paths: [String] { state.withLock { $0.items.keys.sorted() } }
    func text(_ path: String) -> String? { state.withLock { $0.items[path] ?? nil }.map { String(decoding: $0, as: UTF8.self) } }

    func storage() -> (YandexDiskStorage, FakeTransport) {
        let transport = FakeTransport { [self] request, _ in answer(request) }
        return (YandexDiskStorage(client: OAuthClient(id: "client", secret: ""),
                                  tokens: OAuthTokens(refreshToken: "r", accessToken: "token", expiresAt: Date().addingTimeInterval(3600)), transport: transport,
                                  retryPolicy: RetryPolicy(maxAttempts: 3, random: { 0.5 }, sleep: { _ in })), transport)
    }

    private static func json(_ value: Any, _ status: Int = 200) -> HTTPResponse {
        HTTPResponse(statusCode: status, body: (try? JSONSerialization.data(withJSONObject: value)) ?? Data())
    }

    private static func resource(_ path: String, _ data: Data?) -> [String: Any] {
        var json: [String: Any] = ["name": path.split(separator: "/").last.map(String.init) ?? "disk", "path": "disk:/" + path, "type": data == nil ? "dir" : "file"]
        if let data {
            json["size"] = data.count
            json["md5"] = Insecure.MD5.hash(data: data).map { String(format: "%02x", $0) }.joined()
        }
        return json
    }

    private func answer(_ request: HTTPRequest) -> HTTPResponse {
        state.withLock { state in
            let query = Fixtures.query(request)
            let hasToken = request.header("authorization") != nil
            switch request.url.host {
            case "uploader.example":
                if hasToken { state.leaks += 1 }
                if state.failUploads > 0 {
                    state.failUploads -= 1
                    return HTTPResponse(statusCode: 503)
                }
                state.items.updateValue(request.body ?? Data(), forKey: query["to"] ?? "")
                return HTTPResponse(statusCode: 201)
            case "downloader.disk.yandex.ru":
                return HTTPResponse(statusCode: 302, headers: ["Location": "https://storage.example/?from=\(query["from"] ?? "")"])
            case "storage.example":
                if hasToken { state.leaks += 1 }
                let data = (state.items[query["from"] ?? ""] ?? nil) ?? Data()
                guard let range = request.header("range") else { return HTTPResponse(statusCode: 200, body: data) }
                let bounds = range.dropFirst(6).split(separator: "-").compactMap { Int($0) }
                return HTTPResponse(statusCode: 206, body: data.subdata(in: bounds[0]..<min(bounds[1] + 1, data.count)))
            default: break
            }
            guard request.header("authorization") == "OAuth token" else { return Self.json(["error": "UnauthorizedError"], 401) }
            func key(_ name: String) -> String { String((query[name] ?? "").dropFirst("disk:/".count)) }
            func parentExists(_ path: String) -> Bool {
                let parent = path.split(separator: "/").dropLast().joined(separator: "/")
                return parent.isEmpty || state.items[parent] != nil
            }
            let path = key("path")
            let conflict = Self.json(["error": "Conflict", "description": "conflict"], 409)
            switch (request.method, request.url.path.dropFirst("/v1/disk".count)) {
            case ("GET", ""):
                return Self.json(["total_space": 1000, "used_space": 1200])
            case ("GET", "/resources"):
                guard path.isEmpty || state.items[path] != nil else { return Self.json(["error": "DiskNotFoundError"], 404) }
                var json = Self.resource(path, path.isEmpty ? nil : state.items[path] ?? nil)
                if json["type"] as? String == "dir" {
                    let children = state.items.filter { $0.key.split(separator: "/").dropLast().joined(separator: "/") == path }.sorted { $0.key < $1.key }
                    let offset = Int(query["offset"] ?? "") ?? 0
                    let page = children.dropFirst(offset).prefix(Int(query["limit"] ?? "") ?? 20)
                    json["_embedded"] = ["total": children.count, "items": page.map { Self.resource($0.key, $0.value) }] as [String: Any]
                }
                return Self.json(json)
            case ("PUT", "/resources"):
                guard state.items[path] == nil, parentExists(path) else { return conflict }
                state.items.updateValue(nil, forKey: path)
                return Self.json(["href": ""], 201)
            case ("GET", "/resources/upload"):
                guard parentExists(path) else { return conflict }
                return Self.json(["href": "https://uploader.example/?to=\(path)"])
            case ("GET", "/resources/download"):
                return Self.json(["href": "https://downloader.disk.yandex.ru/?from=\(path)"])
            case ("POST", "/resources/move"), ("POST", "/resources/copy"):
                let from = key("from")
                guard state.items[path] == nil || query["overwrite"] == "true", parentExists(path) else { return conflict }
                for (old, data) in state.items where old == from || old.hasPrefix(from + "/") {
                    state.items.updateValue(data, forKey: path + old.dropFirst(from.count))
                    if request.url.path.hasSuffix("move") { state.items.removeValue(forKey: old) }
                }
                return Self.json(["href": "https://cloud-api.yandex.net/v1/disk/operations/1"], 202)
            case ("GET", "/operations/1"):
                state.polls += 1
                return Self.json(["status": state.polls < 3 ? "in-progress" : "success"])
            case ("DELETE", "/resources"):
                guard query["permanently"] == "false" else { return HTTPResponse(statusCode: 400) }
                state.trash.append(path)
                state.items = state.items.filter { $0.key != path && !$0.key.hasPrefix(path + "/") }
                return HTTPResponse(statusCode: 204)
            default: return HTTPResponse(statusCode: 400)
            }
        }
    }
}

struct YandexDiskTests {
    private let bucket = "Disk"

    @Test func listsInPagesAndRecursively() async throws {
        let disk = FakeYandexDisk(folders: ["a", "a/b"], files: ["a/1": "x", "a/2": "x", "a/b/3": "x"])
        let (storage, _) = disk.storage()
        #expect(try await storage.listBuckets().map(\.name) == [bucket])
        func keys(_ prefix: String, _ delimiter: String?, limit: Int) async throws -> [String] {
            var request = ListObjectsRequest(bucket: bucket, prefix: prefix, delimiter: delimiter, maxKeys: limit)
            var keys: [String] = []
            repeat {
                let page = try await storage.listObjects(request)
                keys += page.commonPrefixes + page.objects.map(\.key)
                request.token = page.nextToken
            } while request.token != nil
            return keys.sorted()
        }
        #expect(try await keys("a/", "/", limit: 1) == ["a/1", "a/2", "a/b/"])
        #expect(try await keys("a/", nil, limit: 1000) == ["a/", "a/1", "a/2", "a/b/", "a/b/3"])
        #expect(try await keys("none/", "/", limit: 10).isEmpty)
    }

    @Test func uploadsWholeFilesIntoNewFoldersAndRetries() async throws {
        let disk = FakeYandexDisk(folders: ["taken"], files: ["taken/inside": "keep"])
        disk.state.withLock { $0.failUploads = 1 }
        let (storage, _) = disk.storage()
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("cloudtray-test-\(UUID().uuidString)")
        try Data("hello".utf8).write(to: file)
        defer { try? FileManager.default.removeItem(at: file) }
        let sent = OSAllocatedUnfairLock<Int64>(initialState: 0)
        func upload(_ key: String) async throws {
            _ = try await ObjectUploader(storage: storage, limiter: AsyncLimiter(limit: 2))
                .upload(file: file, bucket: bucket, key: key, options: .init(), partSize: 5 << 20, progress: { delta in sent.withLock { $0 += delta } },
                        onCheckpoint: { _ in })
        }
        try await upload("new/deep/f.txt")
        #expect(disk.text("new/deep/f.txt") == "hello")
        #expect(sent.withLock { $0 } == 5)
        // A file must never replace a folder.
        await #expect(throws: StorageError.self) { try await upload("taken") }
        #expect(disk.text("taken/inside") == "keep")
        #expect(disk.state.withLock { $0.leaks } == 0)
    }

    @Test func downloadsThroughRedirectsWithoutTheToken() async throws {
        let text = String(repeating: "0123456789", count: 250_000)
        let disk = FakeYandexDisk(files: ["big": text])
        let (storage, _) = disk.storage()
        let target = FileManager.default.temporaryDirectory.appendingPathComponent("cloudtray-test-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: target) }
        try await ObjectDownloader(storage: storage, limiter: AsyncLimiter(limit: 4), chunkSize: 1 << 20)
            .download(bucket: bucket, key: "big", versionID: nil, to: target, progress: { _ in })
        #expect(try String(contentsOf: target, encoding: .utf8) == text)
        #expect(disk.state.withLock { $0.leaks } == 0)
    }

    @Test func movesWaitsForTheServiceAndDeletesToTrash() async throws {
        let disk = FakeYandexDisk(folders: ["a", "b"], files: ["a/1": "one", "b/1": "other"])
        let (storage, _) = disk.storage()
        func move(_ source: String, _ destination: String) async throws {
            try await storage.moveObject(CopyObjectRequest(sourceBucket: bucket, sourceKey: source, destinationBucket: bucket, destinationKey: destination))
        }
        await #expect(performing: { try await move("a/1", "b/1") }, throws: { ($0 as? StorageError)?.code == "AlreadyExists" })
        try await move("a/", "new/place/")
        #expect(disk.text("new/place/1") == "one" && disk.text("b/1") == "other")
        #expect(disk.state.withLock { $0.polls } == 3)
        _ = try await storage.copyObject(CopyObjectRequest(sourceBucket: bucket, sourceKey: "new/place/1", destinationBucket: bucket, destinationKey: "b/1"))
        #expect(disk.text("b/1") == "one" && disk.text("new/place/1") == "one")
        // A key without the slash means a file, so the folder stays.
        try await storage.deleteObject(bucket: bucket, key: "b", versionID: nil)
        #expect(disk.paths.contains("b"))
        try await storage.deleteObject(bucket: bucket, key: "b/", versionID: nil)
        #expect(disk.state.withLock { $0.trash } == ["b"])
        await #expect(throws: StorageError.self) { try await storage.deleteObject(bucket: bucket, key: "", versionID: nil) }
    }

    /// A disk whose plan ended holds more than it may; the free space must not turn negative.
    @Test func reportsSpace() async throws {
        let (storage, _) = FakeYandexDisk().storage()
        let usage = try #require(try await storage.usage(of: bucket))
        #expect(usage == StorageUsage(used: 1200, total: 1000) && usage.free == 0 && usage.fraction == 1)
        let (drive, _) = FakeGoogleDrive().storage()
        #expect(try await drive.usage(of: "My Drive") == StorageUsage(used: 250, total: 1000))
        #expect(try await drive.usage(of: "Team") == nil)
    }
}
