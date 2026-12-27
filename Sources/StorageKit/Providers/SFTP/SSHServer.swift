import CryptoKit
import Foundation

/// How to reach a server and sign in to it. The connection itself is made by the system's `ssh`, so the user's
/// `~/.ssh/config`, agent and jump hosts work as in the terminal.
public struct SSHServer: Sendable, Hashable {
    public enum Authentication: Sendable, Hashable {
        case password
        /// A key file, or whatever the agent and `~/.ssh` offer when nil.
        case key(file: String?)
    }

    public var host: String
    public var port: Int?
    /// Empty: as configured for `ssh`.
    public var user: String
    public var authentication: Authentication
    /// The password, or the passphrase of the key.
    public var secret: String
    /// `known_hosts` lines the user has confirmed, in addition to `~/.ssh/known_hosts`.
    public var hostKeys: [String]

    /// - Parameter address: `host`, `host:port` or `sftp://host:port`; IPv6 addresses with a port in brackets.
    /// - Returns: nil when the address cannot be used.
    public init?(address: String, user: String = "", authentication: Authentication, secret: String = "", hostKeys: [String] = []) {
        guard let (host, port) = Self.parse(address), !user.contains(where: \.isWhitespace), !user.hasPrefix("-") else { return nil }
        self.host = host
        self.port = port
        self.user = user
        self.authentication = authentication
        self.secret = secret
        self.hostKeys = hostKeys
    }

    public static func parse(_ address: String) -> (host: String, port: Int?)? {
        var text = Substring(address.trimmingCharacters(in: .whitespacesAndNewlines))
        for scheme in ["sftp://", "ssh://"] where text.lowercased().hasPrefix(scheme) { text = text.dropFirst(scheme.count) }
        while text.hasSuffix("/") { text = text.dropLast() }
        var port: Int?
        func setPort(_ value: Substring) -> Bool {
            guard value.allSatisfy(\.isASCII), let number = UInt16(value), number > 0 else { return false }
            port = Int(number)
            return true
        }
        if text.hasPrefix("[") {
            guard let end = text.firstIndex(of: "]") else { return nil }
            let rest = text[text.index(after: end)...]
            guard rest.isEmpty || (rest.hasPrefix(":") && setPort(rest.dropFirst())) else { return nil }
            text = text[text.index(after: text.startIndex)..<end]
        } else if let colon = text.firstIndex(of: ":"), colon == text.lastIndex(of: ":") {
            guard setPort(text[text.index(after: colon)...]) else { return nil }
            text = text[..<colon]
        }
        // The host becomes an argument of `ssh`: nothing that could be read as an option or a second word.
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: ".-_:%"))
        guard !text.isEmpty, !text.hasPrefix("-"), text.unicodeScalars.allSatisfy(allowed.contains) else { return nil }
        return (String(text), port)
    }

    // MARK: Running ssh

    private var destination: [String] {
        var arguments: [String] = []
        if let port { arguments += ["-p", String(port)] }
        if !user.isEmpty { arguments += ["-l", user] }
        return arguments + ["-s", "--", host, "sftp"]
    }

    private static func options(_ options: [String]) -> [String] {
        // Given on the command line, so they win over the user's configuration.
        (["ForwardAgent=no", "ClearAllForwardings=yes", "PermitLocalCommand=no", "RemoteCommand=none", "RequestTTY=no", "ControlMaster=no",
          "ControlPath=none", "LogLevel=INFO", "ConnectTimeout=15"] + options).flatMap { ["-o", $0] }
    }

    /// A process that speaks SFTP on its standard input and output, and the folder it needs while it runs.
    func launch(_ folder: PrivateFolder, configuration: [String] = []) throws -> Process {
        let knownHosts = folder.url.appendingPathComponent("known_hosts")
        try Data((hostKeys.joined(separator: "\n") + "\n").utf8).write(to: knownHosts)
        var options = ["StrictHostKeyChecking=yes", "UserKnownHostsFile=\"\(knownHosts.path)\" \"~/.ssh/known_hosts\"", "UpdateHostKeys=no",
                       "ServerAliveInterval=15", "ServerAliveCountMax=3", "NumberOfPasswordPrompts=1", "BatchMode=\(secret.isEmpty ? "yes" : "no")"]
        switch authentication {
        case .password:
            options += ["PreferredAuthentications=password,keyboard-interactive", "PubkeyAuthentication=no"]
        case let .key(file):
            // The passphrase opens the key on this Mac and is never offered to the server as a password.
            options.append("PreferredAuthentications=publickey")
            if let file { options += ["IdentityFile=\"\(file)\"", "IdentitiesOnly=yes"] }
        }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/ssh")
        process.arguments = configuration + Self.options(options) + destination
        process.environment = try environment(secretIn: folder)
        return process
    }

    private func environment(secretIn folder: PrivateFolder) throws -> [String: String] {
        var environment = ProcessInfo.processInfo.environment
        environment["LC_ALL"] = "C"
        guard !secret.isEmpty else { return environment }
        environment["SSH_ASKPASS"] = try folder.provide(secret: secret).path
        environment["SSH_ASKPASS_REQUIRE"] = "force"
        return environment
    }

    // MARK: The server's identity

    /// Asks the server for its key without signing in. Nothing is trusted yet: show `HostKey.fingerprint` to the user.
    public func fetchHostKeys() async throws -> [HostKey] { try await fetchHostKeys(configuration: []) }

    func fetchHostKeys(configuration: [String]) async throws -> [HostKey] {
        let folder = try PrivateFolder()
        let file = folder.url.appendingPathComponent("known_hosts")
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/ssh")
        process.arguments = configuration + Self.options([
            "StrictHostKeyChecking=accept-new", "UserKnownHostsFile=\"\(file.path)\"", "GlobalKnownHostsFile=/dev/null", "HashKnownHosts=no",
            "UpdateHostKeys=no", "PreferredAuthentications=none", "BatchMode=yes"]) + destination
        process.environment = ProcessInfo.processInfo.environment.merging(["LC_ALL": "C"]) { $1 }
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        process.standardError = try folder.errorLog()
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
            process.terminationHandler = { _ in continuation.resume() }
            do { try process.run() } catch {
                process.terminationHandler = nil
                continuation.resume(throwing: error)
            }
        }
        let keys = ((try? String(contentsOf: file, encoding: .utf8)) ?? "").split(separator: "\n").compactMap { HostKey(line: String($0)) }
        guard !keys.isEmpty else { throw Self.error(folder.errors()) }
        return keys
    }

    public struct HostKey: Sendable, Hashable {
        /// The line for `known_hosts`.
        public let line: String
        public let type: String
        /// As `ssh` and `ssh-keygen -l` show it.
        public let fingerprint: String

        public init?(line: String) {
            let fields = line.split(separator: " ")
            guard fields.count >= 3, let key = Data(base64Encoded: String(fields[2])) else { return nil }
            self.line = line
            type = fields[1].replacingOccurrences(of: "ssh-", with: "").uppercased()
            fingerprint = "SHA256:" + Data(SHA256.hash(data: key)).base64EncodedString().replacingOccurrences(of: "=", with: "")
        }
    }

    /// Explains why `ssh` ended.
    static func error(_ output: String) -> StorageError {
        func says(_ text: String) -> Bool { output.localizedCaseInsensitiveContains(text) }
        if says("REMOTE HOST IDENTIFICATION HAS CHANGED") {
            return StorageError(kind: .invalidRequest, code: hostKeyChanged, message: "The server's key is not the one you trusted. Either the server was set up "
                + "anew, or someone is intercepting the connection. Nothing was sent.")
        }
        if says("Host key verification failed") {
            return StorageError(kind: .invalidRequest, code: unknownHostKey,
                                message: "The server's identity is not confirmed yet. Edit the storage, press Test and compare the fingerprint.")
        }
        if says("Permission denied") || says("Too many authentication failures") {
            return StorageError(kind: .service, code: "AccessDenied", message: "The server refused the sign-in. Check the user name and the password or key.")
        }
        if says("subsystem request failed") {
            return StorageError(kind: .service, code: "NotSupported", message: "The server does not offer SFTP.")
        }
        let last = output.split(separator: "\n").last { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
        return StorageError(kind: .transport, message: last.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) } ?? "The connection to the server was lost.")
    }

    public static let unknownHostKey = "UnknownHostKey"
    public static let hostKeyChanged = "HostKeyChanged"
}

