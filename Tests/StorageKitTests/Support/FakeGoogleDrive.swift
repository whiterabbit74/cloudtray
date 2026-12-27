import CryptoKit
import Foundation
import os
@testable import StorageKit

/// A small Google Drive: folders, duplicate names, resumable uploads, trash and tokens that can expire.
final class FakeGoogleDrive: Sendable {
    struct Item: Sendable {
        var id: String
        var name: String
        var type = "application/octet-stream"
        var parent: String
        var data = Data()
        var isTrashed = false

        var json: [String: Any] {
            var json: [String: Any] = ["id": id, "name": name, "mimeType": type, "parents": [parent], "trashed": isTrashed,
                                       "modifiedTime": "2026-01-02T03:04:05.000Z", "webViewLink": "https://drive.google.com/\(id)"]
            if !type.hasPrefix("application/vnd.google-apps") {
                json["size"] = String(data.count)
                json["md5Checksum"] = Insecure.MD5.hash(data: data).map { String(format: "%02x", $0) }.joined()
            }
            return json
        }
    }

    struct Upload: Sendable {
        var id: String?
        var name: String
        var parent: String
        var received = Data()
    }

    struct State: Sendable {
        /// In order of creation.
        var items: [Item] = []
        var uploads: [Upload] = []
        var validToken = "token-1"
        var refreshes = 0
        /// Bytes an upload request may store before the connection "breaks" (once).
        var breakUploadAfter: Int?
        /// Changes a file's content in the middle of a download.
        var replaceDuringDownload: Data?
        var rateLimitNext = 0
    }

    let state = OSAllocatedUnfairLock(initialState: State())
    static let folder = "application/vnd.google-apps.folder"

    func add(_ id: String, _ name: String, in parent: String = "ROOT", type: String = "application/octet-stream", _ text: String = "") {
        state.withLock { $0.items.append(Item(id: id, name: name, type: type, parent: parent, data: Data(text.utf8))) }
    }

    func item(_ id: String) -> Item? { state.withLock { $0.items.first { $0.id == id } } }
    func items(named name: String) -> [Item] { state.withLock { $0.items.filter { $0.name == name } } }

    func storage(token: String? = "token-1") -> (GoogleDriveStorage, FakeTransport) {
        let transport = FakeTransport { [self] request, _ in try answer(request) }
        let tokens = OAuthTokens(refreshToken: "refresh", accessToken: token, expiresAt: Date().addingTimeInterval(3600))
        return (GoogleDriveStorage(client: OAuthClient(id: "client", secret: "secret"), tokens: tokens, transport: transport,
                                   retryPolicy: RetryPolicy(maxAttempts: 4, random: { 0.5 }, sleep: { _ in })), transport)
    }

    private static func json(_ value: Any, status: Int = 200, headers: [String: String] = [:]) -> HTTPResponse {
        HTTPResponse(statusCode: status, headers: headers, body: (try? JSONSerialization.data(withJSONObject: value)) ?? Data())
    }

    private static func error(_ status: Int, _ reason: String) -> HTTPResponse {
        json(["error": ["code": status, "message": reason, "errors": [["reason": reason]]]], status: status)
    }

