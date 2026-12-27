import AppKit
import CloudtrayKit
import StorageKit
import SwiftUI
import UniformTypeIdentifiers

/// What is being dropped: files from Finder, or files and folders of a storage.
enum DropContent {
    case files([URL])
    case items(DragItems)

    /// Marks our own drags; the items stay in the process.
    static let itemsType = UTType(exportedAs: "com.rabbitmade.cloudtray.items")
    static let pasteboardTypes: [NSPasteboard.PasteboardType] = [.init(itemsType.identifier), .fileURL]
    /// What is being dragged out of one of our lists right now.
    @MainActor static var dragged: DragItems?

    @MainActor
    init?(_ pasteboard: NSPasteboard) {
        if pasteboard.availableType(from: [Self.pasteboardTypes[0]]) != nil {
            // Without the items it is a drag from another copy of the app.
            guard let items = Self.dragged else { return nil }
            self = .items(items)
        } else {
            let urls = pasteboard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL] ?? []
            guard !urls.isEmpty else { return nil }
            self = .files(urls)
        }
    }
}

extension NSDraggingInfo {
    /// ⌥ is held: the system then leaves only the copy operation.
    var wantsCopy: Bool { draggingSourceOperationMask == .copy }
}

// MARK: Dropping

extension WindowSession {
    /// The folder a drop on `place` goes to. Dropping on a storage means the root of its only bucket or drive, or its
    /// default bucket; one with several has to be opened first.
    private func dropFolder(_ place: StoragePlace) -> (bucket: String, prefix: String)? {
        switch place {
        case .home: return nil
        case let .folder(_, bucket, prefix): return (bucket, prefix)
        case let .storage(id):
            guard let workspace = workspaces[id] else { return nil }
            return (workspace.onlyBucket ?? (workspace.account.defaultBucket.isEmpty ? nil : workspace.account.defaultBucket)).map { ($0, "") }
        }
    }

    func dropAction(_ content: DropContent, on place: StoragePlace, copies: Bool) -> DragItems.Action? {
        guard let id = place.accountID, account(id: id)?.isReadOnly == false, workspaces[id]?.isReadOnly != true,
              let folder = dropFolder(place) else { return nil }
        switch content {
        case .files: return .copy
        case let .items(items):
            return items.action(onto: id, bucket: folder.bucket, prefix: folder.prefix, copies: copies,
                                sourceIsReadOnly: account(id: items.accountID)?.isReadOnly == true)
        }
    }

    func drop(_ content: DropContent, on place: StoragePlace, copies: Bool) {
        guard let action = dropAction(content, on: place, copies: copies), let id = place.accountID, let folder = dropFolder(place),
              let workspace = workspaces[id] else { return }
        switch content {
        case let .files(urls): workspace.upload(urls, bucket: folder.bucket, prefix: folder.prefix)
        case let .items(items) where items.accountID == id:
            workspace.transfer(items.rows, from: items.bucket, to: folder.bucket, prefix: folder.prefix, move: action == .move)
        case let .items(items):
            // Dragged from a window that has the other storage open, maybe not this one.
            guard let account = account(id: items.accountID) else { return }
            Task {
                guard let source = await connect(account) else { return showToast(connectErrors[account.id] ?? "Not connected", isError: true) }
                workspace.receive(items, from: source, bucket: folder.bucket, prefix: folder.prefix)
            }
        }
    }
}

extension View {
    /// Accepts drops into a storage or folder. `onHover` runs when a drag rests on the view, to open a branch on the way.
    func dropTarget(_ place: StoragePlace, in session: WindowSession, onHover: (() -> Void)? = nil) -> some View {
        modifier(DropTarget(place: place, session: session, onHover: onHover))
    }
}

private struct DropTarget: ViewModifier {
    let place: StoragePlace
    let session: WindowSession
    let onHover: (() -> Void)?
    @State private var isTargeted = false
    @State private var hover: Task<Void, Never>?

    func body(content: Content) -> some View {
        content
            .overlay {
                if isTargeted { RoundedRectangle(cornerRadius: 6).strokeBorder(Theme.accent, lineWidth: 2).allowsHitTesting(false) }
            }
            .onDrop(of: [DropContent.itemsType, .fileURL], delegate: Delegate(target: self))
    }

    private struct Delegate: DropDelegate {
        let target: DropTarget

