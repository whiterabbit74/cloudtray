import CloudtrayKit
import StorageKit
import SwiftUI

/// The window: every storage as a tree on the left, the current place as folders and files on the right.
struct WindowView: View {
    @Bindable var session: WindowSession
    @Environment(\.openWindow) private var openWindow
    @State private var columnVisibility = NavigationSplitViewVisibility.all
    @State private var pendingRemoval: StorageAccount?

    var body: some View {
        NavigationSplitView(columnVisibility: $columnVisibility) {
            StorageTreeView(session: session, actions: actions)
                .navigationSplitViewColumnWidth(min: 220, ideal: 260, max: 400)
        } detail: {
            VStack(spacing: 0) {
                place.frame(maxWidth: .infinity, maxHeight: .infinity)
                if session.showTransfers {
                    Divider()
                    TransfersPanel(models: transfers) { withAnimation(.snappy) { session.showTransfers = false } }
                        .frame(height: 260)
                        .transition(.move(edge: .bottom).combined(with: .opacity))
                }
            }
            .overlay(alignment: .bottom) { BusyView(session: session).padding(.bottom, session.showTransfers ? 270 : 16) }
            .overlay(alignment: .bottom) { ToastView(toast: session.toast).padding(.bottom, session.showTransfers ? 270 : 0) }
            .inspector(isPresented: Binding(get: { session.showInspector && session.browser != nil }, set: { session.showInspector = $0 })) {
                InspectorView(browser: session.browser)
                    .inspectorColumnWidth(min: 280, ideal: 330, max: 480)
            }
        }
        .toolbar { toolbar }
        .sheet(item: $session.sheet) { sheet in
            switch sheet {
            case let .account(draft): AccountEditorView(draft: draft, session: session)
            case .importCredentials: ImportCredentialsSheet(store: session.store)
            case let .createBucket(workspace): CreateBucketSheet(workspace: workspace)
            case let .deleteBucket(workspace, bucket): DeleteBucketSheet(workspace: workspace, bucket: bucket)
            case let .bucketSettings(workspace, bucket):
                BucketSettingsView(workspace: workspace, bucket: bucket, initialTab: SettingsDeepLink.take() ?? .versioning)
            }
        }
        .confirmsConflicts(in: session)
        .confirmationDialog("Remove “\(pendingRemoval?.displayName ?? "")”?",
                            isPresented: Binding(get: { pendingRemoval != nil }, set: { if !$0 { pendingRemoval = nil } }), titleVisibility: .visible) {
            Button("Remove", role: .destructive) { if let account = pendingRemoval { remove(account) } }
        } message: {
            Text("The connection and its Keychain secrets are removed from this Mac. Your files in the storage are not affected.")
        }
    }

    @ViewBuilder
    private var place: some View {
        switch session.place {
        case .home:
            HomeView(session: session, actions: actions)
        case let .storage(id), let .folder(id, _, _):
            if let browser = session.browser, let workspace = session.workspace {
                BrowserView(model: browser, workspace: workspace, session: session)
                    .id(ObjectIdentifier(browser))
            } else if let workspace = session.workspace {
                StorageView(workspace: workspace, session: session, actions: actions)
            } else if let account = session.account(id: id) {
                ConnectingView(account: account, session: session, actions: actions)
            }
        }
    }

    private var transfers: [TransfersModel] { session.workspaces.values.map(\.transfers) }

    private var actions: StorageActions {
        StorageActions(session: session, openWindow: { openWindow(id: RootView.windowGroupID, value: $0) }, remove: { pendingRemoval = $0 })
    }

    private func remove(_ account: StorageAccount) {
        pendingRemoval = nil
        guard session.confirmDisconnect(account.id, action: "Remove") else { return }
        session.disconnect(account.id)
        session.store.delete(account)
        AppServices.shared.usage.forget(account.id)
    }

