import Foundation
import StorageKit

/// The user's own servers.
extension ProviderDescriptor {
    static let sftp: ProviderDescriptor = {
        var descriptor = ProviderDescriptor(displayName: "SFTP", symbolName: "server.rack", signIn: .server) { account, credentials, _ in
            guard let server = account.sshServer(secret: credentials.secretAccessKey) else {
                throw StorageAccount.ConfigurationError(messages: account.validationErrors)
            }
            return SFTPStorage(server: server, folder: account.server.folder)
        }
        descriptor.reportsUsage = true
        return descriptor
    }()
}