        private var content: DropContent? { DropContent(NSPasteboard(name: .drag)) }
        private var copies: Bool { NSEvent.modifierFlags.contains(.option) }
        private var action: DragItems.Action? { content.flatMap { target.session.dropAction($0, on: target.place, copies: copies) } }

        func dropEntered(info: DropInfo) {
            target.isTargeted = action != nil
            guard let onHover = target.onHover else { return }
            target.hover = Task {
                try? await Task.sleep(for: .milliseconds(700))
                if !Task.isCancelled { onHover() }
            }
        }

        func dropUpdated(info: DropInfo) -> DropProposal? {
            switch action {
            case .copy: DropProposal(operation: .copy)
            case .move: DropProposal(operation: .move)
            case nil: DropProposal(operation: .forbidden)
            }
        }

        func dropExited(info: DropInfo) {
            target.isTargeted = false
            target.hover?.cancel()
        }

        func performDrop(info: DropInfo) -> Bool {
            dropExited(info: info)
            guard let content, action != nil else { return false }
            target.session.drop(content, on: target.place, copies: copies)
            return true
        }
    }
}

// MARK: Dragging

extension ObjectTableActions {
    /// Lets a list drag its rows out and take drops into `folder` and the folders in it.
    @MainActor
    mutating func enableDragAndDrop(session: WindowSession, workspace: WorkspaceModel, bucket: String, folder: String) {
        let id = workspace.account.id
        dropOperation = { content, row, copies in
            switch session.dropAction(content, on: .folder(id, bucket: bucket, prefix: row ?? folder), copies: copies) {
            case .copy: .copy
            case .move: .move
            case nil: []
            }
        }
        drop = { content, row, copies in session.drop(content, on: .folder(id, bucket: bucket, prefix: row ?? folder), copies: copies) }
        dragWriter = { row in row.version?.isDeleteMarker == true ? nil : ItemProvider(row: row, bucket: bucket, workspace: workspace) }
        dragBegan = { rows in DropContent.dragged = DragItems(accountID: id, bucket: bucket, rows: rows) }
    }
}

/// A dragged file or folder: our own type for drops inside the app, and a promise for Finder and other apps, which is
/// downloaded to where it was dropped.
private final class ItemProvider: NSFilePromiseProvider {
    private var promise: ItemPromise? // `delegate` is weak

    @MainActor
    convenience init(row: ListingRow, bucket: String, workspace: WorkspaceModel) {
        let type = row.isFolder ? UTType.folder : ObjectPath.fileExtension(of: row.key).flatMap { UTType(filenameExtension: $0) } ?? .data
        let promise = ItemPromise(row: row, bucket: bucket, workspace: workspace)
        self.init(fileType: type.identifier, delegate: promise)
        self.promise = promise
    }

    override func writableTypes(for pasteboard: NSPasteboard) -> [NSPasteboard.PasteboardType] {
        super.writableTypes(for: pasteboard) + [DropContent.pasteboardTypes[0]]
    }

    override func pasteboardPropertyList(forType type: NSPasteboard.PasteboardType) -> Any? {
        type == DropContent.pasteboardTypes[0] ? Data() : super.pasteboardPropertyList(forType: type)
    }
}

private final class ItemPromise: NSObject, NSFilePromiseProviderDelegate {
    /// Called once, from whichever queue; AppKit does not annotate it.
    struct Completion: @unchecked Sendable { let call: ((any Error)?) -> Void }

    private let name: String
    private let deliver: @MainActor @Sendable (URL, Completion) -> Void

    @MainActor
    init(row: ListingRow, bucket: String, workspace: WorkspaceModel) {
        name = LocalPathMapper.sanitize(ObjectPath.lastComponent(of: row.key))
        deliver = { [weak workspace] url, completion in
            guard let workspace else { return completion.call(CancellationError()) }
            workspace.promises.add(PromisedFiles.Entry(row: row, bucket: bucket, url: url, completion: completion.call))
        }
    }

    func filePromiseProvider(_ provider: NSFilePromiseProvider, fileNameForType fileType: String) -> String { name }

    func operationQueue(for provider: NSFilePromiseProvider) -> OperationQueue { .main }

    func filePromiseProvider(_ provider: NSFilePromiseProvider, writePromiseTo url: URL, completionHandler: @escaping ((any Error)?) -> Void) {
        let (deliver, completion) = (deliver, Completion(call: completionHandler))
        MainActor.assumeIsolated { deliver(url, completion) }
    }
}