/// A folder only this user can open, removed with the object.
final class PrivateFolder: Sendable {
    let url: URL

    init() throws {
        url = FileManager.default.temporaryDirectory.appendingPathComponent("cloudtray-ssh-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    }

    deinit { try? FileManager.default.removeItem(at: url) }

    /// Hands a secret to the `ssh` started next without writing it to disk, to arguments or to the environment: a script
    /// that `ssh` asks for the password reads it from a pipe. Only that very process gets it (see `allow`), because a jump
    /// host is reached by another `ssh` which inherits the script.
    func provide(secret: String) throws -> URL {
        let pipe = url.appendingPathComponent("secret").path
        guard mkfifo(pipe, 0o600) == 0 else { throw StorageError.localFile("Could not prepare the sign-in.") }
        let descriptor = open(pipe, O_RDWR | O_NONBLOCK | O_CLOEXEC)
        let line = Data((secret + "\n").utf8)
        guard descriptor >= 0, line.withUnsafeBytes({ write(descriptor, $0.baseAddress, $0.count) }) == line.count else {
            throw StorageError.localFile("Could not prepare the sign-in.")
        }
        // Whatever was not read is gone when the last descriptor closes.
        DispatchQueue.global().asyncAfter(deadline: .now() + 60) { close(descriptor) }
        let script = url.appendingPathComponent("askpass")
        try Data("""
        #!/bin/bash
        d="${0%/*}"
        for _ in {1..50}; do [ -s "$d/pid" ] && break; sleep 0.1; done
        [ "$(cat "$d/pid")" = "$PPID" ] || exit 1
        IFS= read -r -t 5 secret < "$d/secret" && printf '%s\\n' "$secret"
        """.utf8).write(to: script)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: script.path)
        return script
    }

    /// Names the process that may read the secret.
    func allow(_ process: Process) throws {
        try Data(String(process.processIdentifier).utf8).write(to: url.appendingPathComponent("pid"), options: .atomic)
    }

    func errorLog() throws -> FileHandle {
        let file = url.appendingPathComponent("errors")
        FileManager.default.createFile(atPath: file.path, contents: nil)
        return try FileHandle(forWritingTo: file)
    }

    func errors() -> String {
        let data = (try? Data(contentsOf: url.appendingPathComponent("errors"))) ?? Data()
        return String(decoding: data.suffix(16_384), as: UTF8.self)
    }
}
