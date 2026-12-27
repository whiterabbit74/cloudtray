import Foundation
import os

/// One SFTP session (protocol version 3, as every OpenSSH server speaks it) over the standard input and output of a
/// process. Many requests are under way at the same time; answers find their request by its number.
final class SFTPConnection: Sendable {
    private struct State {
        var nextID: UInt32 = 0
        var waiting: [UInt32: CheckedContinuation<SFTPReader, any Error>] = [:]
        var failure: StorageError?
    }

    private static let versionID = UInt32.max
    static let chunkSize = 32_768 // the most every server accepts
    private static let window = 64

    private let state = OSAllocatedUnfairLock(initialState: State())
    private let process: Process
    private let folder: PrivateFolder
    private let input: FileHandle
    private let writer = DispatchQueue(label: "cloudtray.sftp.write")
    private let extensions = OSAllocatedUnfairLock<Set<String>>(initialState: [])

    var isClosed: Bool { state.withLock { $0.failure != nil } }
    func supports(_ name: String) -> Bool { extensions.withLock { $0.contains(name) } }

    // MARK: Opening and closing

    /// - Parameter launch: prepares the process; it may keep files in the folder, which lives as long as the connection.
    static func open(_ launch: @Sendable (PrivateFolder) throws -> Process) async throws -> SFTPConnection {
        let folder = try PrivateFolder()
        let connection = try SFTPConnection(launch(folder), folder: folder)
        // Signing in may wait for a touch on a security key, but not forever.
        DispatchQueue.global().asyncAfter(deadline: .now() + 60) { [weak connection] in
            guard let connection, connection.state.withLock({ $0.waiting[versionID] != nil }) else { return }
            connection.close(StorageError(kind: .transport, message: "The server did not answer in time."))
        }
        do {
            var answer = try await connection.exchange(id: versionID, packet: SFTPWriter(type: 1).uint32(3))
            guard try answer.uint32() >= 3 else { throw StorageError.invalidResponse("The server speaks an unknown version of SFTP.") }
            var names = Set<String>()
            while !answer.isAtEnd {
                names.insert(try answer.string())
                _ = try answer.bytes()
            }
            connection.extensions.withLock { [names] in $0 = names }
            return connection
        } catch {
            connection.close()
            throw error
        }
    }

    private init(_ process: Process, folder: PrivateFolder) throws {
        let input = Pipe(), output = Pipe(), exited = DispatchSemaphore(value: 0)
        process.standardInput = input
        process.standardOutput = output
        process.standardError = try folder.errorLog()
        process.terminationHandler = { _ in exited.signal() }
        do {
            try process.run()
            try folder.allow(process)
        } catch {
            throw StorageError.localFile("Could not start the connection: \(error.localizedDescription)")
        }
        self.process = process
        self.folder = folder
        self.input = input.fileHandleForWriting
        _ = fcntl(self.input.fileDescriptor, F_SETNOSIGPIPE, 1)
        let source = output.fileHandleForReading
        let thread = Thread { [self] in
            while let packet = Self.readPacket(source.fileDescriptor) { receive(packet) }
            if exited.wait(timeout: .now() + 2) == .timedOut { process.terminate() }
            close(SSHServer.error(folder.errors()))
        }
        thread.name = "cloudtray.sftp.read"
        thread.start()
    }

    /// Ends the session; requests under way fail with `reason`.
    func close(_ reason: StorageError = StorageError(kind: .transport, message: "The connection to the server was closed.")) {
        let waiting = state.withLock { state in
            if state.failure == nil { state.failure = reason }
            defer { state.waiting = [:] }
            return state.waiting
        }
        for request in waiting.values { request.resume(throwing: reason) }
        if process.isRunning { process.terminate() }
    }

    // MARK: Packets

    private static func readPacket(_ descriptor: Int32) -> SFTPReader? {
        func read(_ count: Int) -> Data? {
            var data = Data(count: count)
            let isComplete = data.withUnsafeMutableBytes { buffer in
                var done = 0
                while done < count {
                    let result = Darwin.read(descriptor, buffer.baseAddress! + done, count - done)
                    if result < 0, errno == EINTR { continue }
                    guard result > 0 else { return false }
                    done += result
                }
                return true
            }
            return isComplete ? data : nil
        }
        // An absurd length means that something else is talking, such as a login script that prints text.
        guard var header = read(4).map(SFTPReader.init), let length = try? header.uint32(), (1...(1 << 20)).contains(length) else { return nil }
        return read(Int(length)).map(SFTPReader.init)
    }

