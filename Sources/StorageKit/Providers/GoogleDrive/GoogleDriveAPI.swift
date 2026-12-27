import Foundation
import StorageSigning

/// Requests and answers of the Google Drive API v3 that the app uses.
struct GoogleDriveAPI: Sendable {
    static let base = "https://www.googleapis.com/drive/v3"
    static let uploadBase = "https://www.googleapis.com/upload/drive/v3"
    static let folderType = "application/vnd.google-apps.folder"
    static let nativePrefix = "application/vnd.google-apps."
    static let fileFields = "id,name,mimeType,size,md5Checksum,modifiedTime,parents,trashed,webViewLink"

    struct File: Decodable, Sendable {
        var id: String
        var name: String?
        var mimeType: String?
        var size: String?
        var md5Checksum: String?
        var modifiedTime: String?
        var parents: [String]?
        var trashed: Bool?
        var webViewLink: String?

        var isFolder: Bool { mimeType == GoogleDriveAPI.folderType }
        var byteCount: Int64 { size.flatMap(Int64.init) ?? 0 }
        var eTag: String? { md5Checksum.map { "\"\($0)\"" } }
        var modified: Date? { modifiedTime.flatMap(StorageDate.parseISO8601) }
        /// Google's own document types have no bytes of their own and are downloaded converted.
        var isNative: Bool { !isFolder && mimeType?.hasPrefix(GoogleDriveAPI.nativePrefix) == true }
        var export: Export? { isNative ? GoogleDriveAPI.exports[String((mimeType ?? "").dropFirst(GoogleDriveAPI.nativePrefix.count))] : nil }
        /// Name shown as a path component; converted documents carry the extension of what is downloaded.
        var component: String { DrivePath.component(name ?? id) + (export.map { "." + $0.fileExtension } ?? "") }
    }

    struct Export: Sendable {
        var fileExtension: String
        var mimeType: String
    }

    static let exports: [String: Export] = [
        "document": Export(fileExtension: "docx", mimeType: "application/vnd.openxmlformats-officedocument.wordprocessingml.document"),
        "spreadsheet": Export(fileExtension: "xlsx", mimeType: "application/vnd.openxmlformats-officedocument.spreadsheetml.sheet"),
        "presentation": Export(fileExtension: "pptx", mimeType: "application/vnd.openxmlformats-officedocument.presentationml.presentation"),
        "drawing": Export(fileExtension: "pdf", mimeType: "application/pdf"),
    ]

    struct FileList: Decodable, Sendable {
        var files: [File]
        var nextPageToken: String?
    }

    struct Drive: Decodable, Sendable {
        var id: String
        var name: String
        var createdTime: String?
    }

    struct DriveList: Decodable, Sendable {
        var drives: [Drive]
        var nextPageToken: String?
    }

    let http: DriveHTTP

    func files(query: String, orderBy: String, pageSize: Int, page: String? = nil) async throws -> FileList {
        var parameters = [QueryParameter("q", query), QueryParameter("orderBy", orderBy), QueryParameter("pageSize", String(pageSize)),
                          QueryParameter("fields", "nextPageToken,files(\(Self.fileFields))"),
                          QueryParameter("supportsAllDrives", "true"), QueryParameter("includeItemsFromAllDrives", "true")]
        if let page { parameters.append(QueryParameter("pageToken", page)) }
        return try await http.json(FileList.self, DriveRequest(url: try DriveHTTP.url(Self.base + "/files", parameters)))
    }

    func file(id: String) async throws -> File {
        try await http.json(File.self, DriveRequest(url: try fileURL(id, [QueryParameter("fields", Self.fileFields)])))
    }

    /// The account's space, which Drive shares with Mail and Photos. Accounts without a limit have no total.
    func usage() async throws -> StorageUsage? {
        struct About: Decodable, Sendable {
            struct Quota: Decodable, Sendable {
                var limit: String?
                var usage: String?
            }
            var storageQuota: Quota
        }
        let url = try DriveHTTP.url(Self.base + "/about", [QueryParameter("fields", "storageQuota(limit,usage)")])
        let quota = try await http.json(About.self, DriveRequest(url: url)).storageQuota
        return quota.usage.flatMap(Int64.init).map { StorageUsage(used: $0, total: quota.limit.flatMap(Int64.init)) }
    }

    func drives() async throws -> [Drive] {
        var drives: [Drive] = []
        var page: String?
        repeat {
            var parameters = [QueryParameter("pageSize", "100"), QueryParameter("fields", "nextPageToken,drives(id,name,createdTime)")]
            if let page { parameters.append(QueryParameter("pageToken", page)) }
            let list = try await http.json(DriveList.self, DriveRequest(url: try DriveHTTP.url(Self.base + "/drives", parameters)))
            drives += list.drives
            page = list.nextPageToken
        } while page != nil
        return drives
    }

    func create(_ metadata: [String: any Sendable]) async throws -> File {
        try await send("POST", try DriveHTTP.url(Self.base + "/files", [QueryParameter("supportsAllDrives", "true"), QueryParameter("fields", Self.fileFields)]),
                       metadata, isIdempotent: false)
    }

    func copy(id: String, _ metadata: [String: any Sendable]) async throws -> File {
        try await send("POST", try fileURL(id, path: "/copy", [QueryParameter("fields", Self.fileFields)]), metadata, isIdempotent: false)
    }

