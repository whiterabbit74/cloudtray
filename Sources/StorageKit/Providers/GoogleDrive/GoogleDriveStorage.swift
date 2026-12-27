import CryptoKit
import Foundation
import StorageSigning

/// Google Drive as `ObjectStorage`: "My Drive" and every shared drive are buckets, keys are paths.
///
/// Drive identifies items by id and allows several items with one name in a folder. The oldest keeps its plain name; the
/// others are shown, and addressed, as `name ⟨id⟩.ext`. Google documents appear, and download, as Office files.
public actor GoogleDriveStorage: ObjectStorage {
    public nonisolated let capabilities = StorageCapabilities(features: [.drive, .webLinks], maxPartConcurrency: 1)

    public static let signIn = OAuthService(
        authorizationURL: URL(string: "https://accounts.google.com/o/oauth2/v2/auth")!,
        tokenURL: URL(string: "https://oauth2.googleapis.com/token")!,
        scopes: ["https://www.googleapis.com/auth/drive"],
        authorizationParameters: ["access_type": "offline", "prompt": "consent"],
        needsClientSecret: true,
        clientSetupURL: URL(string: "https://console.cloud.google.com/apis/credentials")!,
        clientSetupHint: "Create a project, enable the Google Drive API, then create an OAuth client ID of type “Desktop app”. While the app "
            + "is in testing, add yourself as a test user on the Audience page; the sign-in then expires after 7 days. Publishing the app "
            + "there removes that limit and asks for the addresses of a home page and a privacy policy.")

    static let myDrive = "My Drive"
    static let folderLifetime: TimeInterval = 60

    private struct CachedFolder {
        var id: String
        var date: Date
    }

    /// What is known about an upload session.
    private struct Session {
        var persisted: Int64 = 0
        var file: GoogleDriveAPI.File?
    }

    private struct ExportedDocument {
        var id: String
        var modifiedTime: String?
        var data: Data
    }

    private let api: GoogleDriveAPI
    private let http: DriveHTTP
    private let retryPolicy: RetryPolicy
    /// Root folder id by bucket name.
    private var roots: [String: String] = [:]
    /// Folder ids by bucket and path.
    private var folders: [String: CachedFolder] = [:]
    private var sessions: [String: Session] = [:]
    private var exported: [ExportedDocument] = []
    /// Two parallel uploads into a new folder must not create it twice.
    private let folderCreation = AsyncLimiter(limit: 1)
    private lazy var listing = DriveListing { [weak self] bucket, folder, page, limit in
        try await self?.children(bucket: bucket, folder: folder, page: page, limit: limit)
    }

    public init(client: OAuthClient, tokens: OAuthTokens, transport: any HTTPTransport, retryPolicy: RetryPolicy = .default,
                onNewRefreshToken: @escaping @Sendable (OAuthTokens) -> Void = { _ in }) {
        let source = OAuthTokenSource(endpoint: OAuthTokenEndpoint(service: Self.signIn, client: client, transport: transport), tokens: tokens,
                                      onNewRefreshToken: onNewRefreshToken)
        http = DriveHTTP(transport: transport, tokens: source, scheme: "Bearer", retryPolicy: retryPolicy, readError: GoogleDriveAPI.error)
        api = GoogleDriveAPI(http: http)
        self.retryPolicy = retryPolicy
    }

    // MARK: Drives

    public func listBuckets() async throws -> [BucketInfo] {
        async let root = api.file(id: "root")
        async let shared = api.drives()
        var found = [Self.myDrive: try await root.id]
        var buckets = [BucketInfo(name: Self.myDrive)]
        for drive in try await shared {
            var name = DrivePath.component(drive.name)
            if found[name] != nil { name = "\(name) ⟨\(drive.id)⟩" }
            found[name] = drive.id
            buckets.append(BucketInfo(name: name, creationDate: drive.createdTime.flatMap(StorageDate.parseISO8601)))
        }
        roots = found
        return buckets
    }

    public func usage(of bucket: String) async throws -> StorageUsage? {
        guard bucket == Self.myDrive else { return nil } // shared drives have no space of their own to report
        return try await api.usage()
    }

    public func headBucket(_ bucket: String) async throws { _ = try await root(bucket) }

    private func root(_ bucket: String) async throws -> String {
        if let id = roots[bucket] { return id }
        _ = try await listBuckets()
        guard let id = roots[bucket] else {
            throw StorageError(kind: .service, code: "NoSuchBucket", message: "There is no drive named “\(bucket)”.", statusCode: 404)
        }
        return id
    }

    // MARK: Paths

    private static func cacheKey(_ bucket: String, _ folder: String) -> String { bucket + "\u{0}" + folder }

    /// Forgets the ids of a folder and everything below it.
    private func forget(_ bucket: String, _ folder: String) {
        let prefix = Self.cacheKey(bucket, folder)
        folders = folders.filter { !$0.key.hasPrefix(prefix) }
    }

    /// Id of the folder at `path` (`""` or ending in `/`), or nil.
    private func folderID(_ bucket: String, _ path: String) async throws -> String? {
        if path.isEmpty { return try await root(bucket) }
        let key = Self.cacheKey(bucket, path)
        if let cached = folders[key], -cached.date.timeIntervalSinceNow < Self.folderLifetime { return cached.id }
        let (parentPath, component) = DrivePath.split(path)
        guard let parent = try await folderID(bucket, parentPath), let folder = try await child(of: parent, component, isFolder: true) else { return nil }
        folders[key] = CachedFolder(id: folder.id, date: Date())
        return folder.id
    }

    /// The item shown as `component` in a folder: the oldest one with that name, or the one with the id in the name.
    private func child(of parent: String, _ component: String, isFolder: Bool) async throws -> GoogleDriveAPI.File? {
        guard !component.isEmpty else { return nil }
        if let (plain, id) = DrivePath.disambiguatedID(component) {
            do {
                let file = try await api.file(id: id)
                if file.component == plain, file.isFolder == isFolder, file.trashed != true, file.parents?.contains(parent) == true { return file }
            } catch let error as StorageError where error.isNotFound {}
        }
        var candidates = [component]
        // "Report.docx" may be the Google document "Report".
        if !isFolder, let dot = component.lastIndex(of: "."),
           GoogleDriveAPI.exports.values.contains(where: { $0.fileExtension == component[component.index(after: dot)...] }) {
            candidates.append(String(component[..<dot]))
        }
        var names: [String] = []
        for candidate in candidates {
            for text in [candidate, DrivePath.name(candidate)] {
                // Names are compared byte by byte by the service, and macOS spells accents differently.
                for name in [text, text.precomposedStringWithCanonicalMapping, text.decomposedStringWithCanonicalMapping]
                where !names.contains(where: { $0.utf8.elementsEqual(name.utf8) }) { names.append(name) }
            }
        }
        let query = "\(GoogleDriveAPI.quoted(parent)) in parents and trashed = false and mimeType \(isFolder ? "=" : "!=") "
            + "\(GoogleDriveAPI.quoted(GoogleDriveAPI.folderType)) and (\(names.map { "name = \(GoogleDriveAPI.quoted($0))" }.joined(separator: " or ")))"
        // Same order as listings, so the plain name always means the same item.
        return try await api.files(query: query, orderBy: Self.order, pageSize: 100).files.first { $0.component == component }
    }

    private static let order = "folder,name,createdTime"

    private func find(_ bucket: String, _ key: String) async throws -> GoogleDriveAPI.File? {
        if key.hasSuffix("/") {
            guard let id = try await folderID(bucket, key) else { return nil }
            return try await api.file(id: id)
        }
        let (folder, component) = DrivePath.split(key)
        guard let parent = try await folderID(bucket, folder) else { return nil }
        return try await child(of: parent, component, isFolder: false)
    }

    private func existing(_ bucket: String, _ key: String) async throws -> GoogleDriveAPI.File {
        guard let file = try await find(bucket, key) else {
            throw StorageError(kind: .service, code: "NoSuchKey", message: "“\(key)” does not exist.", statusCode: 404)
        }
        return file
    }

    /// Id of the folder at `path`, creating what is missing.
    private func ensureFolder(_ bucket: String, _ path: String) async throws -> String {
        if let id = try await folderID(bucket, path) { return id }
        return try await folderCreation.withSlot { try await self.createFolder(bucket, path) }
    }

    private func createFolder(_ bucket: String, _ path: String) async throws -> String {
        // It may have been created while waiting for the slot.
        if let id = try await folderID(bucket, path) { return id }
        let (parentPath, component) = DrivePath.split(path)
        guard !component.isEmpty else { throw StorageError.invalidRequest("A folder needs a name.") }
        let parent = try await createFolder(bucket, parentPath)
        let folder = try await api.create(["name": Self.newName(component), "mimeType": GoogleDriveAPI.folderType, "parents": [parent]])
        folders[Self.cacheKey(bucket, path)] = CachedFolder(id: folder.id, date: Date())
        return folder.id
    }

    private static func newName(_ component: String) -> String { DrivePath.name(component).precomposedStringWithCanonicalMapping }

    /// New name of `file` for the component the user chose; the shown extension is not part of a Google document's name.
    private static func newName(_ component: String, for file: GoogleDriveAPI.File) -> String {
        guard let ending = file.export.map({ "." + $0.fileExtension }), component.hasSuffix(ending), component.count > ending.count else { return newName(component) }
        return newName(String(component.dropLast(ending.count)))
    }

    // MARK: Listing

    public func listObjects(_ request: ListObjectsRequest) async throws -> ListPage { try await listing.list(request) }

    private func children(bucket: String, folder: String, page: String?, limit: Int) async throws -> DriveListing.Page? {
        guard let id = try await folderID(bucket, folder) else { return nil }
        let list = try await api.files(query: "\(GoogleDriveAPI.quoted(id)) in parents and trashed = false", orderBy: Self.order, pageSize: limit, page: page)
        let items = list.files.map { file in
            DriveItem(id: file.id, component: file.component, isFolder: file.isFolder, size: file.isNative ? 0 : file.byteCount,
                      modified: file.modified, eTag: file.eTag)
        }
        return (items, list.nextPageToken)
    }

    // MARK: Reading

    private static func metadata(_ file: GoogleDriveAPI.File, key: String, size: Int64, eTag: String?) -> ObjectMetadata {
        ObjectMetadata(key: key, size: size, eTag: eTag, lastModified: file.modified, contentType: file.export?.mimeType ?? file.mimeType)
    }

    public func headObject(bucket: String, key: String, versionID: String?) async throws -> ObjectMetadata {
        let file = try await existing(bucket, key)
        if file.isFolder { return Self.metadata(file, key: key, size: 0, eTag: nil) }
        if file.isNative {
            let data = try await converted(file, key: key)
            return Self.metadata(file, key: key, size: Int64(data.count), eTag: Self.eTag(data))
        }
        return Self.metadata(file, key: key, size: file.byteCount, eTag: file.eTag)
    }

    /// A Google document converted for download. Its size is known only after the conversion, so it is kept for the next requests.
    private func converted(_ file: GoogleDriveAPI.File, key: String) async throws -> Data {
        if let known = exported.first(where: { $0.id == file.id && $0.modifiedTime == file.modifiedTime }) { return known.data }
        guard let export = file.export else {
            throw StorageError.invalidRequest("“\(key)” exists only on Google Drive (a shortcut, form, map…) and cannot be downloaded.")
        }
        let data = try await api.export(id: file.id, mimeType: export.mimeType)
        exported.removeAll { $0.id == file.id }
        exported.append(ExportedDocument(id: file.id, modifiedTime: file.modifiedTime, data: data))
        if exported.count > 4 { exported.removeFirst() }
        return data
    }

    private static func eTag(_ data: Data) -> String {
        "\"" + Insecure.MD5.hash(data: data).map { String(format: "%02x", $0) }.joined() + "\""
    }

    public func getObject(bucket: String, key: String, versionID: String?, range: ByteRange?, maxBytes: Int) async throws -> ObjectData {
        let file = try await existing(bucket, key)
        if file.isFolder { return ObjectData(data: Data(), metadata: Self.metadata(file, key: key, size: 0, eTag: nil), totalSize: 0) }
        if file.isNative {
            let data = try await converted(file, key: key)
            let part = Self.slice(data, range)
            guard part.count <= maxBytes else { throw Self.tooLarge(maxBytes) }
            return ObjectData(data: part, metadata: Self.metadata(file, key: key, size: Int64(part.count), eTag: Self.eTag(data)), totalSize: Int64(data.count))
        }
        let total = file.byteCount
        let last = min(range?.last ?? .max, total - 1)
        guard let clamped = ByteRange(first: range?.first ?? 0, last: last) else {
            return ObjectData(data: Data(), metadata: Self.metadata(file, key: key, size: 0, eTag: file.eTag), totalSize: total)
        }
        guard clamped.length <= Int64(maxBytes) else { throw Self.tooLarge(maxBytes) }
        let response = try await http.send(DriveRequest(url: try api.contentURL(id: file.id), headers: [HTTPHeader("Range", clamped.headerValue)],
                                                        sink: .memory(limit: maxBytes)))
        return ObjectData(data: response.body, metadata: Self.metadata(file, key: key, size: Int64(response.body.count), eTag: file.eTag), totalSize: total)
    }

    private static func slice(_ data: Data, _ range: ByteRange?) -> Data {
        guard let range else { return data }
        let first = Int(min(range.first, Int64(data.count)))
        let end = Int(min(range.last, Int64(data.count) - 1)) + 1
        return end > first ? data.subdata(in: first..<end) : Data()
    }

    private static func tooLarge(_ limit: Int) -> StorageError {
        StorageError(kind: .responseTooLarge, message: "The file is larger than \(limit) bytes.")
    }

    public func downloadObject(bucket: String, key: String, versionID: String?, range: ByteRange?, ifMatch: String?, descriptor: Int32,
                               fileOffset: Int64, progress: TransferProgressHandler?) async throws -> ObjectMetadata {
        let file = try await existing(bucket, key)
        if file.isFolder { return Self.metadata(file, key: key, size: 0, eTag: nil) }
        if file.isNative {
            let data = try await converted(file, key: key)
            let eTag = Self.eTag(data)
            guard ifMatch == nil || ifMatch == eTag else { throw Self.changed(key) }
            let part = Self.slice(data, range)
            if let error = TaskRouter.write(part, to: descriptor, at: fileOffset) { throw error }
            progress?(Int64(part.count))
            return Self.metadata(file, key: key, size: Int64(part.count), eTag: eTag)
        }
        guard ifMatch == nil || ifMatch == file.eTag else { throw Self.changed(key) }
        let expected = range?.length ?? file.byteCount
        guard expected > 0, file.byteCount > 0 else { return Self.metadata(file, key: key, size: 0, eTag: file.eTag) }
        let response = try await http.send(DriveRequest(
            url: try api.contentURL(id: file.id), headers: range.map { [HTTPHeader("Range", $0.headerValue)] } ?? [],
            sink: .file(descriptor: descriptor, offset: fileOffset, maxBytes: expected, acceptedStatuses: range == nil ? [200] : [206]), progress: progress))
        // A whole file instead of the range would have been captured, not written.
        guard response.bytesWritten == expected else {
            progress?(-response.bytesWritten)
            throw StorageError.invalidResponse("The download of “\(key)” was incomplete.")
        }
        // The content request cannot be tied to a version: make sure that what arrived is still the version asked for.
        if let ifMatch, try await api.file(id: file.id).eTag != ifMatch { throw Self.changed(key) }
        return Self.metadata(file, key: key, size: expected, eTag: file.eTag)
    }

    private static func changed(_ key: String) -> StorageError {
        StorageError(kind: .service, code: "PreconditionFailed", message: "“\(key)” changed on the server.", statusCode: 412)
    }

    // MARK: Writing

    public func putObject(bucket: String, key: String, body: Data, options: ObjectWriteOptions, progress: TransferProgressHandler?) async throws -> PutResult {
        if key.hasSuffix("/") {
            _ = try await ensureFolder(bucket, key)
            return PutResult()
        }
        if body.isEmpty {
            let (file, metadata) = try await uploadTarget(bucket, key, options)
            let result = if let file { try await api.empty(id: file.id) } else { try await api.create(metadata) }
            return PutResult(eTag: result.eTag)
        }
        let session = try await startUpload(bucket, key, options, size: Int64(body.count))
        guard let file = try await send(body, at: 0, total: Int64(body.count), session: session, progress: progress) else {
            throw StorageError.invalidResponse("The upload of “\(key)” was incomplete.")
        }
        return PutResult(eTag: file.eTag)
    }

    /// The file whose content is replaced (nil: a new one) and the metadata to send with the upload.
    private func uploadTarget(_ bucket: String, _ key: String, _ options: ObjectWriteOptions) async throws -> (GoogleDriveAPI.File?, [String: any Sendable]) {
        let (folder, component) = DrivePath.split(key)
        guard !component.isEmpty else { throw StorageError.invalidRequest("A file needs a name.") }
        let parent = try await ensureFolder(bucket, folder)
        if let file = try await child(of: parent, component, isFolder: false) {
            guard !file.isNative else {
                throw StorageError.invalidRequest("“\(component)” is a Google document; uploading over it would destroy it. Rename the file and upload again.")
            }
            return (file, [:])
        }
        var metadata: [String: any Sendable] = ["name": Self.newName(component), "parents": [parent]]
        if let type = options.contentType { metadata["mimeType"] = type }
        return (nil, metadata)
    }

    private func startUpload(_ bucket: String, _ key: String, _ options: ObjectWriteOptions, size: Int64) async throws -> URL {
        let (file, metadata) = try await uploadTarget(bucket, key, options)
        return try await api.startUpload(id: file?.id, metadata, contentType: options.contentType, size: size)
    }

    private enum SessionStatus {
        case complete(GoogleDriveAPI.File)
        case persisted(Int64)
    }

    private static func status(_ response: HTTPResponse) throws -> SessionStatus {
        if response.isSuccess { return .complete(try DriveHTTP.decode(GoogleDriveAPI.File.self, response.body)) }
        // `Range: bytes=0-1048575`; none when nothing has arrived.
        guard let range = response.header("range") else { return .persisted(0) }
        guard let last = range.split(separator: "-").last.flatMap({ Int64($0) }) else { throw StorageError.invalidResponse("The upload session answered with an unknown range.") }
        return .persisted(last + 1)
    }

    private func sessionRequest(_ session: URL, contentRange: String, body: Data, progress: TransferProgressHandler? = nil) async throws -> SessionStatus {
        do {
            return try Self.status(try await http.send(DriveRequest(method: "PUT", url: session, headers: [HTTPHeader("Content-Range", contentRange)], body: body,
                                                                    isIdempotent: false, progress: progress, accepted: [308])))
        } catch let error as StorageError where error.statusCode == 404 || error.statusCode == 410 {
            throw StorageError(kind: .service, code: "NoSuchUpload", message: "The upload session has expired.", statusCode: 404)
        }
    }

    /// Sends bytes `offset..<offset+data.count` of a session; returns the file once all `total` bytes have arrived.
    /// After an interruption the session is asked how much it has, and only the rest is sent.
    private func send(_ data: Data, at offset: Int64, startingAt known: Int64 = 0, total: Int64, session: URL,
                      progress: TransferProgressHandler?) async throws -> GoogleDriveAPI.File? {
        let end = offset + Int64(data.count)
        var position = max(offset, min(known, end))
        if position > offset { progress?(position - offset) }
        var failures = 0
        while position < end {
            var result: SessionStatus
            do {
                let body = data.subdata(in: Int(position - offset)..<data.count)
                result = try await sessionRequest(session, contentRange: "bytes \(position)-\(end - 1)/\(total)", body: body, progress: progress)
                if case .persisted = result { progress?(position - end) }
            } catch let error as StorageError where error.isRetryable {
                failures += 1
                guard retryPolicy.shouldRetry(error, attemptsMade: failures) else { throw error }
                try await pause(failures)
                result = try await sessionStatus(session, total: total)
                // The answer was lost, not the bytes: they were counted out when the request failed.
                if case .complete = result { progress?(end - position) }
            }
            switch result {
            case let .complete(file):
                return file
            case let .persisted(count):
                guard count >= position, count <= end else { throw StorageError.invalidResponse("The upload session lost data. Start the upload again.") }
                if count == position {
                    failures += 1
                    guard failures < retryPolicy.maxAttempts else { throw StorageError.invalidResponse("The service does not accept more data. Try again later.") }
                    try await pause(failures)
                }
                progress?(count - position)
                position = count
            }
        }
        return nil
    }

    private func pause(_ failures: Int) async throws {
        do {
            try await retryPolicy.sleep(retryPolicy.delay(forAttempt: failures - 1))
        } catch {
            throw StorageError.cancelled
        }
    }

    private func sessionStatus(_ session: URL, total: Int64) async throws -> SessionStatus {
        var failures = 0
        while true {
            do {
                return try await sessionRequest(session, contentRange: "bytes */\(total)", body: Data())
            } catch let error as StorageError where error.isRetryable {
                failures += 1
                guard retryPolicy.shouldRetry(error, attemptsMade: failures) else { throw error }
                try await pause(failures)
            }
        }
    }

    // MARK: Uploads in parts

    /// `<size>:<part size>:<session address>`: everything needed to continue after a restart.
    private static func parse(_ uploadID: String) throws -> (layout: UploadLayout, session: URL) {
        let parts = uploadID.split(separator: ":", maxSplits: 2)
        guard parts.count == 3, let total = Int64(parts[0]), let partSize = Int64(parts[1]), total > 0, partSize > 0 else {
            throw StorageError(kind: .service, code: "NoSuchUpload", message: "The upload session is not valid.", statusCode: 404)
        }
        return (UploadLayout(totalSize: total, partSize: partSize), try GoogleDriveAPI.sessionURL(String(parts[2])))
    }

    public func createMultipartUpload(bucket: String, key: String, options: ObjectWriteOptions, layout: UploadLayout?) async throws -> String {
        guard let layout else { throw StorageError.notSupported }
        let session = try await startUpload(bucket, key, options, size: layout.totalSize)
        let uploadID = "\(layout.totalSize):\(layout.partSize):\(session.absoluteString)"
        sessions[uploadID] = Session()
        return uploadID
    }

    public func uploadPart(bucket: String, key: String, uploadID: String, partNumber: Int, body: Data,
                           progress: TransferProgressHandler?) async throws -> UploadedPart {
        let (layout, session) = try Self.parse(uploadID)
        let offset = Int64(partNumber - 1) * layout.partSize
        let known = sessions[uploadID] ?? Session()
        if known.file == nil {
            let file = try await send(body, at: offset, startingAt: known.persisted, total: layout.totalSize, session: session, progress: progress)
            sessions[uploadID] = Session(persisted: offset + Int64(body.count), file: file)
        } else {
            progress?(Int64(body.count))
        }
        return UploadedPart(partNumber: partNumber, eTag: "", size: Int64(body.count))
    }

    public func listParts(bucket: String, key: String, uploadID: String) async throws -> [UploadedPart] {
        let (layout, session) = try Self.parse(uploadID)
        var persisted = layout.totalSize
        switch try await sessionStatus(session, total: layout.totalSize) {
        case let .complete(file): sessions[uploadID] = Session(persisted: persisted, file: file)
        case let .persisted(count):
            persisted = count
            sessions[uploadID] = Session(persisted: count)
        }
        var parts: [UploadedPart] = []
        var offset: Int64 = 0
        while offset < persisted {
            let size = min(layout.partSize, layout.totalSize - offset)
            guard offset + size <= persisted else { break }
            parts.append(UploadedPart(partNumber: parts.count + 1, eTag: "", size: size))
            offset += size
        }
        return parts
    }

    public func completeMultipartUpload(bucket: String, key: String, uploadID: String, parts: [UploadedPart]) async throws -> PutResult {
        let (layout, session) = try Self.parse(uploadID)
        var file = sessions[uploadID]?.file
        if file == nil, case let .complete(finished) = try await sessionStatus(session, total: layout.totalSize) { file = finished }
        guard let file else { throw StorageError.invalidResponse("The upload of “\(key)” was incomplete.") }
        sessions[uploadID] = nil
        return PutResult(eTag: file.eTag)
    }

    public func abortMultipartUpload(bucket: String, key: String, uploadID: String) async throws {
        let (_, session) = try Self.parse(uploadID)
        sessions[uploadID] = nil
        // 499 is how Google confirms a cancelled session; an expired one is gone already.
        _ = try await http.send(DriveRequest(method: "DELETE", url: session, accepted: [404, 410, 499]))
    }

    // MARK: Moving, copying, deleting

    /// The destination's folder id and component, and the item of that name that is there already.
    private func destination(_ request: CopyObjectRequest, source: GoogleDriveAPI.File) async throws
        -> (parent: String, component: String, other: GoogleDriveAPI.File?) {
        let (folder, component) = DrivePath.split(request.destinationKey)
        guard !component.isEmpty else { throw StorageError.invalidRequest("The destination needs a name.") }
        let parent = try await ensureFolder(request.destinationBucket, folder)
        let other = try await child(of: parent, component, isFolder: source.isFolder)
        return (parent, component, other?.id == source.id ? nil : other)
    }

    public func moveObject(_ request: CopyObjectRequest) async throws {
        let source = try await existing(request.sourceBucket, request.sourceKey)
        if source.isFolder, request.sourceBucket == request.destinationBucket, request.destinationKey != request.sourceKey,
           request.destinationKey.hasPrefix(request.sourceKey) {
            throw StorageError.invalidRequest("A folder cannot be moved into itself.")
        }
        let (parent, component, other) = try await destination(request, source: source)
        guard other == nil else {
            throw StorageError(kind: .service, code: "AlreadyExists", message: "“\(component)” already exists in the destination folder.", statusCode: 409)
        }
        let isSameFolder = source.parents?.contains(parent) == true
        try await api.update(id: source.id, ["name": Self.newName(component, for: source)], addParent: isSameFolder ? nil : parent,
                             removeParents: isSameFolder ? [] : source.parents ?? [])
        if source.isFolder {
            forget(request.sourceBucket, request.sourceKey)
            forget(request.destinationBucket, request.destinationKey)
        }
    }

    public func copyObject(_ request: CopyObjectRequest) async throws -> PutResult {
        if request.sourceKey.hasSuffix("/") {
            _ = try await ensureFolder(request.destinationBucket, request.destinationKey)
            return PutResult()
        }
        let source = try await existing(request.sourceBucket, request.sourceKey)
        let (parent, component, replaced) = try await destination(request, source: source)
        let copy = try await api.copy(id: source.id, ["name": Self.newName(component, for: source), "parents": [parent]])
        // Names are not unique on Drive, so the old file goes only once the new one is there.
        if let replaced { try await api.update(id: replaced.id, ["trashed": true]) }
        return PutResult(eTag: copy.eTag)
    }

    /// Moves the item to Drive's trash; a folder goes with everything in it.
    public func deleteObject(bucket: String, key: String, versionID: String?) async throws {
        guard !DrivePath.split(key).component.isEmpty else { throw StorageError.invalidRequest("A drive cannot be deleted.") }
        guard let file = try await find(bucket, key) else { return }
        do {
            try await api.update(id: file.id, ["trashed": true])
        } catch let error as StorageError where error.isNotFound {}
        if file.isFolder { forget(bucket, key) }
    }

    public func deleteObjects(bucket: String, objects: [ObjectReference]) async throws -> DeleteResult {
        try await deleteIndividually(bucket: bucket, objects: objects)
    }

    public func webURL(bucket: String, key: String) async throws -> URL {
        let file = key.isEmpty ? try await api.file(id: root(bucket)) : try await existing(bucket, key)
        guard let link = file.webViewLink.flatMap(URL.init(string:)) else { throw StorageError.notSupported }
        return link
    }
}