    private func receive(_ packet: SFTPReader) {
        var answer = packet
        guard let type = try? answer.uint8() else { return }
        answer.type = type
        let id = type == 2 ? Self.versionID : (try? answer.uint32()) ?? 0
        if let request = state.withLock({ $0.waiting.removeValue(forKey: id) }) { return request.resume(returning: answer) }
        // The task that asked for this file has been cancelled.
        if type == 102, let handle = try? answer.bytes() { send(SFTPWriter(type: 4).uint32(newID()).bytes(handle)) }
    }

    private func newID() -> UInt32 {
        state.withLock { state in
            state.nextID = (state.nextID + 1) % Self.versionID
            return state.nextID
        }
    }

    private func send(_ packet: SFTPWriter) {
        writer.async { [self] in
            let isSent = packet.framed.withUnsafeBytes { buffer in
                var done = 0
                while done < buffer.count {
                    let result = Darwin.write(input.fileDescriptor, buffer.baseAddress! + done, buffer.count - done)
                    if result < 0, errno == EINTR { continue }
                    guard result > 0 else { return false }
                    done += result
                }
                return true
            }
            // The reading side notices the end as well and knows the reason; without it nobody would answer.
            if !isSent, process.isRunning { process.terminate() }
        }
    }

    private func exchange(id: UInt32, packet: SFTPWriter) async throws -> SFTPReader {
        guard !Task.isCancelled else { throw StorageError.cancelled }
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let failure = state.withLock { state in
                    if state.failure == nil { state.waiting[id] = continuation }
                    return state.failure
                }
                if let failure { return continuation.resume(throwing: failure) }
                send(packet)
            }
        } onCancel: {
            state.withLock { $0.waiting.removeValue(forKey: id) }?.resume(throwing: StorageError.cancelled)
        }
    }

    /// Sends a request; `subject` names the file in errors.
    private func request(_ type: UInt8, _ subject: String = "", _ body: (SFTPWriter) -> SFTPWriter) async throws -> SFTPReader {
        let id = newID()
        var answer = try await exchange(id: id, packet: body(SFTPWriter(type: type).uint32(id)))
        guard answer.type == 101 else { return answer }
        let status = try answer.uint32()
        let message = (try? answer.string()) ?? ""
        let name = subject.isEmpty ? "The file" : "“\(subject)”"
        switch status {
        case 0, 1:
            answer.isEndOfFile = status == 1
            return answer
        case 2: throw StorageError(kind: .service, code: "NoSuchKey", message: "\(name) does not exist.", statusCode: 404)
        case 3: throw StorageError(kind: .service, code: "AccessDenied", message: "The server does not allow this for \(name).", statusCode: 403)
        case 6, 7: throw StorageError(kind: .transport, message: "The server lost the connection.")
        case 8: throw StorageError(kind: .service, code: "NotSupported", message: "The server does not offer this operation.")
        default:
            let detail = message.isEmpty || message == "Failure" ? "" : ": \(message)"
            throw StorageError(kind: .service, code: Self.failure, message: "The server could not do this for \(name)\(detail).")
        }
    }

    /// The server gave no reason: a file in the way, a folder that is not empty, a full disk.
    static let failure = "Failure"

    // MARK: Requests

    func realPath(_ path: String) async throws -> String {
        var answer = try await request(16, path) { $0.string(path) }
        guard answer.type == 104, try answer.uint32() == 1 else { throw StorageError.invalidResponse("The server did not resolve “\(path)”.") }
        return try answer.string()
    }

    /// Nil when there is nothing at `path`.
    /// - Parameter followsLinks: describes the target of a link instead of the link.
    func attributes(_ path: String, followsLinks: Bool = true) async throws -> SFTPAttributes? {
        do {
            var answer = try await request(followsLinks ? 17 : 7, path) { $0.string(path) }
            return try answer.attributes()
        } catch let error as StorageError where error.isNotFound {
            return nil
        }
    }

    func attributes(handle: Data) async throws -> SFTPAttributes {
        var answer = try await request(8) { $0.bytes(handle) }
        return try answer.attributes()
    }

    /// Everything in a folder as it is there (links are not followed), in the server's order.
    func contents(_ path: String) async throws -> [(name: String, attributes: SFTPAttributes)] {
        let handle = try await self.handle(request(11, path) { $0.string(path) })
        var items: [(String, SFTPAttributes)] = []
        do {
            while true {
                var answer = try await request(12, path) { $0.bytes(handle) }
                guard answer.type == 104 else { break }
                for _ in 0..<(try answer.uint32()) {
                    let name = try answer.string()
                    let description = try answer.string()
                    var attributes = try answer.attributes()
                    if attributes.kind == nil { attributes.kind = SFTPAttributes.Kind(description: description) }
                    // A name is one component: anything else could lead a download out of its folder.
                    if name != ".", name != "..", !name.isEmpty, !name.contains("/") { items.append((name, attributes)) }
                }
            }
        } catch {
            await close(handle)
            throw error
        }
        await close(handle)
        return items
    }

    private func handle(_ answer: SFTPReader) throws -> Data {
        var answer = answer
        guard answer.type == 102 else { throw StorageError.invalidResponse("The server did not open the file.") }
        return try answer.bytes()
    }

    func openForReading(_ path: String) async throws -> Data { try await handle(request(3, path) { $0.string(path).uint32(1).uint32(0) }) }

    /// Creates a file that must not exist yet.
    func create(_ path: String) async throws -> Data {
        try await handle(request(3, path) { $0.string(path).uint32(0x02 | 0x08 | 0x20).uint32(0) })
    }

    /// Closes a file nobody waits for, even when the task is cancelled.
    func close(_ handle: Data) async { await Task { try? await finish(handle) }.value }

    /// Closes a written file; the server may report only now that it could not be stored.
    func finish(_ handle: Data) async throws { _ = try await request(4) { $0.bytes(handle) } }

    func setPermissions(_ permissions: UInt32, handle: Data) async throws {
        _ = try await request(10) { $0.bytes(handle).uint32(4).uint32(permissions) }
    }

    func remove(_ path: String) async throws { _ = try await request(13, path) { $0.string(path) } }
    func createFolder(_ path: String) async throws { _ = try await request(14, path) { $0.string(path).uint32(0) } }
    func removeFolder(_ path: String) async throws { _ = try await request(15, path) { $0.string(path) } }
    /// Fails when the destination exists.
    func rename(_ path: String, to destination: String) async throws { _ = try await request(18, path) { $0.string(path).string(destination) } }

    /// Puts a file in place of another one, at once where the server can do that.
    func replace(_ destination: String, with path: String) async throws {
        if supports("posix-rename@openssh.com") {
            _ = try await request(200, destination) { $0.string("posix-rename@openssh.com").string(path).string(destination) }
        } else {
            do { try await remove(destination) } catch let error as StorageError where error.isNotFound {}
            try await rename(path, to: destination)
        }
    }

    /// Space on the volume `path` is on, as `df` counts it.
    func usage(_ path: String) async throws -> StorageUsage? {
        guard supports("statvfs@openssh.com") else { return nil }
        var answer = try await request(200, path) { $0.string("statvfs@openssh.com").string(path) }
        guard answer.type == 201 else { return nil }
        _ = try answer.uint64()
        let block = try answer.uint64(), total = try answer.uint64(), free = try answer.uint64(), available = try answer.uint64()
        guard block > 0, total > 0, free <= total, available <= total, let bytes = Int64(exactly: total.multipliedReportingOverflow(by: block).partialValue),
              bytes / Int64(block) == total else { return nil }
        let used = Int64((total - free) * block)
        // Blocks kept for the administrator are neither used nor free to the user.
        return StorageUsage(used: used, total: used + Int64(available * block))
    }

    // MARK: Content

    /// Does the same for `count` items, many of them at a time, which makes up for the way there and back.
    static func concurrently(_ count: Int, _ body: @escaping @Sendable (_ index: Int) async throws -> Void) async throws {
        try await withThrowingTaskGroup(of: Void.self) { group in
            for index in 0..<count {
                if index >= window { try await group.next() }
                group.addTask { try await body(index) }
            }
            try await group.waitForAll()
        }
    }

    /// Splits `length` bytes into chunks.
    static func forEachChunk(of length: Int64, _ body: @escaping @Sendable (_ offset: Int64, _ count: Int) async throws -> Void) async throws {
        let size = Int64(chunkSize)
        try await concurrently(Int((length + size - 1) / size)) { index in
            let offset = Int64(index) * size
            try await body(offset, Int(min(size, length - offset)))
        }
    }

    /// Exactly `count` bytes; fewer means that the file has become shorter.
    func read(_ handle: Data, offset: Int64, count: Int) async throws -> Data {
        var data = Data()
        while data.count < count {
            let position = UInt64(offset) + UInt64(data.count), missing = UInt32(count - data.count)
            var answer = try await request(5) { $0.bytes(handle).uint64(position).uint32(missing) }
            guard answer.type == 103 else { throw StorageError.invalidResponse("The file became shorter while it was read.") }
            let part = try answer.bytes()
            guard !part.isEmpty, part.count <= Int(missing) else { throw StorageError.invalidResponse("The server sent an unexpected amount of data.") }
            data.append(part)
        }
        return data
    }

    func write(_ data: Data, to handle: Data, offset: Int64) async throws {
        do {
            _ = try await request(6) { $0.bytes(handle).uint64(UInt64(offset)).bytes(data) }
        } catch let error as StorageError where error.code == Self.failure {
            throw StorageError(kind: .service, code: Self.failure, message: "The server could not write the file. Its disk may be full.")
        }
    }

    /// Copies a whole file on the server. False when the server cannot do that by itself.
    func copy(_ source: Data, to destination: Data) async throws -> Bool {
        guard supports("copy-data") else { return false }
        _ = try await request(200) { $0.string("copy-data").bytes(source).uint64(0).uint64(0).bytes(destination).uint64(0) }
        return true
    }
}

