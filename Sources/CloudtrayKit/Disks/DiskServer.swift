import Foundation
import Network
import StorageKit

/// A request from the Mac's file system.
struct DiskRequest: Sendable {
    enum Body: Sendable {
        case data(Data)
        /// The content of a PUT, spooled to disk.
        case file(URL)
    }

    var method: String
    /// Percent-decoded names from the disk's root down.
    var path: [String]
    /// Where a MOVE goes to.
    var destination: [String]?
    /// Lower-cased names.
    var headers: [String: String]
    var body = Body.data(Data())
}

struct DiskResponse: Sendable {
    enum Body: Sendable {
        case data(Data)
        /// The beginning and a way to load the rest, up to `total` bytes.
        case content(first: Data, total: Int64, load: @Sendable (_ offset: Int64, _ length: Int64) async throws -> Data)
    }

    var status: Int
    var headers: [(String, String)] = []
    var body = Body.data(Data())

    static func xml(_ status: Int, _ text: String, headers: [(String, String)] = []) -> DiskResponse {
        DiskResponse(status: status, headers: headers + [("Content-Type", "application/xml; charset=utf-8")],
                     body: .data(Data(("<?xml version=\"1.0\" encoding=\"utf-8\"?>" + text).utf8)))
    }
}

/// The HTTP side of a disk: listens on the loopback interface only and answers nobody without the password, which is made
/// up for every mount and known to this process and the system's file system alone.
public final class DiskServer: Sendable {
    public static let user = "cloudtray"
    public let password = UUID().uuidString + UUID().uuidString
    private let volume: DiskVolume
    /// Names in front of every path.
    private let base: [String]
    private let listener: NWListener
    private let queue = DispatchQueue(label: "cloudtray.disk")

    /// - Parameter base: where the disk's root is on this server; the last name becomes the name of the disk.
    public init(volume: DiskVolume, base: [String]) throws {
        self.volume = volume
        self.base = base
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: .any)
        listener = try NWListener(using: parameters)
    }

    /// - Returns: the port.
    public func start() async throws -> UInt16 {
        let (volume, base, queue) = (volume, base, queue)
        let authorization = "Basic " + Data("\(Self.user):\(password)".utf8).base64EncodedString()
        listener.newConnectionHandler = { connection in
            connection.start(queue: queue)
            Task {
                await DiskConnection(connection: connection, volume: volume, base: base, authorization: authorization).run()
                connection.cancel()
            }
        }
        let states = AsyncThrowingStream<UInt16, any Error> { continuation in
            listener.stateUpdateHandler = { [weak listener] state in
                switch state {
                case .ready:
                    if let port = listener?.port?.rawValue { continuation.yield(port) }
                    continuation.finish()
                case let .failed(error): continuation.finish(throwing: error)
                case .cancelled: continuation.finish()
                default: break
                }
            }
        }
        listener.start(queue: queue)
        for try await port in states { return port }
        throw StorageError.localFile("The disk could not be started.")
    }

    public func stop() { listener.cancel() }

    /// `/a%20b/c` or a full address → [`a b`, `c`]; nil when it is malformed or climbs up.
    static func path(_ target: String) -> [String]? {
        var target = Substring(target)
        if let scheme = target.range(of: "://") {
            target = target[scheme.upperBound...]
            target = target.firstIndex(of: "/").map { target[$0...] } ?? "/"
        }
        var names: [String] = []
        for part in target.prefix(while: { $0 != "?" }).split(separator: "/") {
            guard let name = String(part).removingPercentEncoding, !name.contains("/"), !name.contains("\0"), name != ".", name != ".." else { return nil }
            names.append(name)
        }
        return names
    }
}

/// One connection: requests are answered one after the other until either side closes it.
private final class DiskConnection {
    private struct Closed: Error {}
    private struct Refused: Error { var status: Int }

    private static let maximumHeadBytes = 64 << 10
    private static let maximumDataBytes = 1 << 20
    private let connection: NWConnection
    private let volume: DiskVolume
    private let base: [String]
    private let authorization: String
    private var buffer = Data()

    init(connection: NWConnection, volume: DiskVolume, base: [String], authorization: String) {
        self.connection = connection
        self.volume = volume
        self.base = base
        self.authorization = authorization
    }

    func run() async {
        do {
            while let request = try await readHead() {
                guard Self.isEqual(request.headers["authorization"] ?? "", authorization) else {
                    // The body, if any, is not read, so the connection cannot be used any further.
                    try await send(DiskResponse(status: 401, headers: [("WWW-Authenticate", "Basic realm=\"Cloudtray\"")]), to: request, closes: Self.hasBody(request))
                    if Self.hasBody(request) { return }
                    continue
                }
                try await answer(request)
                if request.headers["connection"]?.lowercased() == "close" { return }
            }
        } catch let refusal as Refused {
            try? await send(DiskResponse(status: refusal.status), to: nil, closes: true)
        } catch {
            // The connection is gone, or the content could not be delivered in full: closing it is what tells the reader.
        }
    }

    /// The path below the disk's root; nil when it is somewhere else.
    private func inside(_ path: [String]) -> [String]? { path.starts(with: base) ? Array(path.dropFirst(base.count)) : nil }