    private func answer(_ request: HTTPRequest) throws -> HTTPResponse {
        try state.withLock { state in
            let query = Fixtures.query(request)
            if request.url.host == "oauth2.googleapis.com" {
                state.refreshes += 1
                return Self.json(["access_token": state.validToken, "expires_in": 3600])
            }
            guard request.header("authorization") == "Bearer \(state.validToken)" else { return Self.error(401, "authError") }
            if state.rateLimitNext > 0 {
                state.rateLimitNext -= 1
                return Self.error(403, "userRateLimitExceeded")
            }
            let body = (request.body.flatMap { try? JSONSerialization.jsonObject(with: $0) } as? [String: Any]) ?? [:]
            let path = request.url.path
            if path.hasPrefix("/session/") { return try session(request, &state) }
            if path == "/drive/v3/drives" { return Self.json(["drives": [["id": "SHARED", "name": "Team"]]]) }
            if path == "/drive/v3/about" { return Self.json(["storageQuota": ["limit": "1000", "usage": "250"]]) }
            if path == "/drive/v3/files", request.method == "GET" { return list(query, state) }
            if path == "/drive/v3/files" {
                let item = Item(id: "new\(state.items.count)", name: body["name"] as? String ?? "", type: body["mimeType"] as? String ?? "application/octet-stream",
                                parent: (body["parents"] as? [String])?.first ?? "ROOT")
                state.items.append(item)
                return Self.json(item.json)
            }
            if path.hasPrefix("/upload/drive/v3/files") {
                let id = path == "/upload/drive/v3/files" ? nil : request.url.lastPathComponent
                state.uploads.append(Upload(id: id, name: body["name"] as? String ?? "", parent: (body["parents"] as? [String])?.first ?? "ROOT"))
                return HTTPResponse(statusCode: 200, headers: ["Location": "https://www.googleapis.com/session/\(state.uploads.count - 1)"])
            }
            let parts = path.dropFirst("/drive/v3/files/".count).split(separator: "/").map(String.init)
            if parts.first == "root" { return Self.json(["id": "ROOT", "name": "My Drive", "mimeType": Self.folder]) }
            guard let index = state.items.firstIndex(where: { $0.id == parts.first }) else { return Self.error(404, "notFound") }
            if parts.last == "copy" {
                var copy = state.items[index]
                copy.id = "new\(state.items.count)"
                copy.name = body["name"] as? String ?? copy.name
                copy.parent = (body["parents"] as? [String])?.first ?? copy.parent
                state.items.append(copy)
                return Self.json(copy.json)
            }
            if parts.last == "export" { return HTTPResponse(statusCode: 200, body: Data("converted".utf8)) }
            if request.method == "PATCH" {
                if let name = body["name"] as? String { state.items[index].name = name }
                if let trashed = body["trashed"] as? Bool { state.items[index].isTrashed = trashed }
                if let parent = query["addParents"] {
                    guard query["removeParents"] == state.items[index].parent else { return Self.error(400, "invalidParents") }
                    state.items[index].parent = parent
                }
                return Self.json(state.items[index].json)
            }
            if query["alt"] == "media" {
                let data = state.items[index].data
                if let replacement = state.replaceDuringDownload { state.items[index].data = replacement }
                guard let range = request.header("range") else { return HTTPResponse(statusCode: 200, body: data) }
                let bounds = range.dropFirst("bytes=".count).split(separator: "-").compactMap { Int($0) }
                return HTTPResponse(statusCode: 206, body: data.subdata(in: bounds[0]..<min(bounds[1] + 1, data.count)))
            }
            return Self.json(state.items[index].json)
        }
    }

    private func list(_ query: [String: String], _ state: State) -> HTTPResponse {
        let text = query["q"] ?? ""
        let parent = text.dropFirst().prefix { $0 != "'" }
        let names = text.matches(of: /name = '((?:[^'\\]|\\.)*)'/).map { $0.1.replacingOccurrences(of: "\\'", with: "'").replacingOccurrences(of: "\\\\", with: "\\") }
        var found = state.items.filter { $0.parent == parent && !$0.isTrashed && (names.isEmpty || names.contains($0.name)) }
        if text.contains("mimeType = ") { found.removeAll { $0.type != Self.folder } }
        if text.contains("mimeType != ") { found.removeAll { $0.type == Self.folder } }
        // Folders first, then by name; equal names stay in order of creation.
        let sorted = found.enumerated().sorted { left, right in
            let leftKey = ((left.element.type == Self.folder ? "0" : "1") + left.element.name, left.offset)
            let rightKey = ((right.element.type == Self.folder ? "0" : "1") + right.element.name, right.offset)
            return leftKey < rightKey
        }.map(\.element)
        let start = query["pageToken"].flatMap(Int.init) ?? 0
        let end = min(start + (Int(query["pageSize"] ?? "") ?? 100), sorted.count)
        var answer: [String: Any] = ["files": sorted[start..<end].map(\.json)]
        if end < sorted.count { answer["nextPageToken"] = String(end) }
        return Self.json(answer)
    }

    private func session(_ request: HTTPRequest, _ state: inout State) throws -> HTTPResponse {
        guard let index = Int(request.url.lastPathComponent), state.uploads.indices.contains(index) else { return Self.error(404, "notFound") }
        let range = (request.header("content-range") ?? "").dropFirst("bytes ".count).split(separator: "/")
        let total = Int(range[1]) ?? 0
        if range[0] != "*" {
            let first = Int(range[0].split(separator: "-")[0]) ?? 0
            guard first == state.uploads[index].received.count else { return Self.error(400, "wrongOffset") }
            var body = request.body ?? Data()
            let isBroken = state.breakUploadAfter != nil
            if let limit = state.breakUploadAfter { body = Data(body.prefix(limit)) }
            state.breakUploadAfter = nil
            state.uploads[index].received.append(body)
            if isBroken { throw URLError(.networkConnectionLost) }
        }
        let upload = state.uploads[index]
        guard upload.received.count == total else {
            let headers = upload.received.isEmpty ? [:] : ["Range": "bytes=0-\(upload.received.count - 1)"]
            return HTTPResponse(statusCode: 308, headers: headers)
        }
        if let id = upload.id, let existing = state.items.firstIndex(where: { $0.id == id }) {
            state.items[existing].data = upload.received
            return Self.json(state.items[existing].json)
        }
        let item = Item(id: "upload\(index)", name: upload.name, parent: upload.parent, data: upload.received)
        if !state.items.contains(where: { $0.id == item.id }) { state.items.append(item) }
        return Self.json(item.json)
    }
}