struct SFTPAttributes: Sendable, Hashable {
    enum Kind: Sendable {
        case file, folder, link
        /// Devices, pipes and sockets.
        case other

        init(permissions: UInt32) {
            self = switch permissions & 0o170000 {
            case 0o100000: .file
            case 0o040000: .folder
            case 0o120000: .link
            default: .other
            }
        }

        /// From a line like that of `ls -l`.
        init?(description: String) {
            switch description.first {
            case "-": self = .file
            case "d": self = .folder
            case "l": self = .link
            default: return nil
            }
        }
    }

    var kind: Kind?
    var size: Int64 = 0
    var permissions: UInt32?
    var modified: Date?

    /// Changes whenever the content does, as far as the server tells.
    var eTag: String { "\"\(size)-\(Int64(modified?.timeIntervalSince1970 ?? 0))\"" }
}

struct SFTPWriter: Sendable {
    private var data: Data

    init(type: UInt8) { data = Data([type]) }

    private func appending(_ bytes: some Sequence<UInt8>) -> SFTPWriter {
        var copy = self
        copy.data.append(contentsOf: bytes)
        return copy
    }

    private static func bigEndian(_ value: some FixedWidthInteger) -> Data { withUnsafeBytes(of: value.bigEndian) { Data($0) } }

    func uint32(_ value: UInt32) -> SFTPWriter { appending(Self.bigEndian(value)) }
    func uint64(_ value: UInt64) -> SFTPWriter { appending(Self.bigEndian(value)) }
    func bytes(_ value: Data) -> SFTPWriter { uint32(UInt32(value.count)).appending(value) }
    func string(_ value: String) -> SFTPWriter { bytes(Data(value.utf8)) }

