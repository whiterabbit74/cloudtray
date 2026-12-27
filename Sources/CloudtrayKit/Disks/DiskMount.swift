import Foundation
import NetFS
import os
import StorageKit

/// A storage that is mounted as a disk, so Finder shows it in its sidebar.
public final class DiskMount: Sendable {
    /// Part of the address, by which leftovers of a crashed app are recognised.
    private static let marker = "cloudtray-disk"

    public let url: URL
    private let server: DiskServer

    private init(url: URL, server: DiskServer) {
        self.url = url
        self.server = server
    }

    /// - Parameter name: of the disk; made unique by the system when there is one already.
    public static func mount(_ volume: DiskVolume, name: String) async throws -> DiskMount {
        let (host, folder) = names(for: name)
        let base = [marker, folder]
        let server = try DiskServer(volume: volume, base: base)
        let port = try await server.start()
        do {
            var address = URLComponents()
            (address.scheme, address.host, address.port, address.path) = ("http", host, Int(port), "/" + base.joined(separator: "/") + "/")
            guard let url = address.url else { throw StorageError.localFile("The disk could not be mounted.") }
            return DiskMount(url: try await mount(url, password: server.password), server: server)
        } catch {
            server.stop()
            throw error
        }
    }

    /// macOS cuts the address of a network disk after this, and Finder does not show a disk whose address is cut.
    static let longestAddress = 89

    /// Finder files a network disk under the name of its server, so every disk gets a server name of its own: "Google-Drive.localhost".
    /// Spaces are not possible there. The plain address where the system does not know such names.
    /// - Returns: the server and the disk; a disk name that makes the address too long (every Cyrillic letter takes six
    ///   characters in it) is written in Latin letters.
    static func names(for name: String) -> (host: String, folder: String) {
        let safe = name.replacingOccurrences(of: "/", with: "-").replacingOccurrences(of: ":", with: "-").trimmingCharacters(in: .whitespaces.union(["."]))
        // Russian first: the general rule writes "Яндекс" as "Andeks".
        let latin = [StringTransform("Russian-Latin/BGN"), .toLatin, .stripDiacritics].reduce(safe) { $0.applyingTransform($1, reverse: false) ?? $0 }
        let words = latin.split { !($0.isASCII && ($0.isLetter || $0.isNumber)) }.joined(separator: " ")
        let label = words.prefix(24).trimmingCharacters(in: .whitespaces).replacingOccurrences(of: " ", with: "-") + ".localhost"
        let host = !words.isEmpty && isLoopback(label) ? label : "127.0.0.1"
        let room = longestAddress - "http://\(host):65535/\(marker)//".count
        let length = safe.addingPercentEncoding(withAllowedCharacters: .alphanumerics)?.count ?? .max
        if !safe.isEmpty, length <= room { return (host, safe) }
        // A space takes three characters.
        var folder = words
        while folder.count + 2 * folder.count(where: { $0 == " " }) > room { folder.removeLast() }
        folder = folder.trimmingCharacters(in: .whitespaces)
        return (host, folder.isEmpty ? "Cloudtray" : folder)
    }

    private static func isLoopback(_ host: String) -> Bool {
        var hints = addrinfo()
        (hints.ai_family, hints.ai_socktype) = (AF_INET, SOCK_STREAM)
        var found: UnsafeMutablePointer<addrinfo>?
        guard getaddrinfo(host, nil, &hints, &found) == 0, let found else { return false }
        defer { freeaddrinfo(found) }
        return found.pointee.ai_addr.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee.sin_addr.s_addr == UInt32(0x7F00_0001).bigEndian }
    }

    private static let timeout: DispatchTimeInterval = .seconds(60)

    private static func mount(_ address: URL, password: String) async throws -> URL {
        try await withCheckedThrowingContinuation { continuation in
            let pending = OSAllocatedUnfairLock<CheckedContinuation<URL, any Error>?>(initialState: continuation)
            @Sendable func finish(_ result: Result<URL, any Error>) {
                pending.withLock { waiting in
                    defer { waiting = nil }
                    return waiting
                }?.resume(with: result)
            }
            let open = NSMutableDictionary(dictionary: [kNAUIOptionKey: kNAUIOptionNoUI, kNetFSNoUserPreferencesKey: true, kNetFSAllowLoopbackKey: true])
            // Soft: programs get an error instead of hanging should this app ever die.
            let mount = NSMutableDictionary(dictionary: [kNetFSSoftMountKey: true])
            var request: AsyncRequestID?
            let status = NetFSMountURLAsync(address as CFURL, nil, DiskServer.user as CFString, password as CFString, open, mount, &request, .global()) { status, _, points in
                if status == 0, let path = (points as? [String])?.first {
                    finish(.success(URL(fileURLWithPath: path, isDirectory: true)))
                } else {
                    finish(.failure(failure(status)))
                }
            }
            if status != 0 { return finish(.failure(failure(status))) }
            nonisolated(unsafe) let id = request
            DispatchQueue.global().asyncAfter(deadline: .now() + timeout) {
                guard pending.withLock({ $0 != nil }) else { return }
                NetFSMountURLCancel(id)
                finish(.failure(failure(ETIMEDOUT)))
            }
        }
    }

    private static func failure(_ status: Int32) -> StorageError {
        .localFile("macOS could not mount the disk: \(status > 0 ? String(cString: strerror(status)) : "error \(status)").")
    }

    /// Is it still there? The user can eject it in Finder.
    public var isMounted: Bool { Self.mounted().contains { $0.path == url.path } }

    /// - Returns: false when files on it are in use, unless `force`.
    public func unmount(force: Bool) async -> Bool {
        let path = url.path
        let isGone = await Task.detached { Darwin.unmount(path, force ? MNT_FORCE : 0) == 0 || errno == EINVAL || errno == ENOENT }.value
        if isGone { server.stop() }
        return isGone
    }

    /// The disk was ejected by someone else.
    public func stop() { server.stop() }

    /// Removes disks whose app is gone.
    public static func removeLeftovers() async {
        await Task.detached {
            for disk in mounted() where !isAnswering(disk.port) { Darwin.unmount(disk.path, MNT_FORCE) }
        }.value
    }

    private static func mounted() -> [(path: String, port: UInt16)] {
        var list: UnsafeMutablePointer<statfs>?
        // MNT_NOWAIT: asking the disks themselves could block.
        let count = getmntinfo_r_np(&list, MNT_NOWAIT)
        defer { free(list) }
        guard count > 0, let list else { return [] }
        return (0..<Int(count)).compactMap { index in
            func text<T>(_ value: T) -> String { withUnsafeBytes(of: value) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) } }
            guard let address = URLComponents(string: text(list[index].f_mntfromname)), let host = address.host,
                  host == "127.0.0.1" || host.hasSuffix(".localhost"), address.path.hasPrefix("/\(marker)/"),
                  let port = address.port.flatMap(UInt16.init(exactly:)) else { return nil }
            return (text(list[index].f_mntonname), port)
        }
    }

    private static func isAnswering(_ port: UInt16) -> Bool {
        let descriptor = socket(AF_INET, SOCK_STREAM, 0)
        guard descriptor >= 0 else { return true }
        defer { close(descriptor) }
        var address = sockaddr_in()
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = port.bigEndian
        address.sin_addr.s_addr = UInt32(0x7F00_0001).bigEndian
        return withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(descriptor, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) == 0 }
        }
    }
}