    private func answer(_ head: DiskRequest) async throws {
        guard let path = inside(head.path) else { throw Refused(status: 404) }
        var request = head
        request.path = path
        request.destination = head.headers["destination"].flatMap { DiskServer.path($0) }.flatMap(inside)
        var spool: URL?
        defer { if let spool { try? FileManager.default.removeItem(at: spool) } }
        if head.method == "PUT" {
            let file = volume.folder.appendingPathComponent(UUID().uuidString)
            spool = file
            guard FileManager.default.createFile(atPath: file.path, contents: nil, attributes: [.posixPermissions: 0o600]) else { throw Refused(status: 507) }
            let handle = try FileHandle(forWritingTo: file)
            defer { try? handle.close() }
            try await readBody(of: head) { part in
                do { try handle.write(contentsOf: part) } catch { throw Refused(status: 507) }
            }
            request.body = .file(file)
        } else {
            var data = Data()
            try await readBody(of: head) { part in
                data.append(part)
                guard data.count <= Self.maximumDataBytes else { throw Refused(status: 413) }
            }
            request.body = .data(data)
        }
        try await send(await volume.respond(to: request, base: base), to: request)
    }

    private static func hasBody(_ request: DiskRequest) -> Bool {
        request.headers["transfer-encoding"] != nil || (request.headers["content-length"] ?? "0") != "0"
    }

    /// Takes the same time wherever the texts differ.
    private static func isEqual(_ lhs: String, _ rhs: String) -> Bool {
        let (left, right) = (Array(lhs.utf8), Array(rhs.utf8))
        guard left.count == right.count else { return false }
        return zip(left, right).reduce(0) { $0 | ($1.0 ^ $1.1) } == 0
    }

    // MARK: Reading

    private func receive() async throws {
        let connection = connection
        let data: Data? = try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                connection.receive(minimumIncompleteLength: 1, maximumLength: 1 << 20) { data, _, _, error in
                    if let error { continuation.resume(throwing: error) } else { continuation.resume(returning: data) }
                }
            }
        } onCancel: { connection.cancel() }
        guard let data, !data.isEmpty else { throw Closed() }
        buffer.append(data)
    }

    private func take(_ count: Int) -> Data {
        let part = Data(buffer.prefix(count))
        buffer = Data(buffer.dropFirst(count))
        return part
    }

    /// One line without its end.
    private func readLine() async throws -> String {
        while true {
            if let end = buffer.range(of: Data("\r\n".utf8)) {
                let line = take(end.lowerBound - buffer.startIndex)
                _ = take(2)
                return String(decoding: line, as: UTF8.self)
            }
            guard buffer.count <= Self.maximumHeadBytes else { throw Refused(status: 431) }
            try await receive()
        }
    }

    private func readHead() async throws -> DiskRequest? {
        while buffer.isEmpty {
            do { try await receive() } catch { return nil }
        }
        let line = try await readLine().split(separator: " ", omittingEmptySubsequences: false)
        guard line.count == 3, line[2].hasPrefix("HTTP/1.") else { throw Refused(status: 400) }
        var headers: [String: String] = [:]
        var size = 0
        while case let header = try await readLine(), !header.isEmpty {
            size += header.utf8.count
            guard size <= Self.maximumHeadBytes, let colon = header.firstIndex(of: ":") else { throw Refused(status: 400) }
            headers[header[..<colon].lowercased()] = header[header.index(after: colon)...].trimmingCharacters(in: .whitespaces)
        }
        guard let path = DiskServer.path(String(line[1])) else { throw Refused(status: 400) }
        return DiskRequest(method: String(line[0]), path: path, headers: headers)
    }

    private func readBody(of request: DiskRequest, _ consume: (Data) throws -> Void) async throws {
        if request.headers["expect"]?.lowercased() == "100-continue" { try await write(Data("HTTP/1.1 100 Continue\r\n\r\n".utf8)) }
        func read(_ count: Int64) async throws {
            var left = count
            while left > 0 {
                if buffer.isEmpty { try await receive() }
                let part = take(Int(min(left, Int64(buffer.count))))
                left -= Int64(part.count)
                try consume(part)
            }
        }
        if request.headers["transfer-encoding"]?.lowercased() == "chunked" {
            while true {
                let size = try await readLine().prefix(while: { $0 != ";" }).trimmingCharacters(in: .whitespaces)
                guard let count = Int64(size, radix: 16), count >= 0 else { throw Refused(status: 400) }
                if count == 0 { break }
                try await read(count)
                guard try await readLine().isEmpty else { throw Refused(status: 400) }
            }
            while try await !readLine().isEmpty {}
        } else if let length = request.headers["content-length"] {
            guard let count = Int64(length), count >= 0 else { throw Refused(status: 400) }
            try await read(count)
        }
    }

    // MARK: Writing

    private func write(_ data: Data) async throws {
        let connection = connection
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
                connection.send(content: data, completion: .contentProcessed { error in
                    if let error { continuation.resume(throwing: error) } else { continuation.resume() }
                })
            }
        } onCancel: { connection.cancel() }
    }

    private func send(_ response: DiskResponse, to request: DiskRequest?, closes: Bool = false) async throws {
        let length: Int64 = switch response.body {
        case let .data(data): Int64(data.count)
        case let .content(_, total, _): total
        }
        var head = "HTTP/1.1 \(response.status) \(HTTPURLResponse.localizedString(forStatusCode: response.status).capitalized)\r\n"
        for (name, value) in response.headers { head += "\(name): \(value)\r\n" }
        if response.status != 204, response.status != 304 { head += "Content-Length: \(length)\r\n" }
        if closes { head += "Connection: close\r\n" }
        var data = Data((head + "\r\n").utf8)
        guard request?.method != "HEAD" else { return try await write(data) }
        switch response.body {
        case let .data(body): try await write(data + body)
        case let .content(first, total, load):
            data += first
            var offset = Int64(first.count)
            // The next part is on its way while this one is being delivered.
            while true {
                let next = min(total - offset, DiskVolume.partSize)
                guard next > 0 else { return try await write(data) }
                let start = offset
                async let upcoming = load(start, next)
                try await write(data)
                data = try await upcoming
                guard Int64(data.count) == next else { throw Closed() }
                offset += next
            }
        }
    }
}