    @discardableResult
    func update(id: String, _ metadata: [String: any Sendable], addParent: String? = nil, removeParents: [String] = []) async throws -> File {
        var parameters = [QueryParameter("fields", Self.fileFields)]
        if let addParent { parameters.append(QueryParameter("addParents", addParent)) }
        if !removeParents.isEmpty { parameters.append(QueryParameter("removeParents", removeParents.joined(separator: ","))) }
        return try await send("PATCH", try fileURL(id, parameters), metadata, isIdempotent: true)
    }

    /// Replaces a file's content with nothing (an empty upload session is not allowed).
    func empty(id: String) async throws -> File {
        let url = try DriveHTTP.url(Self.uploadBase + "/files/" + PercentEncoding.encodeQueryComponent(id),
                                    [QueryParameter("uploadType", "media"), QueryParameter("supportsAllDrives", "true"), QueryParameter("fields", Self.fileFields)])
        return try await http.json(File.self, DriveRequest(method: "PATCH", url: url, headers: [HTTPHeader("Content-Type", "application/octet-stream")], body: Data()))
    }

    func contentURL(id: String) throws -> URL { try fileURL(id, [QueryParameter("alt", "media")]) }

    func export(id: String, mimeType: String) async throws -> Data {
        try await http.send(DriveRequest(url: try fileURL(id, path: "/export", [QueryParameter("mimeType", mimeType)]))).body
    }

    /// Starts a resumable upload of a new file, or of new content for the file `id`; returns the session's address.
    func startUpload(id: String?, _ metadata: [String: any Sendable], contentType: String?, size: Int64) async throws -> URL {
        let path = Self.uploadBase + "/files" + (id.map { "/" + PercentEncoding.encodeQueryComponent($0) } ?? "")
        let url = try DriveHTTP.url(path, [QueryParameter("uploadType", "resumable"), QueryParameter("supportsAllDrives", "true"),
                                           QueryParameter("fields", Self.fileFields)])
        let headers = [HTTPHeader("Content-Type", "application/json; charset=UTF-8"), HTTPHeader("X-Upload-Content-Length", String(size)),
                       HTTPHeader("X-Upload-Content-Type", contentType ?? "application/octet-stream")]
        // Repeating is safe: a session that was opened but never used creates nothing.
        let response = try await http.send(DriveRequest(method: id == nil ? "POST" : "PATCH", url: url, headers: headers, body: try Self.body(metadata)))
        guard let location = response.header("location") else { throw StorageError.invalidResponse("The service did not open an upload session.") }
        return try Self.sessionURL(location)
    }

    /// The user's token is sent to session addresses, so they must be Google's (they are also read back from saved transfers).
    static func sessionURL(_ text: String) throws -> URL {
        guard let url = URL(string: text), url.scheme == "https", let host = url.host, host == "googleapis.com" || host.hasSuffix(".googleapis.com"),
              url.user == nil, url.port == nil || url.port == 443 else {
            throw StorageError(kind: .service, code: "NoSuchUpload", message: "The upload session is not valid.", statusCode: 404)
        }
        return url
    }

    private func fileURL(_ id: String, path: String = "", _ parameters: [QueryParameter]) throws -> URL {
        try DriveHTTP.url("\(Self.base)/files/\(PercentEncoding.encodeQueryComponent(id))\(path)", parameters + [QueryParameter("supportsAllDrives", "true")])
    }

    private func send(_ method: String, _ url: URL, _ metadata: [String: any Sendable], isIdempotent: Bool) async throws -> File {
        try await http.json(File.self, DriveRequest(method: method, url: url, headers: [HTTPHeader("Content-Type", "application/json; charset=UTF-8")],
                                                    body: try Self.body(metadata), isIdempotent: isIdempotent))
    }

    private static func body(_ metadata: [String: any Sendable]) throws -> Data {
        try JSONSerialization.data(withJSONObject: metadata, options: [.sortedKeys, .withoutEscapingSlashes])
    }

    /// A string literal of the search language.
    static func quoted(_ text: String) -> String {
        "'" + text.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "'", with: "\\'") + "'"
    }

    // MARK: Errors

    private struct ErrorDocument: Decodable {
        struct Body: Decodable {
            struct Item: Decodable { var reason: String? }
            var message: String?
            var errors: [Item]?
        }
        var error: Body
    }

    static func error(_ response: HTTPResponse) -> StorageError {
        let document = try? JSONDecoder().decode(ErrorDocument.self, from: response.body)
        let reason = document?.error.errors?.first?.reason
        var (code, message) = StorageError.statusSummary(response.statusCode)
        if let text = document?.error.message, !text.isEmpty { message = text }
        var status = response.statusCode
        switch (status, reason) {
        case (403, "rateLimitExceeded"), (403, "userRateLimitExceeded"), (429, _):
            // Google reports "too fast" as 403; it is not a matter of permissions.
            status = 429
            code = "SlowDown"
        case (404, _): code = "NoSuchKey"
        case (403, _): code = reason ?? "AccessDenied"
        default: code = reason ?? code
        }
        return StorageError(kind: .service, code: code, message: message, statusCode: status)
    }
}
