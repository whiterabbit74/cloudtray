import Foundation
import StorageKit

/// Cloud drives: signed in to in the browser, with real folders and a trash.
extension ProviderDescriptor {
    static let googleDrive = drive("Google Drive", symbolName: "triangle", GoogleDriveStorage.signIn) { client, tokens, save in
        GoogleDriveStorage(client: client, tokens: tokens, transport: URLSessionTransport(), onNewRefreshToken: save)
    }

    static let yandexDisk = drive("Yandex.Disk", symbolName: "externaldrive.badge.icloud", YandexDiskStorage.signIn) { client, tokens, save in
        YandexDiskStorage(client: client, tokens: tokens, transport: URLSessionTransport(), onNewRefreshToken: save)
    }
}
