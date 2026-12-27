import Foundation

/// Everything a window can show: all storages, one storage's buckets, or a folder (`""` is the bucket's root, any other
/// prefix ends in `/`).
public enum StoragePlace: Hashable, Sendable {
    case home
    case storage(UUID)
    case folder(UUID, bucket: String, prefix: String)

    public var accountID: UUID? {
        switch self {
        case .home: nil
        case let .storage(id), let .folder(id, _, _): id
        }
    }

    /// The place that contains this one.
    public var parent: StoragePlace? {
        switch self {
        case .home: nil
        case .storage: .home
        case let .folder(id, bucket, prefix): ObjectPath.parent(of: prefix).map { .folder(id, bucket: bucket, prefix: $0) } ?? .storage(id)
        }
    }
}

/// Pure helpers for "folder" semantics on top of flat keys with `/` delimiters.
public enum ObjectPath {
    public struct Crumb: Hashable, Sendable {
        public var title: String
        public var prefix: String
    }

    /// `photos/2024/` → [photos → `photos/`, 2024 → `photos/2024/`]. Empty segments (from `//`) are kept.
    public static func breadcrumbs(prefix: String) -> [Crumb] {
        guard !prefix.isEmpty else { return [] }
        var crumbs: [Crumb] = []
        var accumulated = ""
        let body = prefix.hasSuffix("/") ? String(prefix.dropLast()) : prefix
        for segment in body.split(separator: "/", omittingEmptySubsequences: false) {
            accumulated += segment + "/"
            crumbs.append(Crumb(title: String(segment), prefix: accumulated))
        }
        return crumbs
    }

    /// The enclosing folder prefix, or nil at the bucket root.
    public static func parent(of prefix: String) -> String? {
        guard !prefix.isEmpty else { return nil }
        let body = prefix.hasSuffix("/") ? prefix.dropLast() : Substring(prefix)
        guard let slash = body.lastIndex(of: "/") else { return "" }
        return String(body[...slash])
    }

    /// Name of `key` relative to the folder `prefix`, without the trailing `/` of folders.
    public static func displayName(of key: String, in prefix: String) -> String {
        var name = key.hasPrefix(prefix) ? String(key.dropFirst(prefix.count)) : key
        if name.hasSuffix("/") { name.removeLast() }
        return name.isEmpty ? "(empty name)" : name
    }

    /// Last path component of a key or prefix.
    public static func lastComponent(of key: String) -> String {
        let body = key.hasSuffix("/") ? String(key.dropLast()) : key
        return body.split(separator: "/", omittingEmptySubsequences: false).last.map(String.init) ?? body
    }

    /// Lower-cased extension of the last component (nil for none or dot-files).
    public static func fileExtension(of key: String) -> String? {
        let name = lastComponent(of: key)
        guard let dot = name.lastIndex(of: "."), dot != name.startIndex else { return nil }
        let ext = name[name.index(after: dot)...]
        return ext.isEmpty ? nil : ext.lowercased()
    }

    /// Server-side listing prefix for a folder plus the filter text typed by the user.
    public static func listingPrefix(folder: String, filter: String) -> String {
        folder + filter.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

/// Back/forward navigation like Finder (bounded).
public struct NavigationHistory: Sendable, Hashable {
    public static let limit = 100

    public private(set) var current: StoragePlace
    private var back: [StoragePlace] = []
    private var forward: [StoragePlace] = []

    public init(start: StoragePlace) {
        current = start
    }

    public var canGoBack: Bool { !back.isEmpty }
    public var canGoForward: Bool { !forward.isEmpty }

    public mutating func visit(_ location: StoragePlace) {
        guard location != current else { return }
        back.append(current)
        if back.count > Self.limit { back.removeFirst(back.count - Self.limit) }
        forward.removeAll()
        current = location
    }

    /// Puts `location` where the current one is, for places that only lead on to another one.
    public mutating func replaceCurrent(with location: StoragePlace) {
        current = location
        if back.last == location { back.removeLast() }
    }

    @discardableResult
    public mutating func goBack() -> StoragePlace? {
        guard let previous = back.popLast() else { return nil }
        forward.append(current)
        current = previous
        return previous
    }

    @discardableResult
    public mutating func goForward() -> StoragePlace? {
        guard let next = forward.popLast() else { return nil }
        back.append(current)
        current = next
        return next
    }
}