/// Collects the promises of one drop, so they become one transfer instead of one for each file.
@MainActor
final class PromisedFiles {
    struct Entry {
        let row: ListingRow
        let bucket: String
        let url: URL
        let completion: ((any Error)?) -> Void
    }

    weak var workspace: WorkspaceModel?
    private var entries: [Entry] = []

    func add(_ entry: Entry) {
        entries.append(entry)
        guard entries.count == 1 else { return }
        Task {
            try? await Task.sleep(for: .milliseconds(200))
            let batch = entries
            entries = []
            await download(batch)
        }
    }

    private func download(_ batch: [Entry]) async {
        func finish(_ error: (any Error)?) { for entry in batch { entry.completion(error) } }
        guard let workspace else { return finish(CancellationError()) }
        do {
            var items: [TransferItem] = []
            for entry in batch {
                guard entry.row.isFolder else {
                    items.append(TransferItem(kind: .download(bucket: entry.bucket, key: entry.row.key, versionID: entry.row.version?.versionID,
                                                              destination: entry.url), size: entry.row.size))
                    continue
                }
                let objects = try await workspace.expand([entry.row], in: entry.bucket)
                try FileManager.default.createDirectory(at: entry.url, withIntermediateDirectories: true)
                items += DownloadPlanner.plan(objects.map { DownloadPlanner.Source(key: $0.key, size: $0.size) }, bucket: entry.bucket,
                                              relativeTo: entry.row.key, root: entry.url)
            }
            guard !items.isEmpty else { return finish(nil) } // empty folders
            let title = batch.count == 1 ? batch[0].row.name : "\(items.count.formatted()) files"
            await workspace.transfers.enqueue(title: title, subtitle: "to \(batch[0].url.deletingLastPathComponent().path)", direction: .download, items: items) { job in
                finish(job.status == .completed ? nil : StorageError(kind: .service, code: "Incomplete", message: job.failures.first?.message ?? "The download was cancelled."))
            }
            workspace.window?.showTransfers = true
        } catch {
            workspace.showToast(describe(error), isError: true)
            finish(error)
        }
    }
}

// MARK: Questions and progress

extension View {
    /// Asks before files are replaced.
    func confirmsConflicts(in session: WindowSession) -> some View {
        let conflict = session.conflict
        let existing = conflict?.check.existing ?? []
        let unverified = conflict?.check.unverified ?? []
        let title = existing.isEmpty ? "Continue without checking for existing files?"
            : existing.count == 1 ? "Replace “\(ObjectPath.lastComponent(of: existing.first ?? ""))”?" : "Replace \(existing.count.formatted()) existing files?"
        var parts: [String] = []
        if !existing.isEmpty { parts.append("Files with the same names already exist in \(conflict?.place ?? "").") }
        if !unverified.isEmpty {
            parts.append("Could not check whether \(unverified.count == 1 ? "1 file is" : "\(unverified.count.formatted()) files are") already there. "
                + "Files with the same names would be replaced.")
        }
        func answer(skipping keys: Set<String>) {
            session.conflict = nil
            conflict?.proceed(keys)
        }
        return confirmationDialog(title, isPresented: Binding(get: { session.conflict != nil }, set: { if !$0 { session.conflict = nil } }),
                                  titleVisibility: .visible) {
            Button(existing.isEmpty ? "Continue Anyway" : "Replace") { answer(skipping: []) }
            Button(unverified.isEmpty ? "Skip Existing" : "Skip These") { answer(skipping: existing.union(unverified)) }
            Button("Cancel", role: .cancel) { session.conflict = nil }
        } message: {
            Text(parts.joined(separator: " "))
        }
    }
}

/// Progress of preparing an operation.
struct BusyView: View {
    let session: WindowSession

    var body: some View {
        if let message = session.busyMessage {
            HStack(spacing: 10) {
                ProgressView().controlSize(.small)
                Text(message).font(.callout)
                Button("Cancel") { session.cancelBusy() }.buttonStyle(.borderless)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 9)
            .background(.regularMaterial, in: Capsule())
            .overlay(Capsule().strokeBorder(.separator.opacity(0.5)))
            .shadow(color: .black.opacity(0.12), radius: 8, y: 3)
        }
    }
}
