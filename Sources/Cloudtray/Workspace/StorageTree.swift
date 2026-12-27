import CloudtrayKit
import Observation
import StorageKit
import SwiftUI

/// The folders shown in the sidebar: all storages, their buckets and every folder below. A branch is listed when it is
/// opened for the first time.
@MainActor
@Observable
final class StorageTree {
    struct Branch {
        var places: [StoragePlace] = []
        var isLoading = false
        var error: String?
        /// There are more folders than are shown.
        var isPartial = false
    }

    struct Row: Identifiable {
        enum Content: Hashable {
            case place(StoragePlace)
            /// "Loading…", an error or "more folders" below a branch.
            case note(StoragePlace, String)
        }
        var id: Content
        var name: String
        var depth: Int
    }

    /// Folders of one branch; a bucket with more is browsed in the list.
    private static let maxPages = 5

    weak var window: WindowSession?
    private(set) var expanded: Set<StoragePlace> = []
    private var branches: [StoragePlace: Branch] = [:]
    private var tasks: [StoragePlace: Task<Void, Never>] = [:]

    func isExpanded(_ place: StoragePlace) -> Bool { expanded.contains(place) }

    func toggle(_ place: StoragePlace) {
        if expanded.remove(place) == nil { expand(place) }
    }

    private func expand(_ place: StoragePlace) {
        expanded.insert(place)
        if let branch = branches[place], branch.error == nil { return }
        load(place)
    }

    /// Opens the branches above a place, so it is visible.
    func reveal(_ place: StoragePlace) {
        var parent = place.parent
        while let branch = parent, let id = branch.accountID {
            // A drive's bucket is not shown.
            if case let .folder(_, bucket, "") = branch, window?.workspaces[id]?.onlyBucket == bucket {} else if !isExpanded(branch) { expand(branch) }
            parent = branch.parent
        }
    }

    /// The visible rows, top to bottom.
    func rows(for accounts: [StorageAccount]) -> [Row] {
        var rows: [Row] = []
        func add(_ place: StoragePlace, _ depth: Int) {
            rows.append(Row(id: .place(place), name: name(of: place), depth: depth))
            guard expanded.contains(place) else { return }
            let branch = branches[place] ?? Branch(isLoading: true)
            for child in branch.places { add(child, depth + 1) }
            let note = branch.error ?? (branch.isLoading && branch.places.isEmpty ? "Loading…" : branch.isPartial ? "More folders in the list" : nil)
            if let note { rows.append(Row(id: .note(place, note), name: note, depth: depth + 1)) }
        }
        for account in accounts { add(.storage(account.id), 0) }
        return rows
    }

    private func name(of place: StoragePlace) -> String {
        switch place {
        case .home: "All Storages"
        case let .storage(id): window?.account(id: id)?.displayName ?? ""
        case let .folder(_, bucket, prefix): prefix.isEmpty ? bucket : ObjectPath.lastComponent(of: prefix)
        }
    }

    /// Folders the browser listed anyway.
    func update(_ place: StoragePlace, folders: [String]) {
        guard case let .folder(id, bucket, prefix) = place else { return }
        // A drive's bucket is not shown: its folders are directly below the storage.
        let branch = prefix.isEmpty && window?.workspaces[id]?.onlyBucket == bucket ? .storage(id) : place
        let places = folders.sorted { $0.localizedStandardCompare($1) == .orderedAscending }.map { StoragePlace.folder(id, bucket: bucket, prefix: $0) }
        tasks.removeValue(forKey: branch)?.cancel()
        branches[branch] = Branch(places: places)
    }

    /// Lists the open branches of a storage again; closed ones are listed when they are opened next.
    func refresh(_ id: UUID) {
        for place in Array(branches.keys) where place.accountID == id {
            if expanded.contains(place) { load(place) } else { branches[place] = nil }
        }
    }

    func forget(_ id: UUID) {
        for (place, task) in tasks where place.accountID == id { task.cancel() }
        tasks = tasks.filter { $0.key.accountID != id }
        branches = branches.filter { $0.key.accountID != id }
        expanded = expanded.filter { $0.accountID != id }
    }

