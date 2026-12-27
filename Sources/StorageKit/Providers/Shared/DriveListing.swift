import Foundation

/// Keys are paths, so a `/` inside a name (drives allow it) is shown as the look-alike `∕`.
enum DrivePath {
    static func component(_ name: String) -> String { name.replacingOccurrences(of: "/", with: "\u{2215}") }
    static func name(_ component: String) -> String { component.replacingOccurrences(of: "\u{2215}", with: "/") }

    /// `a/b/c.txt` → (`a/b/`, `c.txt`); `a/b/` → (`a/`, `b`).
    static func split(_ key: String) -> (folder: String, component: String) {
        let body = key.hasSuffix("/") ? key.dropLast() : Substring(key)
        guard let slash = body.lastIndex(of: "/") else { return ("", String(body)) }
        return (String(body[...slash]), String(body[body.index(after: slash)...]))
    }

    /// `name ⟨id⟩.ext`: a name that is not unique in its folder.
    static func disambiguated(_ component: String, id: String) -> String {
        guard let dot = component.lastIndex(of: "."), dot != component.startIndex else { return "\(component) ⟨\(id)⟩" }
        return "\(component[..<dot]) ⟨\(id)⟩\(component[dot...])"
    }

    static func disambiguatedID(_ component: String) -> (component: String, id: String)? {
        guard let open = component.range(of: " ⟨", options: .backwards), let close = component.range(of: "⟩", range: open.upperBound..<component.endIndex),
              close.lowerBound > open.upperBound else { return nil }
        let rest = component[close.upperBound...]
        guard rest.isEmpty || rest.hasPrefix(".") else { return nil }
        return (String(component[..<open.lowerBound] + rest), String(component[open.upperBound..<close.lowerBound]))
    }
}

/// One item of a folder on a drive.
struct DriveItem: Sendable {
    var id: String
    /// Name as a path component (see `DrivePath`).
    var component: String
    var isFolder: Bool
    /// A folder that is really a link: listing everything below stops here, because links can lead in circles.
    var isLink = false
    var size: Int64 = 0
    var modified: Date?
    var eTag: String?
}

/// Turns "children of a folder, page by page" into object listings: delimited, filtered by a name prefix, or recursive.
actor DriveListing {
    typealias Page = (items: [DriveItem], next: String?)
    /// Children of a folder (`""` or a path ending in `/`), folders before files; `nil` when there is no such folder.
    typealias Children = @Sendable (_ bucket: String, _ folder: String, _ page: String?, _ limit: Int) async throws -> Page?

    private struct Position: Sendable {
        var folder: String
        var page: String?
        /// Only names starting with this (the filter typed by the user).
        var filter = ""
        /// Names already listed, to tell duplicates apart.
        var seen = Set<String>()
    }

    private let children: Children
    private var cursors: [String: [Position]] = [:]
    private var cursorOrder: [String] = []

    init(children: @escaping Children) {
        self.children = children
    }

    func list(_ request: ListObjectsRequest) async throws -> ListPage {
        var pending: [Position]
        switch request.token {
        case let .continuation(token)?, let .marker(token)?:
            guard let saved = cursors[token] else { throw StorageError.invalidRequest("This listing has expired. Refresh the folder.") }
            pending = saved
        case nil:
            let slash = request.prefix.lastIndex(of: "/").map { request.prefix.index(after: $0) } ?? request.prefix.startIndex
            pending = [Position(folder: String(request.prefix[..<slash]), filter: String(request.prefix[slash...]))]
        }
        let isRecursive = request.delimiter == nil
        let isStart = request.token == nil
        var page = ListPage(objects: [], commonPrefixes: [], isTruncated: false, nextToken: nil, apiVersion: .v2)
        // A folder may have only filtered-out items on a page: go on until there is something to show.
        while !pending.isEmpty, page.objects.isEmpty, page.commonPrefixes.isEmpty {
            try Task.checkCancellation()
            let batch = Array(pending.prefix(request.maxKeys < 1000 ? 1 : 8))
            pending.removeFirst(batch.count)
            let children = children
            let results = try await withThrowingTaskGroup(of: (Int, Page?).self) { group in
                for (index, position) in batch.enumerated() {
                    group.addTask { (index, try await children(request.bucket, position.folder, position.page, request.maxKeys)) }
                }
                var results = [Page?](repeating: nil, count: batch.count)
                for try await (index, result) in group { results[index] = result }
                return results
            }
            var unfinished: [Position] = []
            for (var position, result) in zip(batch, results) {
                guard let result else { continue }
                if isRecursive, isStart, position.page == nil, position.filter.isEmpty, !position.folder.isEmpty, position.folder == request.prefix {
                    page.objects.append(ObjectEntry(key: position.folder, size: 0))
                }
                for item in result.items {
                    var component = item.component.isEmpty ? item.id : item.component
                    if !position.seen.insert(component + (item.isFolder ? "/" : "")).inserted {
                        component = DrivePath.disambiguated(component, id: item.id)
                    }
                    guard position.filter.isEmpty || component.hasPrefix(position.filter) else { continue }
                    let key = position.folder + component
                    if item.isFolder {
                        if isRecursive {
                            page.objects.append(ObjectEntry(key: key + "/", size: 0, lastModified: item.modified))
                            if !item.isLink { pending.append(Position(folder: key + "/")) }
                        } else {
                            page.commonPrefixes.append(key + "/")
                        }
                    } else {
                        page.objects.append(ObjectEntry(key: key, size: item.size, lastModified: item.modified, eTag: item.eTag))
                    }
                }
                if let next = result.next {
                    position.page = next
                    unfinished.append(position)
                }
            }
            pending = unfinished + pending
        }
        if !pending.isEmpty {
            let token = UUID().uuidString
            cursors[token] = pending
            cursorOrder.append(token)
            if cursorOrder.count > 64 { cursors[cursorOrder.removeFirst()] = nil }
            page.isTruncated = true
            page.nextToken = .continuation(token)
        }
        return page
    }
}

extension ObjectStorage {
    /// `deleteObjects` for services that delete one item per request. Items that are already gone count as deleted.
    func deleteIndividually(bucket: String, objects: [ObjectReference]) async throws -> DeleteResult {
        try await withThrowingTaskGroup(of: (ObjectReference, StorageError?).self) { group in
            var iterator = objects.makeIterator()
            func addNext() {
                guard let object = iterator.next() else { return }
                group.addTask {
                    do {
                        try await deleteObject(bucket: bucket, key: object.key, versionID: object.versionID)
                        return (object, nil)
                    } catch {
                        let error = StorageError.wrap(error)
                        if error.isCancellation { throw error }
                        return (object, error)
                    }
                }
            }
            for _ in 0..<6 { addNext() }
            var result = DeleteResult()
            while let (object, error) = try await group.next() {
                if let error {
                    result.failures.append(.init(key: object.key, versionID: object.versionID, code: error.code ?? "Error", message: error.message))
                } else {
                    result.deleted.append(object)
                }
                addNext()
            }
            return result
        }
    }
}
