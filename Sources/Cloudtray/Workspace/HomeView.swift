import CloudtrayKit
import StorageKit
import SwiftUI

/// The home screen: every storage as a folder.
struct HomeView: View {
    let session: WindowSession
    let actions: StorageActions

    var body: some View {
        if session.accounts.isEmpty {
            WelcomeView(session: session, onNew: actions.newStorage)
        } else {
            FolderGrid {
                ForEach(session.accounts) { account in
                    FolderTile(name: account.displayName, symbol: account.kind.symbolName, color: Theme.color(for: account.color),
                               usage: AppServices.shared.usage.total(of: account.id), caption: account.kind.displayName,
                               isBusy: session.isConnecting(account.id), problem: session.connectErrors[account.id], isReadOnly: account.isReadOnly) {
                        session.go(to: .storage(account.id))
                    }
                    .contextMenu { actions.menu(for: .storage(account.id)) }
                    .dropTarget(.storage(account.id), in: session)
                }
                Button(action: actions.newStorage) {
                    VStack(spacing: 8) {
                        Image(systemName: "folder.badge.plus").font(.system(size: 58, weight: .light)).frame(height: 78)
                        Text("Add Storage").font(.body.weight(.medium))
                    }
                    .foregroundStyle(.secondary)
                    .padding(12)
                    .frame(maxWidth: .infinity, alignment: .top)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
            .onAppear { session.connectForUsage() }
        }
    }
}

/// The buckets (or drives) of one storage as folders.
struct StorageView: View {
    let workspace: WorkspaceModel
    let session: WindowSession
    let actions: StorageActions
    @State private var filter = ""

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                PlaceCrumbs(session: session)
                Spacer()
                if workspace.isLoadingBuckets { ProgressView().controlSize(.small) }
                if workspace.buckets.count > 12 { FilterField(prompt: "Filter", text: $filter) }
                if workspace.capabilities.supports(.bucketManagement) {
                    Button { session.sheet = .createBucket(workspace) } label: { Label("New Bucket", systemImage: "plus") }
                        .disabled(workspace.isReadOnly)
                }
                Button { workspace.refreshBuckets() } label: { Image(systemName: "arrow.clockwise") }
                    .buttonStyle(.borderless)
                    .help("Reload")
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 7)
            .background(.bar)
            Divider()
            if let error = workspace.bucketsError { ErrorBanner(message: error).padding(12) }
            if workspace.buckets.isEmpty {
                ContentUnavailableView("No Buckets", systemImage: "shippingbox", description: Text("Create a bucket to get started."))
            } else {
                FolderGrid {
                    ForEach(buckets) { bucket in
                        FolderTile(name: bucket.name, symbol: nil, color: Color(nsColor: .folderTint),
                                   usage: AppServices.shared.usage.usage(of: bucket.name, in: workspace.account.id),
                                   caption: workspace.region(of: bucket.name) ?? "",
                                   isBusy: AppServices.shared.usage.measuring.contains(.init(account: workspace.account.id, bucket: bucket.name))) {
                            workspace.open(bucket: bucket.name)
                        }
                        .contextMenu { actions.menu(for: bucket, in: workspace) }
                        .dropTarget(.folder(workspace.account.id, bucket: bucket.name, prefix: ""), in: session)
                    }
                }
            }
        }
    }

    private var buckets: [BucketInfo] {
        filter.isEmpty ? workspace.buckets : workspace.buckets.filter { $0.name.localizedCaseInsensitiveContains(filter) }
    }
}

private struct FolderGrid<Content: View>: View {
    @ViewBuilder let content: Content

    var body: some View {
        ScrollView {
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 150, maximum: 200), spacing: 16, alignment: .top)], spacing: 16) { content }
                .padding(24)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

/// A big folder with its name and how full it is. One click opens it.
private struct FolderTile: View {
    let name: String
    let symbol: String?
    let color: Color
    let usage: StorageUsage?
    let caption: String
    var isBusy = false
    var problem: String?
    var isReadOnly = false
    let open: () -> Void
    @State private var isHovered = false

