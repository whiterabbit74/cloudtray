@testable import CloudtrayKit
import Foundation
import StorageKit
import Testing

/// What the Mac's file system sends to a disk. Nothing is mounted: the requests come from here.
struct DiskTests {
    private struct Disk {
        let storage = FakeStorage()
        let server: DiskServer
        let port: UInt16

        init(readOnly: Bool = false, onlyBucket: String? = "b") async throws {
            storage.put("b", "a/one.txt", "one")
            storage.put("b", "a/two.txt", "two")
            storage.put("b", "top & <x>.txt", "0123456789")
            let volume = try DiskVolume(storage: readOnly ? ReadOnlyStorage(storage) : storage, buckets: [], onlyBucket: onlyBucket, partSize: 8 << 20)
            server = try DiskServer(volume: volume, base: ["disk", "My b"])
            port = try await server.start()
        }

        func send(_ method: String, _ path: String, _ headers: [String: String] = [:], body: String? = nil,
                  password: String? = nil) async throws -> (status: Int, text: String, headers: [AnyHashable: Any]) {
            var request = URLRequest(url: try #require(URL(string: "http://127.0.0.1:\(port)/disk/My%20b/" + path)), cachePolicy: .reloadIgnoringLocalCacheData)
            request.httpMethod = method
            request.httpBody = body.map { Data($0.utf8) }
            for (name, value) in headers { request.setValue(value, forHTTPHeaderField: name) }
            request.setValue("Basic " + Data("\(DiskServer.user):\(password ?? server.password)".utf8).base64EncodedString(), forHTTPHeaderField: "Authorization")
            let session = URLSession(configuration: .ephemeral)
            defer { session.finishTasksAndInvalidate() }
            let (data, response) = try await session.data(for: request)
            let answer = try #require(response as? HTTPURLResponse)
            return (answer.statusCode, String(decoding: data, as: UTF8.self), answer.allHeaderFields)
        }

        func move(_ from: String, _ to: String, overwrite: String = "T") async throws -> Int {
            try await send("MOVE", from, ["Destination": "http://127.0.0.1:\(port)/disk/My%20b/\(to)", "Overwrite": overwrite]).status
        }

        func text(_ key: String) -> String? { storage.stored("b", key).map { String(decoding: $0.data, as: UTF8.self) } }
        var keys: [String] { storage.state.withLock { $0.buckets["b"]?.keys.sorted() ?? [] } }
    }

    /// macOS cuts longer addresses, and Finder then does not show the disk.
    @Test func addressesFitWhateverTheName() {
        #expect(DiskMount.names(for: "Google Drive").folder == "Google Drive")
        #expect(DiskMount.names(for: "Яндекс Диск").folder == "Yandeks Disk")
        for name in ["", "...", "Google Drive", "Яндекс Диск", "a/b:c", "数据备份", "🗂️", String(repeating: "Очень длинное имя ", count: 9), String(repeating: "x", count: 200)] {
            let (host, folder) = DiskMount.names(for: name)
            var address = URLComponents()
            (address.scheme, address.host, address.port, address.path) = ("http", host, 65535, "/cloudtray-disk/\(folder)/")
            #expect((address.string ?? "").utf8.count <= DiskMount.longestAddress, "\(name)")
            #expect(!folder.isEmpty)
        }
    }

    @Test func nobodyElseGetsIn() async throws {
        let disk = try await Disk()
        defer { disk.server.stop() }
        #expect(try await disk.send("PROPFIND", "", ["Depth": "1"], password: "guess").status == 401)
        #expect(try await disk.send("PUT", "x.txt", body: "x", password: "").status == 401)
        #expect(disk.storage.calls.isEmpty && disk.text("x.txt") == nil)
        #expect(DiskServer.path("/a/../b") == nil && DiskServer.path("/a/%2e%2e/b") == nil && DiskServer.path("/a%2Fb") == nil)
    }