    private func load(_ place: StoragePlace) {
        guard let id = place.accountID, let account = window?.account(id: id) else { return }
        tasks[place]?.cancel()
        branches[place, default: Branch()].isLoading = true
        tasks[place] = Task { [weak self] in
            let workspace = await self?.window?.connect(account)
            guard let self, !Task.isCancelled else { return }
            guard let workspace else {
                self.branches[place] = Branch(error: self.window?.connectErrors[id] ?? "Not connected")
                return
            }
            do {
                let bucket: String, prefix: String
                switch place {
                case .home: return
                case .storage:
                    guard let only = workspace.onlyBucket else {
                        self.branches[place] = Branch(places: workspace.buckets.map { .folder(id, bucket: $0.name, prefix: "") })
                        return
                    }
                    (bucket, prefix) = (only, "")
                case let .folder(_, name, folder): (bucket, prefix) = (name, folder)
                }
                let (folders, isPartial) = try await Self.folders(in: prefix, bucket: bucket, storage: workspace.storage)
                guard !Task.isCancelled else { return }
                self.update(.folder(id, bucket: bucket, prefix: prefix), folders: folders)
                self.branches[place]?.isPartial = isPartial
            } catch {
                guard !Task.isCancelled else { return }
                self.branches[place] = Branch(error: describe(error))
            }
        }
    }

    private static func folders(in prefix: String, bucket: String, storage: any ObjectStorage) async throws -> ([String], isPartial: Bool) {
        var folders: [String] = []
        var token: ListToken?
        for _ in 0..<maxPages {
            let page = try await storage.listObjects(ListObjectsRequest(bucket: bucket, prefix: prefix, token: token))
            folders += page.commonPrefixes
            token = page.isTruncated ? page.nextToken : nil
            if token == nil { return (folders, false) }
        }
        return (folders, true)
    }
}

/// The sidebar: every storage with its folders. A click goes there.
struct StorageTreeView: View {
    let session: WindowSession
    let actions: StorageActions

    var body: some View {
        let rows = session.tree.rows(for: session.accounts)
        VStack(spacing: 0) {
            List(selection: Binding(get: { selection(in: rows) }, set: { if case let .place(place)? = $0 { session.go(to: place) } })) {
                Label { Text("All Storages") } icon: { Image(systemName: "square.grid.2x2").foregroundStyle(Theme.accent) }
                    .tag(StorageTree.Row.Content.place(.home))
                Section("Storages") {
                    ForEach(rows) { row in
                        switch row.id {
                        case let .place(place):
                            TreeRow(row: row, place: place, session: session)
                                .tag(row.id)
                                .contextMenu { actions.menu(for: place) }
                                .dropTarget(place, in: session) { if !session.tree.isExpanded(place) { session.tree.toggle(place) } }
                        case .note:
                            Text(row.name)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .lineLimit(3)
                                .padding(.leading, TreeRow.indent(row.depth) + 18)
                                .selectionDisabled()
                        }
                    }
                }
            }
            .listStyle(.sidebar)
            HStack {
                Button { actions.newStorage() } label: { Label("Add Storage", systemImage: "plus") }
                Spacer()
            }
            .buttonStyle(.borderless)
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
        }
        .placedBelowWindowToolbar()
    }

    /// The current place, or the closest folder above it that is visible.
    private func selection(in rows: [StorageTree.Row]) -> StorageTree.Row.Content {
        let visible = Set(rows.map(\.id))
        var place = session.place
        while !visible.contains(.place(place)), let parent = place.parent { place = parent }
        return .place(place)
    }
}

private struct TreeRow: View {
    let row: StorageTree.Row
    let place: StoragePlace
    let session: WindowSession

    static func indent(_ depth: Int) -> CGFloat { CGFloat(depth) * 14 }

    var body: some View {
        HStack(spacing: 5) {
            Button { session.tree.toggle(place) } label: {
                Image(systemName: "chevron.right")
                    .font(.system(size: 9, weight: .bold))
                    .foregroundStyle(.secondary)
                    .rotationEffect(.degrees(session.tree.isExpanded(place) ? 90 : 0))
                    .frame(width: 13, height: 18)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(session.tree.isExpanded(place) ? "Collapse" : "Expand")
            if case let .storage(id) = place, let account = session.account(id: id) {
                Image(systemName: account.kind.symbolName)
                    .foregroundStyle(Theme.color(for: account.color))
                    .frame(width: 18)
                VStack(alignment: .leading, spacing: 1) {
                    Text(row.name).lineLimit(1).truncationMode(.middle)
                    if let usage = AppServices.shared.usage.total(of: id) {
                        Text(usage.shortDescription).font(.caption2).foregroundStyle(.secondary).lineLimit(1)
                    }
                }
                Spacer(minLength: 0)
                if session.isConnecting(id) { ProgressView().controlSize(.mini) }
                if account.isDisk { DiskButton(account: account) }
            } else {
                Image(systemName: isBucket ? "shippingbox.fill" : "folder.fill")
                    .foregroundStyle(Color(nsColor: .folderTint))
                    .frame(width: 18)
                Text(row.name).lineLimit(1).truncationMode(.middle)
            }
        }
        .padding(.leading, Self.indent(row.depth))
        .help(row.name)
    }

    private var isBucket: Bool {
        if case let .folder(_, _, prefix) = place { prefix.isEmpty } else { false }
    }
}