    var body: some View {
        Button(action: open) {
            VStack(spacing: 6) {
                Image(systemName: "folder.fill")
                    .font(.system(size: 66))
                    .foregroundStyle(color.gradient)
                    .overlay {
                        if let symbol { Image(systemName: symbol).font(.system(size: 22, weight: .semibold)).foregroundStyle(.white).offset(y: 6) }
                    }
                    .overlay(alignment: .bottomTrailing) { badge }
                    .frame(height: 78)
                Text(name).font(.body.weight(.medium)).lineLimit(2).truncationMode(.middle).multilineTextAlignment(.center)
                if let usage {
                    if let fraction = usage.fraction { UsageBar(fraction: fraction).frame(width: 96) }
                    Text(usage.shortDescription).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                } else if !caption.isEmpty {
                    Text(caption).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                }
            }
            .padding(12)
            .frame(maxWidth: .infinity, alignment: .top)
            .background(isHovered ? AnyShapeStyle(.quaternary.opacity(0.6)) : AnyShapeStyle(.clear), in: RoundedRectangle(cornerRadius: Theme.Metrics.cornerRadius))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { isHovered = $0 }
        .help(problem ?? usage?.fullDescription ?? name)
    }

    @ViewBuilder
    private var badge: some View {
        if isBusy {
            ProgressView().controlSize(.small)
        } else if problem != nil {
            Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange).font(.title3)
        } else if isReadOnly {
            Image(systemName: "lock.fill").foregroundStyle(.secondary)
        }
    }
}

/// How full a storage is; orange when little is left.
struct UsageBar: View {
    let fraction: Double

    var body: some View {
        GeometryReader { geometry in
            Capsule().fill(.quaternary)
                .overlay(alignment: .leading) {
                    Capsule().fill(fraction > 0.9 ? Color.orange : Theme.accent).frame(width: max(4, geometry.size.width * fraction))
                }
        }
        .frame(height: 4)
        .accessibilityLabel("\(Int((fraction * 100).rounded())) percent used")
    }
}

/// Home ▸ storage ▸ bucket ▸ folders.
struct PlaceCrumbs: View {
    let session: WindowSession

    var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 2) {
                ForEach(Array(places.enumerated()), id: \.element) { index, place in
                    if index > 0 { Image(systemName: "chevron.compact.right").foregroundStyle(.tertiary).font(.system(size: 13)) }
                    crumb(place, isLast: index == places.count - 1)
                }
            }
            .padding(.vertical, 2)
        }
        .defaultScrollAnchor(.trailing)
        .id(session.place) // The anchor counts only for a new view: without it a deeper folder's name stays cut off.
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    /// From home down to the current place; a drive's only bucket is the storage itself.
    private var places: [StoragePlace] {
        var places = [session.place]
        while let parent = places[0].parent { places.insert(parent, at: 0) }
        if session.workspace?.onlyBucket != nil, places.count > 2 { places.remove(at: 1) }
        return places
    }

    private func crumb(_ place: StoragePlace, isLast: Bool) -> some View {
        let (title, symbol) = label(place)
        return Button { session.go(to: place) } label: {
            HStack(spacing: 4) {
                if let symbol { Image(systemName: symbol).foregroundStyle(Theme.accent) }
                if let title { Text(title).lineLimit(1) }
            }
            .font(.callout.weight(isLast ? .semibold : .regular))
            .padding(.horizontal, 6)
            .padding(.vertical, 3)
            .background(isLast ? AnyShapeStyle(Theme.accent.opacity(0.12)) : AnyShapeStyle(.clear), in: RoundedRectangle(cornerRadius: 5))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(title ?? "All Storages")
        .dropTarget(place, in: session)
    }

    private func label(_ place: StoragePlace) -> (title: String?, symbol: String?) {
        switch place {
        case .home: return (nil, "square.grid.2x2")
        case let .storage(id): return (session.account(id: id)?.displayName, session.account(id: id)?.kind.symbolName)
        case let .folder(id, bucket, prefix):
            guard prefix.isEmpty else {
                let name = ObjectPath.lastComponent(of: prefix)
                return (name.isEmpty ? "(empty)" : name, nil)
            }
            if session.workspaces[id]?.onlyBucket != nil { return label(.storage(id)) }
            return (bucket, "shippingbox.fill")
        }
    }
}

struct FilterField: View {
    let prompt: String
    @Binding var text: String

    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: "line.3.horizontal.decrease.circle").foregroundStyle(.secondary)
            TextField(prompt, text: $text)
                .textFieldStyle(.plain)
                .frame(width: 120)
            if !text.isEmpty {
                Button { text = "" } label: { Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary) }
                    .buttonStyle(.plain)
            }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 5)
        .background(.quaternary.opacity(0.6), in: RoundedRectangle(cornerRadius: 7))
    }
}
