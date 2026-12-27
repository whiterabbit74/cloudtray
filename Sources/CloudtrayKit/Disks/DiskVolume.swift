import Foundation
import StorageKit
import StorageSigning

/// A storage as a disk: answers the WebDAV requests of the Mac's file system.
///
/// Finder asks about the same items over and over, so folders are remembered for a few seconds and kept up to date with the
/// changes made here. The files that macOS scatters over disks (`.DS_Store`, `._name`) never reach the storage; they live in
/// `folder` until the disk is ejected.
public actor DiskVolume {
    static let partSize: Int64 = 8 << 20
    /// Finder reads folders in full, and object storage bills every 1,000 items.
    private static let maximumItems = 100_000
    private static let copiesAtOnce = 6

    /// Private to this disk; removed with it.
    nonisolated let folder: URL
    private let storage: any ObjectStorage
    private let buckets: [BucketInfo]
    private let onlyBucket: String?
    private let partSize: Int64
    private let limiter = AsyncLimiter(limit: 8)
    private let startDate = Date()

    private struct Place: Hashable {
        /// Nil: the list of buckets.
        var bucket: String?
        /// Empty or ending in `/`.
        var prefix = ""
    }

    private struct Item {
        /// As the storage spells it.
        var name: String
        var isFolder: Bool
        var size: Int64 = 0
        var modified: Date?
        var eTag: String?
    }

    private struct Listing {
        var items: [String: Item]
        var expires: Date
    }

    private struct Litter {
        var file: URL
        var size: Int64
        var modified: Date
    }

    private var listings: [Place: Listing] = [:]
    private var loading: [Place: (id: UUID, task: Task<[String: Item], any Error>)] = [:]
    /// By path on the disk.
    private var litter: [[String]: Litter] = [:]

    /// - Parameter onlyBucket: is the disk itself instead of a folder on it.
    public init(storage: any ObjectStorage, buckets: [BucketInfo], onlyBucket: String?, partSize: Int64) throws {
        self.storage = storage
        self.buckets = buckets
        self.onlyBucket = onlyBucket
        self.partSize = partSize
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("cloudtray-disk-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    }

    deinit { try? FileManager.default.removeItem(at: folder) }

    // MARK: Requests

    private struct Refusal: Error {
        var status: Int
        init(_ status: Int) { self.status = status }
    }

    /// - Parameter base: the names in front of every path in an answer.
    func respond(to request: DiskRequest, base: [String] = []) async -> DiskResponse {
        do {
            if storage.isReadOnly, ["PUT", "DELETE", "MKCOL", "MOVE", "LOCK", "PROPPATCH"].contains(request.method) { throw Refusal(403) }
            switch request.method {
            case "OPTIONS":
                // The system mounts a disk that cannot be locked read-only.
                return DiskResponse(status: 200, headers: [("DAV", storage.isReadOnly ? "1" : "1, 2"), ("MS-Author-Via", "DAV"), ("Allow", storage.isReadOnly
                    ? "OPTIONS, GET, HEAD, PROPFIND" : "OPTIONS, GET, HEAD, PROPFIND, PUT, DELETE, MKCOL, MOVE, LOCK, UNLOCK, PROPPATCH")])
            case "PROPFIND": return try await properties(request, base: base)
            case "GET", "HEAD": return try await read(request)
            case "PUT": return try await write(request)
            case "DELETE": return try await delete(request.path)
            case "MKCOL": return try await makeFolder(request.path)
            case "MOVE": return try await move(request)
            case "LOCK": return lock(request)
            case "UNLOCK": return DiskResponse(status: 204)
            case "PROPPATCH":
                return .xml(207, #"<D:multistatus xmlns:D="DAV:"><D:response><D:href>\#(Self.href(base + request.path, isFolder: false))</D:href>"#
                    + "<D:status>HTTP/1.1 403 Forbidden</D:status></D:response></D:multistatus>")
            default: return DiskResponse(status: 405)
            }
        } catch let refusal as Refusal {
            return DiskResponse(status: refusal.status)
        } catch {
            return DiskResponse(status: Self.status(of: StorageError.wrap(error)))
        }
    }

    private static func status(of error: StorageError) -> Int {
        if error.kind == .readOnly { return 403 }
        if error.isNotFound { return 404 }
        if error.code == "PreconditionFailed" || error.code == "AlreadyExists" { return 412 }
        switch error.statusCode {
        case 507?, 413?: return 507
        // 401 would make the system ask for the disk's password.
        case 401?, 403?: return 403
        default: return 502
        }
    }

    /// Only this Mac uses the disk and its file system does the locking; the token is a formality it insists on.
    private func lock(_ request: DiskRequest) -> DiskResponse {
        let token = request.headers["if"].flatMap { text in
            text.range(of: "opaquelocktoken:").map { String(text[$0.lowerBound...].prefix { $0 != ">" }) }
        } ?? "opaquelocktoken:\(UUID().uuidString)"
        return .xml(200, #"<D:prop xmlns:D="DAV:"><D:lockdiscovery><D:activelock><D:locktype><D:write/></D:locktype><D:lockscope><D:exclusive/></D:lockscope>"#
            + "<D:depth>0</D:depth><D:timeout>Second-3600</D:timeout><D:locktoken><D:href>\(XMLWriter.escape(token))</D:href></D:locktoken>"
            + "</D:activelock></D:lockdiscovery></D:prop>", headers: [("Lock-Token", "<\(token)>")])
    }

    // MARK: Properties

    /// The space of the storage is left out on purpose: told a quota, macOS 27 hangs forever inside the mount call, whatever the numbers.
    private func properties(_ request: DiskRequest, base: [String]) async throws -> DiskResponse {
        let depth = request.headers["depth"] ?? "infinity"
        guard depth == "0" || depth == "1" else { throw Refusal(403) }
        let item = try await existing(request.path)
        var text = #"<D:multistatus xmlns:D="DAV:">"#
        text += Self.entry(item, at: base + request.path, date: startDate)
        if depth == "1", item.isFolder, let place = try await place(request.path[...]) {
            for child in try await items(in: place).values { text += Self.entry(child, at: base + request.path + [child.name], date: startDate) }
            for (path, file) in litter where path.dropLast().elementsEqual(request.path) { text += Self.entry(Self.item(path, file), at: base + path, date: startDate) }
        }
        return .xml(207, text + "</D:multistatus>")
    }

    private static func href(_ path: [String], isFolder: Bool) -> String {
        path.reduce("") { $0 + "/" + PercentEncoding.encodeQueryComponent($1) } + (isFolder ? "/" : "")
    }

    private static func entry(_ item: Item, at path: [String], date: Date) -> String {
        let modified = item.modified ?? date
        var text = "<D:response><D:href>\(href(path, isFolder: item.isFolder))</D:href><D:propstat><D:prop>"
        text += item.isFolder ? "<D:resourcetype><D:collection/></D:resourcetype>" : "<D:resourcetype/><D:getcontentlength>\(max(0, item.size))</D:getcontentlength>"
        text += "<D:getlastmodified>\(httpDate(modified))</D:getlastmodified><D:creationdate>\(modified.formatted(.iso8601))</D:creationdate>"
        if let eTag = item.eTag { text += "<D:getetag>\(XMLWriter.escape(eTag))</D:getetag>" }
        return text + "</D:prop><D:status>HTTP/1.1 200 OK</D:status></D:propstat></D:response>"
    }

    private static let httpDateFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(identifier: "GMT")
        formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss 'GMT'"
        return formatter
    }()

    private static func httpDate(_ date: Date) -> String { httpDateFormatter.string(from: date) }

    // MARK: Finding items

    /// Files that macOS leaves behind on every disk.
    static func isLitter(_ name: String) -> Bool {
        name.hasPrefix("._") || [".DS_Store", ".Spotlight-V100", ".Trashes", ".fseventsd", ".TemporaryItems", ".apdisk", ".hidden",
                                 ".metadata_never_index", ".metadata_never_index_unless_rootfs", ".metadata_direct_scope_only", ".ql_disablethumbnails",
                                 ".ql_disablecache", ".localized", ".VolumeIcon.icns", ".com.apple.timemachine.donotpresent"].contains(name)
    }

    private static func item(_ path: [String], _ file: Litter) -> Item {
        Item(name: path.last ?? "", isFolder: false, size: file.size, modified: file.modified)
    }

    private var root: Place { Place(bucket: onlyBucket) }

    private func existing(_ path: [String]) async throws -> Item {
        guard let item = try await find(path) else { throw Refusal(404) }
        return item
    }

    private func find(_ path: [String]) async throws -> Item? {
        guard let name = path.last else { return Item(name: "", isFolder: true) }
        if Self.isLitter(name) { return litter[path].map { Self.item(path, $0) } }
        guard let place = try await place(path.dropLast()) else { return nil }
        return try await items(in: place)[name]
    }

    /// The folder at a path. A folder that was there a while ago is taken to be still there; its own listing will tell.
    private func place(_ path: ArraySlice<String>) async throws -> Place? {
        guard let name = path.last else { return root }
        guard let parent = try await place(path.dropLast()) else { return nil }
        var item = listings[parent]?.items[name]
        if item?.isFolder != true { item = try await items(in: parent)[name] }
        guard let item, item.isFolder else { return nil }
        return parent.bucket == nil ? Place(bucket: item.name) : Place(bucket: parent.bucket, prefix: parent.prefix + item.name + "/")
    }

    private func items(in place: Place) async throws -> [String: Item] {
        if let known = listings[place], known.expires > Date() { return known.items }
        if let running = loading[place] { return try await running.task.value }
        let id = UUID()
        let start = Date()
        let task = Task { try await load(place) }
        loading[place] = (id, task)
        defer { if loading[place]?.id == id { loading[place] = nil } }
        let items = try await task.value
        // Not when something was changed here in the meantime.
        if loading[place]?.id == id {
            if listings.count >= 500 { listings = listings.filter { $0.value.expires > Date() } }
            listings[place] = Listing(items: items, expires: Date(timeIntervalSinceNow: max(10, 20 * -start.timeIntervalSinceNow)))
        }
        return items
    }

    private nonisolated func load(_ place: Place) async throws -> [String: Item] {
        guard let bucket = place.bucket else {
            // Listing buckets may be denied; then there is what the connection started with.
            let buckets = (try? await storage.listBuckets()) ?? buckets
            return Dictionary(buckets.map { ($0.name, Item(name: $0.name, isFolder: true, modified: $0.creationDate)) }, uniquingKeysWith: { $1 })
        }
        var items: [String: Item] = [:]
        var token: ListToken?
        repeat {
            let page = try await storage.listObjects(ListObjectsRequest(bucket: bucket, prefix: place.prefix, token: token))
            for object in page.objects {
                let name = String(object.key.dropFirst(place.prefix.count))
                guard Self.isValid(name), items[name]?.isFolder != true else { continue }
                items[name] = Item(name: name, isFolder: false, size: object.size, modified: object.lastModified, eTag: object.eTag)
            }
            // A disk cannot have a file and a folder of the same name: the folder is shown.
            for prefix in page.commonPrefixes {
                let name = String(prefix.dropFirst(place.prefix.count).dropLast())
                if Self.isValid(name) { items[name] = Item(name: name, isFolder: true) }
            }
            // Half a folder would be worse than none: what is missing could be overwritten.
            guard items.count <= Self.maximumItems else { throw StorageError.invalidRequest("The folder has too many items for a disk.") }
            let next = page.isTruncated ? page.nextToken : nil
            guard next == nil || next != token else { throw StorageError.invalidResponse("The server returned the same listing page twice.") }
            token = next
        } while token != nil
        return items
    }

    private static func isValid(_ name: String) -> Bool {
        !name.isEmpty && !name.contains("/") && !name.contains("\0") && name != "." && name != ".." && !isLitter(name)
    }

    /// Records a change made here, so the folder need not be listed again.
    private func update(_ place: Place, _ change: (inout [String: Item]) -> Void) {
        loading[place] = nil
        if listings[place] != nil { change(&listings[place]!.items) }
    }

    private func forgetFolder(_ place: Place) {
        func isInside(_ other: Place) -> Bool { other.bucket == place.bucket && other.prefix.hasPrefix(place.prefix) }
        listings = listings.filter { !isInside($0.key) }
        loading = loading.filter { !isInside($0.key) }
    }

    /// Bucket, folder and key for something that is written.
    private func target(_ path: [String]) async throws -> (bucket: String, place: Place, name: String) {
        guard let name = path.last else { throw Refusal(403) }
        guard let place = try await place(path.dropLast()) else { throw Refusal(409) }
        guard let bucket = place.bucket, Self.isValid(name) else { throw Refusal(403) }
        return (bucket, place, try await items(in: place)[name]?.name ?? name.precomposedStringWithCanonicalMapping)
    }

    // MARK: Reading

    private func read(_ request: DiskRequest) async throws -> DiskResponse {
        if let file = litter[request.path] {
            // ponytail: a few KB each, read at once.
            return DiskResponse(status: 200, headers: [("Last-Modified", Self.httpDate(file.modified))], body: .data(try Data(contentsOf: file.file)))
        }
        var item = try await existing(request.path)
        guard !item.isFolder, let place = try await place(request.path.dropLast()), let bucket = place.bucket else { throw Refusal(405) }
        let key = place.prefix + item.name
        // Documents that the service converts have no size until they are asked for.
        if item.size == 0 {
            let metadata = try await storage.headObject(bucket: bucket, key: key, versionID: nil)
            (item.size, item.eTag) = (metadata.size, metadata.eTag)
        }
        var headers = [("Accept-Ranges", "bytes"), ("Last-Modified", Self.httpDate(item.modified ?? startDate)), ("Content-Type", ContentTypes.guess(forKey: key))]
        if let eTag = item.eTag {
            headers.append(("ETag", eTag))
            if request.headers["if-none-match"] == eTag { return DiskResponse(status: 304, headers: headers) }
        }
        var range = (first: Int64(0), last: item.size - 1)
        var status = 200
        if let text = request.headers["range"], request.headers["if-range"].map({ $0 == item.eTag }) ?? true, let wanted = Self.range(text, size: item.size) {
            guard wanted.first <= wanted.last else { return DiskResponse(status: 416, headers: [("Content-Range", "bytes */\(item.size)")]) }
            range = wanted
            status = 206
            headers.append(("Content-Range", "bytes \(wanted.first)-\(wanted.last)/\(item.size)"))
        }
        let total = range.last - range.first + 1
        if total <= 0 || request.method == "HEAD" {
            return DiskResponse(status: status, headers: headers, body: .content(first: Data(), total: max(0, total)) { _, _ in Data() })
        }
        let (storage, start, eTag) = (storage, range.first, item.eTag)
        let load: @Sendable (Int64, Int64) async throws -> Data = { offset, length in
            guard let part = ByteRange(first: start + offset, last: start + offset + length - 1) else { return Data() }
            let result = try await storage.getObject(bucket: bucket, key: key, versionID: nil, range: part, maxBytes: Int(length))
            guard eTag == nil || result.metadata.eTag == nil || result.metadata.eTag == eTag else {
                throw StorageError(kind: .service, code: "PreconditionFailed", message: "“\(key)” changed on the server.", statusCode: 412)
            }
            return result.data
        }
        let length = min(total, 1 << 20)
        let first: Data
        do {
            first = try await load(0, length)
            guard first.count == length else { throw StorageError.invalidResponse("The file is shorter than expected.") }
        } catch {
            // The folder is out of date: the next request sees the file as it is.
            listings[place] = nil
            throw error
        }
        return DiskResponse(status: status, headers: headers, body: .content(first: first, total: total, load: load))
    }

    /// `bytes=5-`, `bytes=5-9` or `bytes=-5`; nil for anything else, which is answered with the whole file.
    static func range(_ text: String, size: Int64) -> (first: Int64, last: Int64)? {
        guard text.hasPrefix("bytes=") else { return nil }
        let parts = text.dropFirst(6).split(separator: "-", omittingEmptySubsequences: false).map { $0.trimmingCharacters(in: .whitespaces) }
        guard parts.count == 2 else { return nil }
        if parts[0].isEmpty { return Int64(parts[1]).map { (max(0, size - max(0, $0)), size - 1) } }
        guard let first = Int64(parts[0]), first >= 0, let last = parts[1].isEmpty ? size - 1 : Int64(parts[1]) else { return nil }
        return (first, min(last, size - 1))
    }

    // MARK: Changing

    private func write(_ request: DiskRequest) async throws -> DiskResponse {
        guard case let .file(file) = request.body, let last = request.path.last else { throw Refusal(405) }
        let size = Int64(try file.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0)
        if Self.isLitter(last) {
            let kept = folder.appendingPathComponent(UUID().uuidString)
            try FileManager.default.moveItem(at: file, to: kept)
            if let old = litter.updateValue(Litter(file: kept, size: size, modified: Date()), forKey: request.path) { try? FileManager.default.removeItem(at: old.file) }
            return DiskResponse(status: 201)
        }
        let (bucket, place, name) = try await target(request.path)
        let old = try await items(in: place)[name]
        guard old?.isFolder != true else { throw Refusal(405) }
        let key = place.prefix + name
        let options = ObjectWriteOptions(contentType: ContentTypes.guess(forKey: key))
        let result = try await ObjectUploader(storage: storage, limiter: limiter)
            .upload(file: file, bucket: bucket, key: key, options: options, partSize: partSize, progress: { _ in }, onCheckpoint: { _ in })
        update(place) { $0[name] = Item(name: name, isFolder: false, size: size, modified: Date(), eTag: result.eTag) }
        return DiskResponse(status: old == nil ? 201 : 204, headers: result.eTag.map { [("ETag", $0)] } ?? [])
    }

    private func makeFolder(_ path: [String]) async throws -> DiskResponse {
        guard let last = path.last, !Self.isLitter(last) else { throw Refusal(403) }
        let (bucket, place, name) = try await target(path)
        guard try await items(in: place)[name] == nil else { throw Refusal(405) }
        _ = try await storage.putObject(bucket: bucket, key: place.prefix + name + "/", body: Data(),
                                        options: ObjectWriteOptions(contentType: "application/x-directory"), progress: nil)
        update(place) { $0[name] = Item(name: name, isFolder: true, modified: Date()) }
        return DiskResponse(status: 201)
    }

    private func delete(_ path: [String]) async throws -> DiskResponse {
        if let last = path.last, Self.isLitter(last) {
            guard let file = litter.removeValue(forKey: path) else { throw Refusal(404) }
            try? FileManager.default.removeItem(at: file.file)
            return DiskResponse(status: 204)
        }
        let item = try await existing(path)
        let (bucket, place, name) = try await target(path)
        let key = place.prefix + name + (item.isFolder ? "/" : "")
        let inside = Place(bucket: bucket, prefix: key)
        defer { if item.isFolder { forgetFolder(inside) } }
        if item.isFolder, !storage.capabilities.supports(.nativeFolders) {
            try await deleteEverything(under: key, in: bucket)
        } else {
            try await storage.deleteObject(bucket: bucket, key: key, versionID: nil)
        }
        if item.isFolder { moveLitter(from: path, to: nil) }
        update(place) { $0[name] = nil }
        await keepFolder(place)
        return DiskResponse(status: 204)
    }

    /// In object storage a folder is only the beginning of names: it would vanish from the disk with its last file.
    private func keepFolder(_ place: Place) async {
        guard let bucket = place.bucket, !place.prefix.isEmpty, !storage.capabilities.supports(.nativeFolders), listings[place]?.items.isEmpty == true else { return }
        _ = try? await storage.putObject(bucket: bucket, key: place.prefix, body: Data(), options: ObjectWriteOptions(contentType: "application/x-directory"), progress: nil)
    }

    private func deleteEverything(under prefix: String, in bucket: String) async throws {
        // Collected first: deleting while listing would move the pages.
        try await delete(try await everything(under: prefix, in: bucket), in: bucket)
    }

    private func delete(_ objects: [ObjectEntry], in bucket: String) async throws {
        for start in stride(from: 0, to: objects.count, by: 1_000) {
            let batch = objects[start..<min(start + 1_000, objects.count)].map { ObjectReference(key: $0.key) }
            let result = try await storage.deleteObjects(bucket: bucket, objects: batch)
            if let failure = result.failures.first { throw StorageError(kind: .service, code: failure.code, message: failure.message, statusCode: 403) }
        }
    }

    private func everything(under prefix: String, in bucket: String) async throws -> [ObjectEntry] {
        var objects: [ObjectEntry] = []
        try await ObjectEnumerator(storage: storage).forEachPage(bucket: bucket, prefix: prefix) { page in
            objects += page
            return true
        }
        return objects
    }

    private func moveLitter(from path: [String], to destination: [String]?) {
        for (old, file) in litter where old.count > path.count && old.starts(with: path) {
            litter[old] = nil
            if let destination { litter[destination + old.dropFirst(path.count)] = file } else { try? FileManager.default.removeItem(at: file.file) }
        }
    }

    private func move(_ request: DiskRequest) async throws -> DiskResponse {
        guard let destination = request.destination, let newName = destination.last, let oldName = request.path.last else {
            throw Refusal(400)
        }
        let overwrites = request.headers["overwrite"]?.uppercased() != "F"
        guard Self.isLitter(oldName) == Self.isLitter(newName) else { throw Refusal(403) }
        if Self.isLitter(oldName) {
            guard overwrites || litter[destination] == nil else { throw Refusal(412) }
            guard let file = litter.removeValue(forKey: request.path) else { throw Refusal(404) }
            if let old = litter.updateValue(file, forKey: destination) { try? FileManager.default.removeItem(at: old.file) }
            return DiskResponse(status: 201)
        }
        var item = try await existing(request.path)
        let (fromBucket, fromPlace, from) = try await target(request.path)
        let (toBucket, toPlace, existingName) = try await target(destination)
        let replaced = try await items(in: toPlace)[existingName]
        let isSame = fromPlace == toPlace && from == existingName
        if isSame { return DiskResponse(status: 204) }
        // A folder is never replaced: everything in it would be lost.
        guard replaced == nil || (overwrites && replaced?.isFolder == false && !item.isFolder) else { throw Refusal(412) }
        let ending = item.isFolder ? "/" : ""
        let copy = CopyObjectRequest(sourceBucket: fromBucket, sourceKey: fromPlace.prefix + from + ending,
                                     destinationBucket: toBucket, destinationKey: toPlace.prefix + existingName + ending)
        guard !item.isFolder || fromBucket != toBucket || !copy.destinationKey.hasPrefix(copy.sourceKey) else { throw Refusal(409) }
        defer {
            if item.isFolder {
                forgetFolder(Place(bucket: fromBucket, prefix: copy.sourceKey))
                forgetFolder(Place(bucket: toBucket, prefix: copy.destinationKey))
            }
        }
        if storage.capabilities.supports(.nativeFolders) {
            try await moveInPlace(copy, replacing: replaced != nil)
        } else {
            try await moveByCopying(copy, size: item.isFolder ? nil : item.size)
        }
        if item.isFolder { moveLitter(from: request.path, to: destination) }
        update(fromPlace) { $0[from] = nil }
        await keepFolder(fromPlace)
        item.name = existingName
        update(toPlace) { $0[existingName] = item }
        return DiskResponse(status: replaced == nil ? 201 : 204)
    }

    /// Services never replace anything when they move, so the old file steps aside until the new one is in its place.
    private func moveInPlace(_ request: CopyObjectRequest, replacing: Bool) async throws {
        guard replacing else { return try await storage.moveObject(request) }
        let bucket = request.destinationBucket
        let aside = request.destinationKey + ".cloudtray-\(UUID().uuidString.prefix(8))"
        try await storage.moveObject(CopyObjectRequest(sourceBucket: bucket, sourceKey: request.destinationKey, destinationBucket: bucket, destinationKey: aside))
        do {
            try await storage.moveObject(request)
        } catch {
            try? await storage.moveObject(CopyObjectRequest(sourceBucket: bucket, sourceKey: aside, destinationBucket: bucket, destinationKey: request.destinationKey))
            throw error
        }
        try? await storage.deleteObject(bucket: bucket, key: aside, versionID: nil)
    }

    /// Object storage cannot move. Nothing is deleted before everything has been copied.
    private func moveByCopying(_ request: CopyObjectRequest, size: Int64?) async throws {
        let copier = ServerSideCopier(storage: storage)
        if let size {
            _ = try await copier.copy(request, knownSize: size)
            return try await storage.deleteObject(bucket: request.sourceBucket, key: request.sourceKey, versionID: nil)
        }
        let objects = try await everything(under: request.sourceKey, in: request.sourceBucket)
        try await withThrowingTaskGroup(of: Void.self) { group in
            for (index, object) in objects.enumerated() {
                if index >= Self.copiesAtOnce { try await group.next() }
                var one = request
                one.sourceKey = object.key
                one.destinationKey = request.destinationKey + object.key.dropFirst(request.sourceKey.count)
                group.addTask { [one] in _ = try await copier.copy(one, knownSize: object.size) }
            }
            try await group.waitForAll()
        }
        // Only what was copied: something may have been added meanwhile.
        try await delete(objects, in: request.sourceBucket)
    }
}
