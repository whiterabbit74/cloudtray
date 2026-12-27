import Foundation
import os
import Testing
@testable import StorageKit

private final class TestCounter: Sendable {
    private let value = OSAllocatedUnfairLock<Int64>(initialState: 0)
    var total: Int64 { value.withLock { $0 } }
    @Sendable func add(_ bytes: Int64) { value.withLock { $0 += bytes } }
}

/// Runs against the system's own `sftp-server`, talked to directly, on a temporary folder.
@Suite struct SFTPTests {
    /// A folder that plays the server's disk.
    private final class Server {
        let folder: URL
        let storage: SFTPStorage

        init() throws {
            let folder = URL(fileURLWithPath: realpath(FileManager.default.temporaryDirectory.path, nil).map { String(cString: $0) }!)
                .appendingPathComponent("sftp-\(UUID().uuidString)", isDirectory: true)
            try FileManager.default.createDirectory(at: folder.appendingPathComponent("disk"), withIntermediateDirectories: true)
            self.folder = folder
            storage = SFTPStorage(folder: folder.appendingPathComponent("disk").path) { _ in
                let process = Process()
                process.executableURL = URL(fileURLWithPath: "/usr/libexec/sftp-server")
                return process
            }
        }

        deinit { try? FileManager.default.removeItem(at: folder) }

        func url(_ path: String) -> URL { folder.appendingPathComponent("disk/" + path) }
        func write(_ path: String, _ data: Data) throws {
            try FileManager.default.createDirectory(at: url(path).deletingLastPathComponent(), withIntermediateDirectories: true)
            try data.write(to: url(path))
        }
        func read(_ path: String) -> Data? { try? Data(contentsOf: url(path)) }
        func names(_ path: String = "") throws -> [String] { try FileManager.default.contentsOfDirectory(atPath: url(path).path).sorted() }
        func link(_ path: String, to target: URL) throws { try FileManager.default.createSymbolicLink(at: url(path), withDestinationURL: target) }
        func list(_ prefix: String = "", recursive: Bool = false, maxKeys: Int = 1000) async throws -> [String] {
            var keys: [String] = [], token: ListToken?
            repeat {
                let page = try await storage.listObjects(ListObjectsRequest(bucket: "disk", prefix: prefix, delimiter: recursive ? nil : "/",
                                                                            token: token, maxKeys: maxKeys))
                keys += page.commonPrefixes + page.objects.map(\.key)
                token = page.nextToken
            } while token != nil
            return keys
        }
    }

    private static func noise(_ count: Int) -> Data { Data((0..<count).map { UInt8(truncatingIfNeeded: $0 &* 2_654_435_761 >> 7) }) }

    private func code(_ body: () async throws -> Void) async -> String? {
        do { try await body() } catch { return (error as? StorageError)?.code ?? "\(error)" }
        return nil
    }

    @Test func listsFoldersFilesAndLinks() async throws {
        let server = try Server()
        try server.write("b/deep/x.txt", Data("x".utf8))
        try server.write("a ü.txt", Data("hello".utf8))
        try server.write("../outside/secret.txt", Data("s".utf8))
        try server.link("linked", to: server.folder.appendingPathComponent("outside"))
        try server.link("circle", to: server.folder.appendingPathComponent("disk"))
        try server.link("broken", to: server.url("nothing"))
        #expect(mkfifo(server.url("pipe").path, 0o600) == 0)

        #expect(try await server.storage.listBuckets().map(\.name) == ["disk"])
        #expect(try await server.list() == ["b/", "circle/", "linked/", "a ü.txt", "broken"])
        #expect(try await server.list(maxKeys: 2) == ["b/", "circle/", "linked/", "a ü.txt", "broken"])
        #expect(try await server.list("linked/") == ["linked/secret.txt"])
        #expect(try await server.list(recursive: true).sorted() == ["a ü.txt", "b/", "b/deep/", "b/deep/x.txt", "broken", "circle/", "linked/"])
        #expect(try await server.storage.headObject(bucket: "disk", key: "a ü.txt", versionID: nil).size == 5)
        #expect(await code { _ = try await server.storage.headObject(bucket: "disk", key: "b", versionID: nil) } == "NoSuchKey")
        for key in ["../outside/secret.txt", "b/../../outside/secret.txt", "b//deep"] {
            await #expect(throws: StorageError.self) { try await server.storage.headObject(bucket: "disk", key: key, versionID: nil) }
        }
        let usage = try #require(try await server.storage.usage(of: "disk"))
        #expect(usage.used > 0 && usage.total! > usage.used)
    }