    @Test func listsAndReads() async throws {
        let disk = try await Disk()
        defer { disk.server.stop() }
        let root = try await disk.send("PROPFIND", "", ["Depth": "1"])
        #expect(root.status == 207)
        let document = try XMLDocument(xmlString: root.text)
        #expect(try document.nodes(forXPath: "//*[local-name()='href']").compactMap(\.stringValue).sorted()
            == ["/disk/My%20b/", "/disk/My%20b/a/", "/disk/My%20b/top%20%26%20%3Cx%3E.txt"])
        #expect(try await disk.send("GET", "top%20%26%20%3Cx%3E.txt").text == "0123456789")
        let part = try await disk.send("GET", "top%20%26%20%3Cx%3E.txt", ["Range": "bytes=3-5"])
        #expect(part.status == 206 && part.text == "345" && part.headers["Content-Range"] as? String == "bytes 3-5/10")
        #expect(try await disk.send("GET", "missing").status == 404)
        // Once listed, a folder answers for its files.
        #expect(disk.storage.calls.filter { $0 == "listObjects" }.count == 1)
    }

    @Test func readsLargeFilesInParts() async throws {
        let disk = try await Disk()
        defer { disk.server.stop() }
        let text = String(repeating: "0123456789abcde\n", count: 1_200_000)
        disk.storage.put("b", "large.txt", text)
        #expect(try await disk.send("GET", "large.txt").text == text)
    }

    @Test func writesAndKeepsLitterAway() async throws {
        let disk = try await Disk()
        defer { disk.server.stop() }
        #expect(try await disk.send("PUT", "a/new.txt", body: "new").status == 201)
        #expect(try await disk.send("PUT", "a/new.txt", body: "newer").status == 204)
        #expect(try await disk.send("PUT", "missing/new.txt", body: "x").status == 409)
        #expect(try await disk.send("PUT", "a", body: "x").status == 405)
        #expect(disk.text("a/new.txt") == "newer" && disk.text("a/one.txt") == "one")
        #expect(try await disk.send("PUT", "a/._new.txt", body: "litter").status == 201)
        #expect(try await disk.send("PUT", "a/.DS_Store", body: "litter").status == 201)
        #expect(try await disk.send("GET", "a/._new.txt").text == "litter")
        #expect(!disk.keys.contains { $0.contains("._") || $0.contains(".DS_Store") })
        #expect(try await disk.send("MKCOL", "empty").status == 201)
        #expect(try await disk.send("MKCOL", "a").status == 405)
        #expect(disk.keys.contains("empty/"))
    }

    @Test func movesWithoutLosingAnything() async throws {
        let disk = try await Disk()
        defer { disk.server.stop() }
        disk.storage.put("b", "c/three.txt", "three")
        // A folder is never replaced, nor put into itself.
        #expect(try await disk.move("a", "c") == 412)
        #expect(try await disk.move("c/three.txt", "a") == 412)
        #expect(try await disk.move("a", "a/inside") == 409)
        #expect(try await disk.move("a/one.txt", "a/two.txt", overwrite: "F") == 412)
        #expect(disk.text("a/two.txt") == "two" && disk.text("c/three.txt") == "three")
        #expect(try await disk.move("a/one.txt", "a/two.txt") == 204)
        #expect(disk.text("a/two.txt") == "one" && disk.text("a/one.txt") == nil)
        #expect(try await disk.move("a", "d") == 201)
        #expect(disk.text("d/two.txt") == "one" && !disk.keys.contains { $0.hasPrefix("a/") })
        #expect(try await disk.send("GET", "d/two.txt").text == "one")
        // The folder stays when its last file goes.
        #expect(try await disk.send("DELETE", "d/two.txt").status == 204)
        #expect(disk.keys.contains("d/"))
        #expect(try await disk.send("DELETE", "c").status == 204)
        #expect(try await disk.send("DELETE", "").status == 403)
        #expect(disk.keys == ["d/", "top & <x>.txt"])
    }

    @Test func readOnlyAndBuckets() async throws {
        let disk = try await Disk(readOnly: true, onlyBucket: nil)
        defer { disk.server.stop() }
        #expect(try await disk.send("OPTIONS", "").headers["DAV"] as? String == "1")
        #expect(try await disk.send("GET", "b/a/one.txt").text == "one")
        #expect(try await disk.send("PUT", "b/a/one.txt", body: "x").status == 403)
        #expect(try await disk.send("DELETE", "b/a").status == 403)
        #expect(disk.text("a/one.txt") == "one")
    }
}