    @ToolbarContentBuilder
    private var toolbar: some ToolbarContent {
        ToolbarItemGroup(placement: .navigation) {
            Button { session.goBack() } label: { Label("Back", systemImage: "chevron.left") }
                .disabled(!session.history.canGoBack)
                .help("Back (⌘[)")
            Button { session.goForward() } label: { Label("Forward", systemImage: "chevron.right") }
                .disabled(!session.history.canGoForward)
                .help("Forward (⌘])")
            Button { session.goUp() } label: { Label("Enclosing Folder", systemImage: "arrow.turn.left.up") }
                .disabled(session.enclosingPlace == nil)
                .help("Enclosing folder (⌘↑)")
        }
        ToolbarItem(placement: .navigation) {
            ViewStylePicker(browser: session.browser)
        }
        ToolbarItemGroup(placement: .primaryAction) {
            let browser = session.browser
            let selection = browser?.actionRows ?? []
            let writable = browser?.isReadOnly == false
            let capabilities = session.workspace?.capabilities
            Button { if let browser { UploadPanel.run(model: browser) } } label: { Label("Upload", systemImage: "arrow.up.doc") }
                .disabled(!writable)
                .help(browser?.isReadOnly == true ? "Read-only storage" : "Upload files or folders (or drop them on the list)")
            Button { if let browser { browser.sheet = .newFolder(parent: browser.prefix) } } label: { Label("New Folder", systemImage: "folder.badge.plus") }
                .disabled(!writable)
                .help("New folder (⇧⌘N)")
            Button { browser?.chooseDownloadDestination(for: selection) } label: { Label("Download", systemImage: "arrow.down.circle") }
                .disabled(selection.isEmpty)
                .help("Download the selection")
            if capabilities?.supports(.presignedLinks) == true {
                Button { if let row = selection.first { browser?.sheet = .presign(row) } } label: { Label("Share Link", systemImage: "link") }
                    .disabled(selection.count != 1 || selection.first?.isFolder == true)
                    .help("Create a presigned link")
            }
            Button { browser?.requestDelete(selection) } label: { Label("Delete", systemImage: "trash") }
                .disabled(!writable || selection.isEmpty)
                .help("Delete the selection (⌘⌫)")
            Button { browser?.reload() } label: { Label("Refresh", systemImage: "arrow.clockwise") }
                .disabled(browser == nil)
                .help("Reload the listing (⌘R)")
            if capabilities?.supports(.bucketSettings) == true {
                Button {
                    if let workspace = session.workspace, let bucket = browser?.bucket { session.sheet = .bucketSettings(workspace, bucket) }
                } label: {
                    Label("Bucket Settings", systemImage: "gearshape")
                }
                .disabled(browser == nil)
                .help("Versioning, lifecycle, CORS, policy, ACL, encryption and incomplete uploads")
            }
            TransfersToolbarButton(models: transfers) { withAnimation(.snappy) { session.showTransfers.toggle() } }
            Button { session.showInspector.toggle() } label: { Label("Inspector", systemImage: "sidebar.right") }
                .disabled(browser == nil)
                .help("Show or hide the inspector (⌥⌘I)")
        }
    }
}

/// What can be done with a storage, a bucket or a folder in the sidebar and on the home screen.
@MainActor
struct StorageActions {
    let session: WindowSession
    let openWindow: (WindowRequest) -> Void
    let remove: (StorageAccount) -> Void

    func newStorage() { session.sheet = .account(AccountDraft(account: nil, store: session.store)) }
    func edit(_ account: StorageAccount) { session.sheet = .account(AccountDraft(account: account, store: session.store)) }

    @ViewBuilder
    func menu(for place: StoragePlace) -> some View {
        switch place {
        case .home: EmptyView()
        case let .storage(id): if let account = session.account(id: id) { menu(for: account) }
        case let .folder(id, bucket, prefix):
            if prefix.isEmpty, let workspace = session.workspaces[id], let info = workspace.buckets.first(where: { $0.name == bucket }) {
                menu(for: info, in: workspace)
            } else {
                Button("Open") { session.go(to: place) }
                Button("Copy Path") { Pasteboard.copy(prefix) }
            }
        }
    }

    @ViewBuilder
    private func menu(for account: StorageAccount) -> some View {
        let isSaved = session.store.account(id: account.id) != nil
        Button("Open") { session.go(to: .storage(account.id)) }
        Button("Open in New Window") { if let request = session.windowRequest(for: account.id) { openWindow(request) } }
        if isSaved {
            let disks = AppServices.shared.disks
            Divider()
            Toggle("Show as Disk in Finder", isOn: Binding(get: { account.isDisk }, set: { disks.setDisk($0, for: account.id) }))
            if let url = disks.url(of: account.id) { Button("Open in Finder") { NSWorkspace.shared.open(url) } }
        }
        Divider()
        Button("Edit…") { edit(account) }.disabled(!isSaved)
        Button(account.isFavorite ? "Remove from Favorites" : "Add to Favorites") { session.store.toggleFavorite(account) }.disabled(!isSaved)
        Button("Duplicate") { if let copy = session.store.duplicate(account) { edit(copy) } }.disabled(!isSaved)
        if session.workspaces[account.id] != nil {
            Button("Disconnect") { if session.confirmDisconnect(account.id, action: "Disconnect") { session.disconnect(account.id) } }
        }
        Divider()
        Button("Remove…", role: .destructive) { remove(account) }.disabled(!isSaved)
    }

