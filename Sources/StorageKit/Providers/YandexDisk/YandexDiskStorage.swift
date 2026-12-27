import Foundation
import StorageSigning

/// Yandex.Disk as `ObjectStorage`: one bucket, keys are paths below the disk's root.
public actor YandexDiskStorage: ObjectStorage {
    public nonisolated let capabilities = StorageCapabilities(features: [.drive, .webLinks, .wholeFileUploads])

    public static let signIn = OAuthService(
        authorizationURL: URL(string: "https://oauth.yandex.com/authorize")!,
        tokenURL: URL(string: "https://oauth.yandex.com/token")!,
        // Without a scope the sign-in asks for everything the client was registered with.
        scopes: [],
        redirectPort: 52847,
        clientSetupURL: URL(string: "https://oauth.yandex.com/client/new")!,
        clientSetupHint: "Create an application for web services, paste the redirect URI above, and allow the Yandex.Disk REST API to read and write "
            + "the whole disk. Then copy its client ID here.")

    static let disk = "Disk"
    private static let api = "https://cloud-api.yandex.net/v1/disk"
    private static let itemFields = ["name", "path", "type", "size", "md5", "mime_type", "modified"]

    private struct Resource: Decodable, Sendable {
        struct Children: Decodable, Sendable {
            var items: [Resource]
            var total: Int?
        }
        var name: String?
        var type: String?
        var size: Int64?
        var md5: String?
        var mime_type: String?
        var modified: String?
        var _embedded: Children?

        var isFolder: Bool { type == "dir" }
        var eTag: String? { md5.map { "\"\($0)\"" } }
        var modifiedDate: Date? { modified.flatMap(StorageDate.parseISO8601) }
    }

    private struct Link: Decodable, Sendable { var href: String }
    private struct Operation: Decodable, Sendable { var status: String }

    private let http: DriveHTTP
    private let retryPolicy: RetryPolicy
    private lazy var listing = DriveListing { [weak self] bucket, folder, page, limit in
        try await self?.children(bucket: bucket, folder: folder, page: page, limit: limit)
    }

    public init(client: OAuthClient, tokens: OAuthTokens, transport: any HTTPTransport, retryPolicy: RetryPolicy = .default,
                onNewRefreshToken: @escaping @Sendable (OAuthTokens) -> Void = { _ in }) {
        let source = OAuthTokenSource(endpoint: OAuthTokenEndpoint(service: Self.signIn, client: client, transport: transport), tokens: tokens,
                                      onNewRefreshToken: onNewRefreshToken)
        http = DriveHTTP(transport: transport, tokens: source, scheme: "OAuth", retryPolicy: retryPolicy, readError: Self.error)
        self.retryPolicy = retryPolicy
    }

    // MARK: Requests

    private static func path(_ key: String) -> String { "disk:/" + (key.hasSuffix("/") ? String(key.dropLast()) : key) }

    private static func request(_ method: String, _ path: String, _ query: [QueryParameter], isIdempotent: Bool = true) throws -> DriveRequest {
        DriveRequest(method: method, url: try DriveHTTP.url(api + path, query), isIdempotent: isIdempotent)
    }

    private struct ErrorDocument: Decodable {
        var error: String?
        var message: String?
        var description: String?
    }

    static func error(_ response: HTTPResponse) -> StorageError {
        let document = try? JSONDecoder().decode(ErrorDocument.self, from: response.body)
        var (code, message) = StorageError.statusSummary(response.statusCode)
        if response.statusCode == 507 { message = "There is not enough space on the disk." }
        if let text = document?.description ?? document?.message, !text.isEmpty { message = text }
        switch response.statusCode {
        case 404: code = "NoSuchKey"
        case 429: code = "SlowDown"
        default: code = document?.error ?? code
        }
        return StorageError(kind: .service, code: code, message: message, statusCode: response.statusCode)
    }

    /// The item at `key`, or nil. A key ending in `/` finds only folders and any other key only files.
    private func find(_ key: String) async throws -> Resource? {
        guard let resource = try await anything(at: key), resource.isFolder == (key.hasSuffix("/") || key.isEmpty) else { return nil }
        return resource
    }

    private func anything(at key: String) async throws -> Resource? {
        do {
            return try await http.json(Resource.self, Self.request("GET", "/resources", [
                QueryParameter("path", Self.path(key)), QueryParameter("limit", "1"), QueryParameter("fields", Self.itemFields.joined(separator: ","))]))
        } catch let error as StorageError where error.statusCode == 404 {
            return nil
        }
    }

    private func existing(_ key: String) async throws -> Resource {
        guard let resource = try await find(key) else {
            throw StorageError(kind: .service, code: "NoSuchKey", message: "“\(key)” does not exist.", statusCode: 404)
        }
        return resource
    }

    /// Large folders are moved, copied and deleted in the background: waits until that is done.
    private func finish(_ response: HTTPResponse) async throws {
        guard response.statusCode == 202 else { return }
        // The token goes to this address, so it must be the API's own.
        guard let url = URL(string: try DriveHTTP.decode(Link.self, response.body).href), url.scheme == "https", url.host == "cloud-api.yandex.net" else {
            throw StorageError.invalidResponse("The service did not say how to follow the operation.")
        }
        var delay = 0.3
        while true {
            switch try await http.json(Operation.self, DriveRequest(url: url)).status {
            case "success": return
            case "failed": throw StorageError(kind: .service, code: "OperationFailed", message: "The service could not finish the operation.")
            default: try await pause(delay)
            }
            delay = min(delay * 1.5, 5)
        }
    }

    private func pause(_ seconds: TimeInterval) async throws {
        do {
            try await retryPolicy.sleep(seconds)
        } catch {
            throw StorageError.cancelled
        }
    }

    // MARK: Listing

    public func listBuckets() async throws -> [BucketInfo] {
        _ = try await existing("")
        return [BucketInfo(name: Self.disk)]
    }

    public func usage(of bucket: String) async throws -> StorageUsage? {
        struct Disk: Decodable, Sendable {
            var total_space: Int64
            var used_space: Int64
        }
        let disk = try await http.json(Disk.self, Self.request("GET", "", [QueryParameter("fields", "total_space,used_space")]))
        return StorageUsage(used: disk.used_space, total: disk.total_space)
    }

    public func headBucket(_ bucket: String) async throws {
        guard bucket == Self.disk else {
            throw StorageError(kind: .service, code: "NoSuchBucket", message: "There is no disk named “\(bucket)”.", statusCode: 404)
        }
        _ = try await existing("")
    }

    public func listObjects(_ request: ListObjectsRequest) async throws -> ListPage { try await listing.list(request) }

    private func children(bucket: String, folder: String, page: String?, limit: Int) async throws -> DriveListing.Page? {
        let offset = page.flatMap(Int.init) ?? 0
        let fields = ["type", "_embedded.total"] + Self.itemFields.map { "_embedded.items." + $0 }
        let resource: Resource
        do {
            resource = try await http.json(Resource.self, Self.request("GET", "/resources", [
                QueryParameter("path", Self.path(folder)), QueryParameter("limit", String(limit)), QueryParameter("offset", String(offset)),
                QueryParameter("sort", "name"), QueryParameter("fields", fields.joined(separator: ","))]))
        } catch let error as StorageError where error.statusCode == 404 {
            return nil
        }
        guard resource.isFolder, let children = resource._embedded else { return nil }
        let items = children.items.map { item in
            DriveItem(id: item.name ?? "", component: DrivePath.component(item.name ?? ""), isFolder: item.isFolder, size: item.size ?? 0,
                      modified: item.modifiedDate, eTag: item.eTag)
        }
        let end = offset + items.count
        // The service may send fewer items than asked for; only the total says whether there are more.
        return (items, !items.isEmpty && end < children.total ?? 0 ? String(end) : nil)
    }

    // MARK: Reading

    private static func metadata(_ resource: Resource, key: String, size: Int64? = nil) -> ObjectMetadata {
        ObjectMetadata(key: key, size: size ?? resource.size ?? 0, eTag: resource.eTag, lastModified: resource.modifiedDate, contentType: resource.mime_type)
    }

    public func headObject(bucket: String, key: String, versionID: String?) async throws -> ObjectMetadata {
        Self.metadata(try await existing(key), key: key)
    }

    /// Fetches the content of a file through a temporary link.
    private func content(_ key: String, range: ByteRange?, sink: ResponseSink, progress: TransferProgressHandler?) async throws -> HTTPResponse {
        let link = try await http.json(Link.self, Self.request("GET", "/resources/download", [QueryParameter("path", Self.path(key))]))
        var url = try Self.contentURL(link.href)
        // The first address belongs to the service and wants the token; storage servers it redirects to must not see it.
        var isAuthorized = url.host.map { $0.hasSuffix(".yandex.ru") || $0.hasSuffix(".yandex.net") || $0.hasSuffix(".yandex.com") } ?? false
        for _ in 0..<5 {
            let response = try await http.send(DriveRequest(url: url, headers: range.map { [HTTPHeader("Range", $0.headerValue)] } ?? [], sink: sink,
                                                            progress: progress, accepted: [301, 302, 303, 307, 308], isAuthorized: isAuthorized))
            guard !response.isSuccess else { return response }
            url = try Self.contentURL(response.header("location").flatMap { URL(string: $0, relativeTo: url)?.absoluteString } ?? "")
            isAuthorized = false
        }
        throw StorageError.invalidResponse("The download of “\(key)” was redirected too often.")
    }

    private static func contentURL(_ text: String) throws -> URL {
        guard let url = URL(string: text), url.scheme == "https", url.host != nil else {
            throw StorageError.invalidResponse("The service did not send a usable link.")
        }
        return url
    }

    public func getObject(bucket: String, key: String, versionID: String?, range: ByteRange?, maxBytes: Int) async throws -> ObjectData {
        let resource = try await existing(key)
        let total = resource.size ?? 0
        guard !resource.isFolder, let clamped = ByteRange(first: range?.first ?? 0, last: min(range?.last ?? .max, total - 1)) else {
            return ObjectData(data: Data(), metadata: Self.metadata(resource, key: key, size: 0), totalSize: total)
        }
        let tooLarge = StorageError(kind: .responseTooLarge, message: "The file is larger than \(maxBytes) bytes.")
        guard clamped.length <= Int64(maxBytes) else { throw tooLarge }
        let isWhole = clamped.length == total
        let response = try await content(key, range: isWhole ? nil : clamped, sink: .memory(limit: maxBytes), progress: nil)
        guard Int64(response.body.count) == clamped.length else { throw StorageError.invalidResponse("The download of “\(key)” was incomplete.") }
        return ObjectData(data: response.body, metadata: Self.metadata(resource, key: key, size: clamped.length), totalSize: total)
    }

    public func downloadObject(bucket: String, key: String, versionID: String?, range: ByteRange?, ifMatch: String?, descriptor: Int32,
                               fileOffset: Int64, progress: TransferProgressHandler?) async throws -> ObjectMetadata {
        let resource = try await existing(key)
        let changed = StorageError(kind: .service, code: "PreconditionFailed", message: "“\(key)” changed on the server.", statusCode: 412)
        guard ifMatch == nil || ifMatch == resource.eTag else { throw changed }
        let total = resource.size ?? 0
        let expected = range?.length ?? total
        guard expected > 0, total > 0 else { return Self.metadata(resource, key: key, size: 0) }
        let isWhole = expected == total
        let response = try await content(key, range: isWhole ? nil : range, sink: .file(descriptor: descriptor, offset: fileOffset, maxBytes: expected,
                                                                                        acceptedStatuses: isWhole ? [200] : [206]), progress: progress)
        guard response.bytesWritten == expected else {
            progress?(-response.bytesWritten)
            throw StorageError.invalidResponse("The download of “\(key)” was incomplete.")
        }
        // The link cannot be tied to a version: make sure that what arrived is still the version asked for.
        if let ifMatch, try await existing(key).eTag != ifMatch { throw changed }
        return Self.metadata(resource, key: key, size: expected)
    }

    // MARK: Writing

    /// Creates the folder `path` (ending in `/`) and its missing parents.
    private func ensureFolder(_ path: String) async throws {
        guard !DrivePath.split(path).component.isEmpty else { return }
        func create() async throws -> StorageError? {
            do {
                _ = try await http.send(try Self.request("PUT", "/resources", [QueryParameter("path", Self.path(path))]))
                return nil
            } catch let error as StorageError where error.statusCode == 409 {
                return error
            }
        }
        guard try await create() != nil else { return }
        // Conflict: it is there already, or its parent is missing.
        if let existing = try await anything(at: path) {
            guard existing.isFolder else { throw Self.alreadyExists(path) }
            return
        }
        try await ensureFolder(DrivePath.split(path).folder)
        if let error = try await create(), try await find(path) == nil { throw error }
    }

    private static func alreadyExists(_ key: String) -> StorageError {
        StorageError(kind: .service, code: "AlreadyExists", message: "“\(DrivePath.split(key).component)” already exists in this folder.", statusCode: 409)
    }

    public func putObject(bucket: String, key: String, body: Data, options: ObjectWriteOptions, progress: TransferProgressHandler?) async throws -> PutResult {
        if key.hasSuffix("/") {
            try await ensureFolder(key)
            return PutResult()
        }
        return try await upload(key, size: Int64(body.count), progress: progress) { $0.body = body }
    }

    public func putFile(bucket: String, key: String, file: URL, options: ObjectWriteOptions, progress: TransferProgressHandler?) async throws -> PutResult {
        let size = try LocalFileReader(url: file).size
        return try await upload(key, size: size, progress: progress) { $0.bodyFile = file }
    }

    private func upload(_ key: String, size: Int64, progress: TransferProgressHandler?, setBody: (inout DriveRequest) -> Void) async throws -> PutResult {
        guard !DrivePath.split(key).component.isEmpty else { throw StorageError.invalidRequest("A file needs a name.") }
        // Replacing is allowed for files only: a folder in the way would be lost with everything in it.
        if let existing = try await anything(at: key), existing.isFolder { throw Self.alreadyExists(key) }
        var attempts = 0
        while true {
            attempts += 1
            do {
                let link = try await uploadLink(key)
                // A link is good for one upload and carries its own permission.
                var request = DriveRequest(method: "PUT", url: link, isIdempotent: false, progress: progress, isAuthorized: false)
                setBody(&request)
                _ = try await http.send(request)
                break
            } catch let error as StorageError where retryPolicy.shouldRetry(error, attemptsMade: attempts) {
                try await pause(retryPolicy.delay(forAttempt: attempts - 1))
            }
        }
        // The file may take a moment to appear after its bytes have arrived.
        for attempt in 0..<20 {
            if let stored = try await find(key), stored.size == size { return PutResult(eTag: stored.eTag) }
            try await pause(min(0.2 * Double(attempt + 1), 2))
        }
        progress?(-size)
        throw StorageError.invalidResponse("The upload of “\(key)” was incomplete.")
    }

    private func uploadLink(_ key: String) async throws -> URL {
        let request = try Self.request("GET", "/resources/upload", [QueryParameter("path", Self.path(key)), QueryParameter("overwrite", "true")])
        do {
            return try Self.contentURL(try await http.json(Link.self, request).href)
        } catch let error as StorageError where error.statusCode == 409 {
            try await ensureFolder(DrivePath.split(key).folder)
            return try Self.contentURL(try await http.json(Link.self, request).href)
        }
    }

    // Uploads are never split (`.wholeFileUploads`).
    public func createMultipartUpload(bucket: String, key: String, options: ObjectWriteOptions, layout: UploadLayout?) async throws -> String {
        throw StorageError.notSupported
    }
    public func uploadPart(bucket: String, key: String, uploadID: String, partNumber: Int, body: Data,
                           progress: TransferProgressHandler?) async throws -> UploadedPart { throw StorageError.notSupported }
    public func completeMultipartUpload(bucket: String, key: String, uploadID: String, parts: [UploadedPart]) async throws -> PutResult {
        throw StorageError.notSupported
    }
    public func abortMultipartUpload(bucket: String, key: String, uploadID: String) async throws {}
    public func listParts(bucket: String, key: String, uploadID: String) async throws -> [UploadedPart] { throw StorageError.notSupported }

    // MARK: Moving, copying, deleting

    public func moveObject(_ request: CopyObjectRequest) async throws { try await transfer("/resources/move", request) }

    public func copyObject(_ request: CopyObjectRequest) async throws -> PutResult {
        if request.sourceKey.hasSuffix("/") {
            try await ensureFolder(request.destinationKey)
            return PutResult()
        }
        // Replacing is allowed for files only: a folder in the way would be lost with everything in it.
        let replaced = try await anything(at: request.destinationKey)
        guard replaced?.isFolder != true else { throw Self.alreadyExists(request.destinationKey) }
        try await transfer("/resources/copy", request, overwrites: replaced != nil)
        return PutResult(eTag: try await find(request.destinationKey)?.eTag)
    }

    private func transfer(_ path: String, _ request: CopyObjectRequest, overwrites: Bool = false) async throws {
        guard !DrivePath.split(request.sourceKey).component.isEmpty, !DrivePath.split(request.destinationKey).component.isEmpty else {
            throw StorageError.invalidRequest("The disk itself cannot be moved.")
        }
        if request.sourceKey == request.destinationKey { return }
        if request.sourceKey.hasSuffix("/"), request.destinationKey.hasPrefix(request.sourceKey) {
            throw StorageError.invalidRequest("A folder cannot be moved into itself.")
        }
        _ = try await existing(request.sourceKey)
        let send = try Self.request("POST", path, [QueryParameter("from", Self.path(request.sourceKey)), QueryParameter("path", Self.path(request.destinationKey)),
                                                   QueryParameter("overwrite", String(overwrites))], isIdempotent: false)
        do {
            try await finish(try await http.send(send))
        } catch let error as StorageError where error.statusCode == 409 {
            guard try await anything(at: request.destinationKey) == nil else { throw Self.alreadyExists(request.destinationKey) }
            try await ensureFolder(DrivePath.split(request.destinationKey).folder)
            try await finish(try await http.send(send))
        }
    }

    /// Moves the item to the disk's trash; a folder goes with everything in it.
    public func deleteObject(bucket: String, key: String, versionID: String?) async throws {
        guard !DrivePath.split(key).component.isEmpty else { throw StorageError.invalidRequest("The disk itself cannot be deleted.") }
        // The service does not tell files from folders here: `a` must never delete the folder `a/`.
        guard try await find(key) != nil else { return }
        do {
            try await finish(try await http.send(try Self.request("DELETE", "/resources", [QueryParameter("path", Self.path(key)),
                                                                                          QueryParameter("permanently", "false")])))
        } catch let error as StorageError where error.isNotFound {}
    }

    public func deleteObjects(bucket: String, objects: [ObjectReference]) async throws -> DeleteResult {
        try await deleteIndividually(bucket: bucket, objects: objects)
    }

    /// The folder's page (for a file, that of the folder it is in).
    public func webURL(bucket: String, key: String) async throws -> URL {
        let folder = key.hasSuffix("/") ? key : DrivePath.split(key).folder
        return try DriveHTTP.url("https://disk.yandex.ru/client/disk" + PercentEncoding.encodePath("/" + folder.dropLast()))
    }
}
