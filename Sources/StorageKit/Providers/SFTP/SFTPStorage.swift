import Foundation
import os

/// A server's file system as `ObjectStorage`. Its buckets are places on the server: the user's home folder and the root of
/// the file system, or the one folder the account was limited to. Keys are paths below them.
public actor SFTPStorage: ObjectStorage {
    public nonisolated let capabilities = StorageCapabilities(features: [.nativeFolders, .wholeFileUploads])

    static let home = "Home"
    static let root = "Root"

    private struct Session: Sendable {
        let connection: SFTPConnection
        /// Bucket names and the absolute paths they stand for.
        let places: [(name: String, path: String)]
    }

    private let folder: String
    private let launch: @Sendable (PrivateFolder) throws -> Process
    private var opening: Task<Session, any Error>?
    private var generation = 0
    private lazy var listing = DriveListing { [weak self] bucket, folder, page, limit in
        try await self?.children(bucket: bucket, folder: folder, page: page, limit: limit)
    }
    /// The rest of folders that are listed page by page.
    private var pages: [String: ArraySlice<DriveItem>] = [:]
    private var pageOrder: [String] = []

    /// - Parameter folder: the only folder to offer, absolute or relative to the home folder; empty for the whole server.
    public init(server: SSHServer, folder: String = "") {
        self.init(folder: folder) { try server.launch($0) }
    }

    init(folder: String, launch: @escaping @Sendable (PrivateFolder) throws -> Process) {
        self.folder = folder
        self.launch = launch
    }

    deinit {
        guard let opening else { return }
        Task { try? await opening.value.connection.close() }
    }

    // MARK: Session

    /// The connection, made on first use and again after it was lost.
    private func session() async throws -> Session {
        while true {
            if let opening {
                let current = generation
                do {
                    let session = try await opening.value
                    if !session.connection.isClosed { return session }
                } catch {
                    if generation == current { self.opening = nil }
                    throw error
                }
                if generation == current { self.opening = nil }
            } else {
                generation += 1
                let folder = folder, launch = launch
                opening = Task { try await Self.start(folder: folder, launch) }
            }
        }
    }

    private static func start(folder: String, _ launch: @Sendable (PrivateFolder) throws -> Process) async throws -> Session {
        let connection = try await SFTPConnection.open(launch)
        do {
            let home = try await connection.realPath(".")
            guard !folder.isEmpty else {
                return Session(connection: connection, places: home == "/" ? [(Self.root, "/")] : [(Self.home, home), (Self.root, "/")])
            }
            let relative = folder == "~" ? "" : folder.hasPrefix("~/") ? String(folder.dropFirst(2)) : folder
            let path = try await connection.realPath(relative.hasPrefix("/") ? relative : home + "/" + relative)
            guard try await connection.attributes(path)?.kind == .folder else {
                throw StorageError(kind: .service, code: "NoSuchBucket", message: "There is no folder “\(folder)” on the server.", statusCode: 404)
            }
            return Session(connection: connection, places: [(path == "/" ? Self.root : DrivePath.split(path).component, path)])
        } catch {
            connection.close()
            throw error
        }
    }

    /// Runs work that may be repeated, once more when the connection turns out to be lost (after sleep, for example).
    private func repeatable<Value: Sendable>(_ work: @Sendable (Session) async throws -> Value) async throws -> Value {
        let session = try await session()
        do {
            return try await work(session)
        } catch let error as StorageError where error.kind == .transport && session.connection.isClosed {
            return try await work(try await self.session())
        }
    }

    private static func place(_ bucket: String, in session: Session) throws -> String {
        guard let place = session.places.first(where: { $0.name == bucket }) else {
            throw StorageError(kind: .service, code: "NoSuchBucket", message: "There is no place named “\(bucket)” on the server.", statusCode: 404)
        }
        return place.path
    }

    /// The absolute path of a key. Keys never lead out of their bucket.
    private static func path(_ key: String, in bucket: String, of session: Session) throws -> String {
        let place = try place(bucket, in: session)
        guard !key.isEmpty else { return place }
        let components = (key.hasSuffix("/") ? key.dropLast() : Substring(key)).split(separator: "/", omittingEmptySubsequences: false)
        guard components.allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." && !$0.contains("\0") }) else {
            throw StorageError.invalidRequest("“\(key)” is not a valid path.")
        }
        return (place == "/" ? "" : place) + "/" + components.joined(separator: "/")
    }

    /// The path of an item that is moved, replaced or deleted, so not a bucket itself.
    private static func itemPath(_ key: String, in bucket: String, of session: Session) throws -> String {
        guard !key.isEmpty else { throw StorageError.invalidRequest("This folder is the storage itself.") }
        return try path(key, in: bucket, of: session)
    }

    /// What a key stands for: keys ending in `/` find only folders and others only files.
    private static func existing(_ key: String, in bucket: String, of session: Session) async throws -> (path: String, attributes: SFTPAttributes) {
        let path = try path(key, in: bucket, of: session)
        guard let attributes = try await session.connection.attributes(path), attributes.kind == (key.isEmpty || key.hasSuffix("/") ? .folder : .file) else {
            throw StorageError(kind: .service, code: "NoSuchKey", message: "“\(key)” does not exist.", statusCode: 404)
        }
        return (path, attributes)
    }

    private static func alreadyExists(_ path: String) -> StorageError {
        StorageError(kind: .service, code: "AlreadyExists", message: "“\(DrivePath.split(path).component)” already exists in this folder.", statusCode: 409)
    }

    // MARK: Buckets

    public func listBuckets() async throws -> [BucketInfo] { try await repeatable { $0.places.map { BucketInfo(name: $0.name) } } }

    public func headBucket(_ bucket: String) async throws { _ = try await repeatable { try Self.place(bucket, in: $0) } }

    public func usage(of bucket: String) async throws -> StorageUsage? {
        try await repeatable { try await $0.connection.usage(try Self.place(bucket, in: $0)) }
    }

    // MARK: Listing

    public func listObjects(_ request: ListObjectsRequest) async throws -> ListPage { try await listing.list(request) }

    private func children(bucket: String, folder: String, page: String?, limit: Int) async throws -> DriveListing.Page? {
        let items: ArraySlice<DriveItem>
        if let page {
            guard let rest = pages[page] else { throw StorageError.invalidRequest("This listing has expired. Refresh the folder.") }
            items = rest
        } else {
            guard let all = try await repeatable({ try await Self.items(bucket: bucket, folder: folder, of: $0) }) else { return nil }
            items = all[...]
        }
        let rest = items.dropFirst(max(1, limit))
        guard !rest.isEmpty else { return (Array(items), nil) }
        let token = UUID().uuidString
        pages[token] = rest
        pageOrder.append(token)
        if pageOrder.count > 64 { pages[pageOrder.removeFirst()] = nil }
        return (Array(items.prefix(max(1, limit))), token)
    }

    private static func items(bucket: String, folder: String, of session: Session) async throws -> [DriveItem]? {
        let path = try path(folder, in: bucket, of: session)
        let connection = session.connection
        let contents: [(name: String, attributes: SFTPAttributes)]
        do {
            contents = try await connection.contents(path)
        } catch let error as StorageError where error.isNotFound {
            return nil
        }
        // What a link leads to decides whether it is shown as a folder or a file.
        let links = contents.indices.filter { contents[$0].attributes.kind == .link }
        let found = OSAllocatedUnfairLock<[Int: SFTPAttributes]>(initialState: [:])
        try await SFTPConnection.concurrently(links.count) { link in
            let index = links[link]
            // A link that cannot be followed is shown as it is.
            guard let target = try? await connection.attributes(path + "/" + contents[index].name) else { return try Task.checkCancellation() }
            found.withLock { $0[index] = target }
        }
        let targets = found.withLock { $0 }
        let items = contents.enumerated().compactMap { index, item -> DriveItem? in
            let isLink = item.attributes.kind == .link
            let attributes = targets[index] ?? item.attributes
            // Reading a device or a pipe could wait forever.
            guard attributes.kind != .other else { return nil }
            return DriveItem(id: item.name, component: item.name, isFolder: attributes.kind == .folder, isLink: isLink,
                             size: attributes.kind == .folder ? 0 : attributes.size, modified: attributes.modified, eTag: attributes.eTag)
        }
        return items.sorted { $0.isFolder == $1.isFolder ? $0.component < $1.component : $0.isFolder }
    }

    // MARK: Reading

    private static func metadata(_ attributes: SFTPAttributes, key: String, size: Int64? = nil) -> ObjectMetadata {
        ObjectMetadata(key: key, size: size ?? (attributes.kind == .folder ? 0 : attributes.size), eTag: attributes.eTag, lastModified: attributes.modified)
    }

    public func headObject(bucket: String, key: String, versionID: String?) async throws -> ObjectMetadata {
        try await repeatable { Self.metadata(try await Self.existing(key, in: bucket, of: $0).attributes, key: key) }
    }

    /// Opens a file for `body` and closes it afterwards.
    private static func reading<Value: Sendable>(_ key: String, in bucket: String, of session: Session,
                                                 _ body: (_ handle: Data, _ attributes: SFTPAttributes) async throws -> Value) async throws -> Value {
        let path = try await existing(key, in: bucket, of: session).path
        let handle = try await session.connection.openForReading(path)
        do {
            let value = try await body(handle, try await session.connection.attributes(handle: handle))
            await session.connection.close(handle)
            return value
        } catch {
            await session.connection.close(handle)
            throw error
        }
    }

    public func getObject(bucket: String, key: String, versionID: String?, range: ByteRange?, maxBytes: Int) async throws -> ObjectData {
        try await repeatable { session in
            try await Self.reading(key, in: bucket, of: session) { handle, attributes in
                let total = attributes.size
                guard let clamped = ByteRange(first: range?.first ?? 0, last: min(range?.last ?? .max, total - 1)) else {
                    return ObjectData(data: Data(), metadata: Self.metadata(attributes, key: key, size: 0), totalSize: total)
                }
                guard clamped.length <= Int64(maxBytes) else {
                    throw StorageError(kind: .responseTooLarge, message: "The file is larger than \(maxBytes) bytes.")
                }
                let parts = OSAllocatedUnfairLock<[Int64: Data]>(initialState: [:])
                try await SFTPConnection.forEachChunk(of: clamped.length) { offset, count in
                    let part = try await session.connection.read(handle, offset: clamped.first + offset, count: count)
                    parts.withLock { $0[offset] = part }
                }
                let data = parts.withLock { $0 }.sorted { $0.key < $1.key }.reduce(into: Data(capacity: Int(clamped.length))) { $0.append($1.value) }
                return ObjectData(data: data, metadata: Self.metadata(attributes, key: key, size: clamped.length), totalSize: total)
            }
        }
    }

    public func downloadObject(bucket: String, key: String, versionID: String?, range: ByteRange?, ifMatch: String?, descriptor: Int32,
                               fileOffset: Int64, progress: TransferProgressHandler?) async throws -> ObjectMetadata {
        try await repeatable { session in
            try await Self.reading(key, in: bucket, of: session) { handle, attributes in
                let changed = StorageError(kind: .service, code: "PreconditionFailed", message: "“\(key)” changed on the server.", statusCode: 412)
                guard ifMatch == nil || ifMatch == attributes.eTag else { throw changed }
                let first = range?.first ?? 0
                let length = range?.length ?? attributes.size
                try await Self.counting(progress) { progress in
                    try await SFTPConnection.forEachChunk(of: length) { offset, count in
                        let data = try await session.connection.read(handle, offset: first + offset, count: count)
                        try Self.write(data, to: descriptor, at: fileOffset + offset)
                        progress(Int64(count))
                    }
                }
                guard try await session.connection.attributes(handle: handle).eTag == attributes.eTag else {
                    progress?(-length)
                    throw changed
                }
                return Self.metadata(attributes, key: key, size: length)
            }
        }
    }

    private static func write(_ data: Data, to descriptor: Int32, at offset: Int64) throws {
        try data.withUnsafeBytes { buffer in
            var done = 0
            while done < buffer.count {
                let result = pwrite(descriptor, buffer.baseAddress! + done, buffer.count - done, off_t(offset) + off_t(done))
                if result < 0, errno == EINTR { continue }
                guard result > 0 else { throw StorageError.localFile("Could not write the file: \(String(cString: strerror(errno))).") }
                done += result
            }
        }
    }

    /// Takes back the progress of work that failed, because it starts over.
    private static func counting(_ progress: TransferProgressHandler?, _ body: (@escaping TransferProgressHandler) async throws -> Void) async throws {
        let counted = OSAllocatedUnfairLock<Int64>(initialState: 0)
        do {
            try await body { bytes in
                counted.withLock { $0 += bytes }
                progress?(bytes)
            }
        } catch {
            progress?(-counted.withLock { $0 })
            throw error
        }
    }

    // MARK: Writing

    /// Creates a folder and its missing parents.
    private static func ensureFolder(_ path: String, _ connection: SFTPConnection) async throws {
        func create() async throws -> StorageError? {
            do {
                try await connection.createFolder(path)
                return nil
            } catch let error as StorageError where error.kind == .service {
                return error
            }
        }
        guard path != "/", let error = try await create() else { return }
        // It is there already, or its parent is missing.
        if let existing = try await connection.attributes(path) {
            guard existing.kind == .folder else { throw alreadyExists(path) }
            return
        }
        guard error.isNotFound || error.code == SFTPConnection.failure else { throw error }
        try await ensureFolder(parent(of: path), connection)
        if let error = try await create(), try await connection.attributes(path)?.kind != .folder { throw error }
    }

    private static func parent(of path: String) -> String {
        let folder = DrivePath.split(path).folder
        return folder == "/" ? folder : String(folder.dropLast())
    }

    public func putObject(bucket: String, key: String, body: Data, options: ObjectWriteOptions, progress: TransferProgressHandler?) async throws -> PutResult {
        let session = try await session()
        if key.hasSuffix("/") {
            try await Self.ensureFolder(try Self.itemPath(key, in: bucket, of: session), session.connection)
            return PutResult()
        }
        return try await upload(key, bucket: bucket, size: Int64(body.count), progress: progress) { offset, count in
            body.subdata(in: body.startIndex + Int(offset)..<body.startIndex + Int(offset) + count)
        }
    }

    public func putFile(bucket: String, key: String, file: URL, options: ObjectWriteOptions, progress: TransferProgressHandler?) async throws -> PutResult {
        let reader = try LocalFileReader(url: file)
        return try await upload(key, bucket: bucket, size: reader.size, progress: progress) { try reader.read(offset: $0, length: Int64($1)) }
    }

    private func upload(_ key: String, bucket: String, size: Int64, progress: TransferProgressHandler?,
                        read: @escaping @Sendable (Int64, Int) throws -> Data) async throws -> PutResult {
        try await repeatable { session in
            try await Self.store(key, bucket: bucket, size: size, in: session) { handle in
                try await Self.counting(progress) { progress in
                    try await SFTPConnection.forEachChunk(of: size) { offset, count in
                        try await session.connection.write(try read(offset, count), to: handle, offset: offset)
                        progress(Int64(count))
                    }
                }
            }
        }
    }

    /// Writes a file under a temporary name next to its place and then puts it there, so an interruption never leaves half a
    /// file and never damages the one that is replaced.
    private static func store(_ key: String, bucket: String, size: Int64, in session: Session, fill: (Data) async throws -> Void) async throws -> PutResult {
        let connection = session.connection
        var path = try itemPath(key, in: bucket, of: session)
        let replaced = try await connection.attributes(path)
        if let replaced {
            guard replaced.kind == .file else { throw alreadyExists(path) }
            path = try await connection.realPath(path) // a link stays a link
        }
        let folder = parent(of: path)
        let temporary = (folder == "/" ? "" : folder) + "/.cloudtray-\(UUID().uuidString.prefix(8)).part"
        let handle: Data
        do {
            handle = try await connection.create(temporary)
        } catch let error as StorageError where error.isNotFound {
            try await ensureFolder(folder, connection)
            handle = try await connection.create(temporary)
        }
        do {
            try await fill(handle)
            if let permissions = replaced?.permissions { try? await connection.setPermissions(permissions & 0o777, handle: handle) }
            let stored = try await connection.attributes(handle: handle)
            guard stored.size == size else { throw StorageError.invalidResponse("The upload of “\(key)” was incomplete.") }
            try await connection.finish(handle)
            if replaced == nil, !connection.supports("posix-rename@openssh.com") {
                try await connection.rename(temporary, to: path)
            } else {
                try await connection.replace(path, with: temporary)
            }
            return PutResult(eTag: stored.eTag)
        } catch {
            // Also when the task is cancelled.
            await Task {
                try? await connection.finish(handle)
                try? await connection.remove(temporary)
            }.value
            throw error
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

    public func moveObject(_ request: CopyObjectRequest) async throws {
        let session = try await session(), connection = session.connection
        _ = try await Self.existing(request.sourceKey, in: request.sourceBucket, of: session)
        let source = try Self.itemPath(request.sourceKey, in: request.sourceBucket, of: session)
        let destination = try Self.itemPath(request.destinationKey, in: request.destinationBucket, of: session)
        if source == destination { return }
        guard !destination.hasPrefix(source + "/") else { throw StorageError.invalidRequest("A folder cannot be moved into itself.") }
        // Not every server refuses to rename onto an existing file.
        guard try await connection.attributes(destination, followsLinks: false) == nil else { throw Self.alreadyExists(destination) }
        do {
            try await connection.rename(source, to: destination)
        } catch let error as StorageError where error.kind == .service && !error.isAccessDenied {
            let folder = Self.parent(of: destination)
            if try await connection.attributes(folder) == nil {
                try await Self.ensureFolder(folder, connection)
                return try await connection.rename(source, to: destination)
            }
            // The usual reason that is left: another disk of the server.
            guard try await connection.attributes(source, followsLinks: false)?.kind == .file else {
                throw StorageError(kind: .service, code: error.code, message: "The server could not move “\(DrivePath.split(source).component)”. "
                    + "Folders cannot be moved to another disk of the server; copy them instead.")
            }
            _ = try await copyObject(request)
            try await connection.remove(source)
        }
    }

    public func copyObject(_ request: CopyObjectRequest) async throws -> PutResult {
        let session = try await session()
        if request.sourceKey.hasSuffix("/") {
            try await Self.ensureFolder(try Self.itemPath(request.destinationKey, in: request.destinationBucket, of: session), session.connection)
            return PutResult()
        }
        return try await Self.reading(request.sourceKey, in: request.sourceBucket, of: session) { source, attributes in
            try await Self.store(request.destinationKey, bucket: request.destinationBucket, size: attributes.size, in: session) { handle in
                if attributes.size == 0 { return }
                if try await session.connection.copy(source, to: handle) { return }
                try await SFTPConnection.forEachChunk(of: attributes.size) { offset, count in
                    try await session.connection.write(try await session.connection.read(source, offset: offset, count: count), to: handle, offset: offset)
                }
            }
        }
    }

    /// Deletes a file, or a folder with everything in it. There is no trash.
    public func deleteObject(bucket: String, key: String, versionID: String?) async throws {
        let session = try await session()
        let path = try Self.itemPath(key, in: bucket, of: session)
        guard let item = try await session.connection.attributes(path, followsLinks: false) else { return }
        guard item.kind == .folder else {
            // A link to a folder is listed as a folder; only the link goes, never what it leads to.
            guard !key.hasSuffix("/") || item.kind == .link else { return }
            return try await session.connection.remove(path)
        }
        // `a` must never delete the folder `a/`.
        guard key.hasSuffix("/") else { return }
        try await Self.removeTree(path, session.connection)
    }

    private static func removeTree(_ path: String, _ connection: SFTPConnection) async throws {
        let contents = try await connection.contents(path)
        let files = contents.filter { $0.attributes.kind != .folder }.map { path + "/" + $0.name }
        try await SFTPConnection.concurrently(files.count) { index in
            do {
                try await connection.remove(files[index])
            } catch let error as StorageError where error.isNotFound {}
        }
        for folder in contents where folder.attributes.kind == .folder { try await removeTree(path + "/" + folder.name, connection) }
        do {
            try await connection.removeFolder(path)
        } catch let error as StorageError where error.isNotFound {}
    }

    public func deleteObjects(bucket: String, objects: [ObjectReference]) async throws -> DeleteResult {
        try await deleteIndividually(bucket: bucket, objects: objects)
    }
}