    @ViewBuilder
    func menu(for bucket: BucketInfo, in workspace: WorkspaceModel) -> some View {
        Button("Open") { workspace.open(bucket: bucket.name) }
        if workspace.capabilities.supports(.bucketSettings) {
            Button("Bucket Settings…") { session.sheet = .bucketSettings(workspace, bucket.name) }
        }
        if !workspace.account.kind.descriptor.reportsUsage {
            Button("Calculate Size") { AppServices.shared.usage.measure(bucket.name, in: workspace) }
        }
        Divider()
        Button("Copy Name") { Pasteboard.copy(bucket.name) }
        if let scheme = workspace.capabilities.uriScheme {
            Button("Copy \(scheme):// URI") { Pasteboard.copy("\(scheme)://\(bucket.name)/") }
        }
        if workspace.capabilities.supports(.bucketManagement) {
            Divider()
            Button("Delete Bucket…", role: .destructive) { session.sheet = .deleteBucket(workspace, bucket) }
                .disabled(workspace.isReadOnly)
        }
    }
}

/// Shown while a storage is being connected, and when that failed.
private struct ConnectingView: View {
    let account: StorageAccount
    let session: WindowSession
    let actions: StorageActions

    var body: some View {
        VStack(spacing: 18) {
            Image(systemName: account.kind.symbolName)
                .font(.system(size: 44))
                .foregroundStyle(Theme.color(for: account.color).gradient)
            Text(account.displayName).font(.title2.weight(.semibold))
            if let error = session.connectErrors[account.id] {
                ErrorBanner(message: error).frame(maxWidth: 560)
                HStack {
                    Button("Edit…") { actions.edit(account) }
                    Button("Try Again") { session.arrive() }.keyboardShortcut(.defaultAction)
                }
            } else {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text("Connecting…").foregroundStyle(.secondary)
                }
                Button("Cancel") { session.disconnect(account.id) }.keyboardShortcut(.cancelAction)
            }
        }
        .padding(40)
    }
}

/// Icons, list or columns, like Finder's view buttons (All Files and Versions always use the list).
private struct ViewStylePicker: View {
    let browser: BrowserModel?

    var body: some View {
        Picker("View", selection: Binding(get: { browser?.effectiveViewStyle ?? .list }, set: { browser?.setViewStyle($0) })) {
            Label("as Icons", systemImage: "square.grid.2x2").tag(BrowserViewStyle.icons)
            Label("as List", systemImage: "list.bullet").tag(BrowserViewStyle.list)
            Label("as Columns", systemImage: "rectangle.split.3x1").tag(BrowserViewStyle.columns)
        }
        .pickerStyle(.segmented)
        .labelStyle(.iconOnly)
        .disabled(browser == nil || browser?.mode != .objects)
        .help(help)
    }

    private var help: String {
        switch browser?.mode {
        case .allFiles: "All Files are always shown as a list"
        case .versions: "Versions are always shown as a list"
        case .objects, nil: "Show items as icons (⌘1), in a list (⌘2) or in columns (⌘3)"
        }
    }
}

struct ToastView: View {
    let toast: Toast?

    var body: some View {
        Group {
            if let toast {
                Label(toast.message, systemImage: toast.isError ? "exclamationmark.triangle.fill" : "checkmark.circle.fill")
                    .lineLimit(3)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 9)
                    .background(.regularMaterial, in: Capsule())
                    .overlay(Capsule().strokeBorder(.separator.opacity(0.5)))
                    .shadow(color: .black.opacity(0.15), radius: 10, y: 4)
                    .foregroundStyle(toast.isError ? Color.red : Color.primary)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
                    .id(toast.id)
                    .frame(maxWidth: 640)
            }
        }
        .padding(.bottom, 44)
        .animation(.spring(duration: 0.35), value: toast)
    }
}