    @Test func movesLargeFilesInBothDirections() async throws {
        let server = try Server()
        let data = Self.noise(5 << 20 | 12_345)
        let local = server.folder.appendingPathComponent("local")
        try data.write(to: local)
        let up = TestCounter(), down = TestCounter()
        _ = try await server.storage.putFile(bucket: "disk", key: "new/folder/file.bin", file: local, options: ObjectWriteOptions(), progress: up.add)
        #expect(server.read("new/folder/file.bin") == data)
        #expect(up.total == Int64(data.count))
        #expect(try server.names("new/folder") == ["file.bin"])

        let copy = server.folder.appendingPathComponent("copy")
        FileManager.default.createFile(atPath: copy.path, contents: nil)
        let handle = try FileHandle(forWritingTo: copy)
        let eTag = try await server.storage.headObject(bucket: "disk", key: "new/folder/file.bin", versionID: nil).eTag
        _ = try await server.storage.downloadObject(bucket: "disk", key: "new/folder/file.bin", versionID: nil, range: nil, ifMatch: eTag,
                                                    descriptor: handle.fileDescriptor, fileOffset: 0, progress: down.add)
        #expect(try Data(contentsOf: copy) == data)
        #expect(down.total == Int64(data.count))
        let part = try await server.storage.getObject(bucket: "disk", key: "new/folder/file.bin", versionID: nil,
                                                      range: ByteRange(first: 40_000, last: 139_999), maxBytes: 100_000)
        #expect(part.data == data[40_000..<140_000])
        #expect(await code {
            _ = try await server.storage.downloadObject(bucket: "disk", key: "new/folder/file.bin", versionID: nil, range: nil, ifMatch: "\"other\"",
                                                        descriptor: handle.fileDescriptor, fileOffset: 0, progress: nil)
        } == "PreconditionFailed")
    }

    @Test func replacingKeepsPermissionsLinksAndTheOldFileOnFailure() async throws {
        let server = try Server()
        try server.write("real.txt", Data("old".utf8))
        try FileManager.default.setAttributes([.posixPermissions: 0o640], ofItemAtPath: server.url("real.txt").path)
        try server.link("link.txt", to: server.url("real.txt"))
        _ = try await server.storage.putObject(bucket: "disk", key: "link.txt", body: Data("new".utf8), options: ObjectWriteOptions(), progress: nil)
        #expect(server.read("real.txt") == Data("new".utf8))
        #expect(try FileManager.default.attributesOfItem(atPath: server.url("real.txt").path)[.posixPermissions] as? Int == 0o640)
        #expect(try FileManager.default.destinationOfSymbolicLink(atPath: server.url("link.txt").path) == server.url("real.txt").path)

        // A cancelled upload leaves the file as it was and nothing beside it.
        let large = server.folder.appendingPathComponent("large")
        try Self.noise(20 << 20).write(to: large)
        let counter = TestCounter()
        let upload = Task { [storage = server.storage] in try await storage.putFile(bucket: "disk", key: "real.txt", file: large, options: ObjectWriteOptions(), progress: counter.add) }
        while counter.total < 1 << 20 { await Task.yield() }
        upload.cancel()
        await #expect(throws: (any Error).self) { try await upload.value }
        #expect(server.read("real.txt") == Data("new".utf8))
        #expect(try server.names() == ["link.txt", "real.txt"])
        #expect(counter.total == 0)

        try server.write("folder/x", Data())
        #expect(await code { _ = try await server.storage.putObject(bucket: "disk", key: "folder", body: Data(), options: ObjectWriteOptions(), progress: nil) }
            == "AlreadyExists")
    }

    @Test func movingNeverReplacesAndCopyingDoes() async throws {
        let server = try Server()
        try server.write("a/1.txt", Data("1".utf8))
        try server.write("b/1.txt", Data("other".utf8))
        func request(_ from: String, _ to: String) -> CopyObjectRequest {
            CopyObjectRequest(sourceBucket: "disk", sourceKey: from, destinationBucket: "disk", destinationKey: to)
        }
        #expect(await code { try await server.storage.moveObject(request("a/1.txt", "b/1.txt")) } == "AlreadyExists")
        #expect(await code { try await server.storage.moveObject(request("a/", "b/")) } == "AlreadyExists")
        await #expect(throws: StorageError.self) { try await server.storage.moveObject(request("a/", "a/inside/")) }
        #expect(server.read("a/1.txt") == Data("1".utf8))
        try await server.storage.moveObject(request("a/", "new/place/a/"))
        #expect(server.read("new/place/a/1.txt") == Data("1".utf8))
        #expect(try server.names() == ["b", "new"])
        _ = try await server.storage.copyObject(request("new/place/a/1.txt", "b/1.txt"))
        #expect(server.read("b/1.txt") == Data("1".utf8))
        #expect(server.read("new/place/a/1.txt") == Data("1".utf8))
    }

    @Test func deletingAFolderNeverFollowsLinks() async throws {
        let server = try Server()
        for index in 0..<150 { try server.write("folder/deep/\(index).txt", Data("x".utf8)) }
        try server.write("../outside/keep.txt", Data("keep".utf8))
        let outside = server.folder.appendingPathComponent("outside")
        try server.link("folder/link", to: outside)
        try server.link("direct", to: outside)
        try server.write("file", Data())

        try await server.storage.deleteObject(bucket: "disk", key: "folder", versionID: nil) // a file's name: not this folder
        try await server.storage.deleteObject(bucket: "disk", key: "file/", versionID: nil)
        #expect(try server.names() == ["direct", "file", "folder"])
        let result = try await server.storage.deleteObjects(bucket: "disk", objects: ["folder/", "direct/", "gone"].map { ObjectReference(key: $0) })
        #expect(result.failures.isEmpty)
        #expect(try server.names() == ["file"])
        #expect(try FileManager.default.contentsOfDirectory(atPath: outside.path) == ["keep.txt"])
        await #expect(throws: StorageError.self) { try await server.storage.deleteObject(bucket: "disk", key: "", versionID: nil) }
        await #expect(throws: StorageError.self) { try await server.storage.deleteObject(bucket: "disk", key: "../outside/", versionID: nil) }
    }

    @Test func readsAddresses() {
        func parsed(_ text: String) -> String? { SSHServer.parse(text).map { "\($0.host)|\($0.port.map(String.init) ?? "")" } }
        #expect(parsed("example.com") == "example.com|")
        #expect(parsed(" sftp://example.com:2222/ ") == "example.com|2222")
        #expect(parsed("[2001:db8::1]:22") == "2001:db8::1|22")
        #expect(parsed("2001:db8::1") == "2001:db8::1|")
        for bad in ["", "-oProxyCommand=x", "a b", "host:0", "host:99999", "host;ls", "$(id)", "a\nb", "user@host"] { #expect(parsed(bad) == nil) }
    }

    /// The whole way through `ssh` and a private `sshd` on this Mac, with keys made for the test only.
    @Test func signsInThroughSSHAndChecksTheServersKey() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("sshd-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: folder) }
        func run(_ tool: String, _ arguments: [String]) throws {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: tool)
            process.arguments = arguments
            process.standardOutput = FileHandle.nullDevice
            try process.run()
            process.waitUntilExit()
        }
        try run("/usr/bin/ssh-keygen", ["-q", "-t", "ed25519", "-N", "", "-f", folder.path + "/host"])
        try run("/usr/bin/ssh-keygen", ["-q", "-t", "ed25519", "-N", "pass phrase", "-f", folder.path + "/user"])
        let port = Int.random(in: 40_000..<60_000)
        let daemon = Process()
        daemon.executableURL = URL(fileURLWithPath: "/usr/sbin/sshd")
        daemon.arguments = ["-D", "-e", "-f", "/dev/null", "-h", folder.path + "/host", "-p", String(port)] + ["ListenAddress=127.0.0.1", "PidFile=none",
            "StrictModes=no", "UsePAM=no", "AuthorizedKeysFile=\(folder.path)/user.pub", "Subsystem=sftp /usr/libexec/sftp-server"].flatMap { ["-o", $0] }
        daemon.standardError = FileHandle.nullDevice
        try daemon.run()
        defer { daemon.terminate() }

        var server = try #require(SSHServer(address: "127.0.0.1:\(port)", user: NSUserName(), authentication: .key(file: folder.path + "/user"), secret: "pass phrase"))
        let isolated = ["-F", "/dev/null"] // not the settings of whoever runs the tests
        var keys: [SSHServer.HostKey] = []
        for _ in 0..<50 where keys.isEmpty {
            keys = (try? await server.fetchHostKeys(configuration: isolated)) ?? []
            if keys.isEmpty { try await Task.sleep(for: .milliseconds(100)) }
        }
        #expect(keys.count == 1 && keys[0].type == "ED25519" && keys[0].fingerprint.hasPrefix("SHA256:"))

        func connect(_ server: SSHServer) async throws -> [String] {
            try await SFTPStorage(folder: "") { try server.launch($0, configuration: isolated) }.listBuckets().map(\.name)
        }
        #expect(await code { _ = try await connect(server) } == SSHServer.unknownHostKey)
        server.hostKeys = keys.map(\.line)
        #expect(try await connect(server) == ["Home", "Root"])
        var wrong = server
        wrong.secret = "wrong"
        #expect(await code { _ = try await connect(wrong) } == "AccessDenied")
        // Another key for the same address: what an interception looks like.
        let other = try String(contentsOfFile: folder.path + "/user.pub", encoding: .utf8).split(separator: " ")[1]
        wrong = server
        wrong.hostKeys = ["[127.0.0.1]:\(port) ssh-ed25519 \(other)"]
        #expect(await code { _ = try await connect(wrong) } == SSHServer.hostKeyChanged)
    }
}