    /// The packet with its length in front.
    var framed: Data { Self.bigEndian(UInt32(data.count)) + data }
}

/// Takes a packet apart. Lengths come from the server, so every one is checked.
struct SFTPReader: Sendable {
    var type: UInt8 = 0
    var isEndOfFile = false
    private let data: Data
    private var position = 0

    init(_ data: Data) { self.data = data }

    var isAtEnd: Bool { position >= data.count }

    private mutating func take(_ count: Int) throws -> Data {
        guard count >= 0, count <= data.count - position else { throw StorageError.invalidResponse("The server sent an incomplete answer.") }
        defer { position += count }
        return data.subdata(in: position..<position + count)
    }

    mutating func uint8() throws -> UInt8 { try take(1)[0] }
    mutating func uint32() throws -> UInt32 { try take(4).reduce(0) { $0 << 8 | UInt32($1) } }
    mutating func uint64() throws -> UInt64 { try take(8).reduce(0) { $0 << 8 | UInt64($1) } }
    mutating func bytes() throws -> Data { try take(Int(try uint32())) }
    mutating func string() throws -> String { String(decoding: try bytes(), as: UTF8.self) }

    mutating func attributes() throws -> SFTPAttributes {
        let flags = try uint32()
        var attributes = SFTPAttributes()
        if flags & 1 != 0 { attributes.size = Int64(clamping: try uint64()) }
        if flags & 2 != 0 { _ = try uint64() }
        if flags & 4 != 0 {
            let permissions = try uint32()
            attributes.permissions = permissions
            attributes.kind = .init(permissions: permissions)
        }
        if flags & 8 != 0 {
            _ = try uint32()
            attributes.modified = Date(timeIntervalSince1970: TimeInterval(try uint32()))
        }
        if flags & 0x8000_0000 != 0 {
            for _ in 0..<(try uint32()) {
                _ = try bytes()
                _ = try bytes()
            }
        }
        return attributes
    }
}
