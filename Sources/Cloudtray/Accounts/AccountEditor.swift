import AppKit
import CloudtrayKit
import StorageKit
import SwiftUI

/// The home screen before there is any storage.
struct WelcomeView: View {
    let session: WindowSession
    let onNew: () -> Void

    var body: some View {
        VStack(spacing: 24) {
            AppLogo(size: 92)
            VStack(spacing: 6) {
                Text("Welcome to Cloudtray").font(.largeTitle.weight(.semibold))
                Text("Your object stores and cloud drives as folders, in one native app.")
                    .foregroundStyle(.secondary)
            }
            HStack(spacing: 12) {
                Button("Add Storage…", action: onNew)
                    .buttonStyle(.borderedProminent)
                    .controlSize(.large)
                Button("Import Connections…") {
                    if let request = ConnectionTransferRequest.chooseImportFile() { session.connectionTransfer = request }
                }
                    .controlSize(.large)
                    .help("Moving from another Mac? Import the file from File ▸ Export Connections… there")
                Button("Import from CLI Config…") { session.sheet = .importCredentials }
                    .controlSize(.large)
            }
        }
        .padding(40)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

/// Edits one account: provider, endpoint, region, credentials, OSS options and safety settings.
struct AccountEditorView: View {
    @Bindable var draft: AccountDraft
    let session: WindowSession
    private var store: AccountStore { session.store }

    @Environment(\.dismiss) private var dismiss
    @State private var saveError: String?
    @State private var showSecret = false

    var body: some View {
        VStack(spacing: 0) {
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    header
                    ProviderPicker(selection: Binding(get: { draft.account.kind }, set: { draft.apply(kind: $0) }))
                    Form {
                        if let preset = draft.account.kind.accessKeys {
                            connectionSection(preset)
                            if preset.dialect == .oss { ossSection }
                            credentialsSection
                        }
                        if let service = draft.account.kind.oauth { signInSection(service) }
                        if draft.account.kind.isServer { serverSection }
                        optionsSection
                        aiAccessSection
                    }
                    .formStyle(.grouped)
                    .scrollDisabled(true)

                    testResult
                    ForEach(draft.validationErrors, id: \.self) { message in
                        Label(message, systemImage: "exclamationmark.circle").font(.caption).foregroundStyle(.red)
                    }
                    if let saveError { ErrorBanner(message: saveError) { self.saveError = nil } }
                }
                .padding(28)
                .frame(maxWidth: 760)
                .frame(maxWidth: .infinity)
            }
            Divider()
            actionBar
        }
        .frame(width: 780, height: 680)
        .onDisappear { draft.cancelSignIn() }
        .confirmationDialog(draft.unconfirmedServer?.isChanged == true ? "The server's key has changed" : "Is this your server?",
                            isPresented: Binding(get: { draft.unconfirmedServer != nil }, set: { if !$0 { draft.unconfirmedServer = nil } }),
                            titleVisibility: .visible, presenting: draft.unconfirmedServer) { server in
            Button(server.isChanged ? "Trust the New Key" : "Trust This Server", role: server.isChanged ? .destructive : nil) { draft.trust(server) }
            Button("Cancel", role: .cancel) {}
        } message: { server in
            Text((server.isChanged ? "It is not the key you trusted before. Continue only if you know that the server was set up anew; otherwise someone may be "
                    + "intercepting the connection.\n\n" : "You are connecting to \(server.endpoint) for the first time. Compare the fingerprint with the one "
                    + "the server or its provider shows.\n\n") + server.keys.map { "\($0.type)  \($0.fingerprint)" }.joined(separator: "\n"))
        }
    }

    private var header: some View {
        HStack(alignment: .center, spacing: 14) {
            ZStack {
                RoundedRectangle(cornerRadius: 9, style: .continuous)
                    .fill(Theme.color(for: draft.account.color).gradient)
                    .frame(width: 38, height: 38)
                Image(systemName: draft.account.kind.symbolName).foregroundStyle(.white).font(.system(size: 17, weight: .semibold))
            }
            VStack(alignment: .leading, spacing: 4) {
                TextField("Account name", text: $draft.account.name, prompt: Text(draft.account.displayName))
                    .textFieldStyle(.plain)
                    .font(.title2.weight(.semibold))
                HStack(spacing: 6) {
                    ForEach(AccountColor.allCases.filter { $0 != .none }) { color in
                        Button {
                            draft.account.color = color
                        } label: {
                            Circle()
                                .fill(Theme.color(for: color))
                                .frame(width: 13, height: 13)
                                .overlay(Circle().strokeBorder(.primary.opacity(draft.account.color == color ? 0.8 : 0), lineWidth: 2).padding(-3))
                        }
                        .buttonStyle(.plain)
                        .help(color.rawValue.capitalized)
                    }
                }
            }
            Spacer()
            Toggle(isOn: $draft.account.isFavorite) { Image(systemName: draft.account.isFavorite ? "star.fill" : "star") }
                .toggleStyle(.button)
                .help("Favorite")
        }
    }

    @ViewBuilder
    private func connectionSection(_ preset: AccessKeyPreset) -> some View {
        Section("Connection") {
            if preset.dialect == .oss && draft.account.usesCustomDomain {
                TextField("Custom domain", text: $draft.account.endpoint, prompt: Text("https://static.example.com"))
            } else {
                TextField(preset.requiresEndpoint ? "Endpoint" : "Endpoint (optional)", text: $draft.account.endpoint,
                          prompt: Text(preset.endpointPlaceholder))
            }
            HStack {
                TextField("Region", text: $draft.account.region, prompt: Text(preset.defaultRegion))
                Menu {
                    ForEach(preset.suggestedRegions, id: \.self) { region in
                        Button(region) { draft.account.region = region }
                    }
                } label: {
                    Image(systemName: "chevron.up.chevron.down")
                }
                .menuStyle(.borderlessButton)
                .fixedSize()
            }
            if preset.dialect == .s3 {
                Toggle("Path-style addressing (endpoint/bucket/key)", isOn: Binding(get: { draft.account.addressing == .path },
                                                                                    set: { draft.account.addressing = $0 ? .path : .virtualHosted }))
            }
            LabeledContent("Requests go to") {
                Text(draft.account.effectiveEndpointDescription).font(Theme.monospacedSmall).foregroundStyle(.secondary).textSelection(.enabled)
            }
        }
    }

    @ViewBuilder
    private var ossSection: some View {
        Section("Alibaba Cloud OSS") {
            Picker("Endpoint type", selection: $draft.account.ossEndpointKind) {
                Text("Public").tag(OSSEndpointKind.public)
                Text("Internal (VPC / ECS)").tag(OSSEndpointKind.internal)
                Text("Transfer acceleration").tag(OSSEndpointKind.accelerate)
            }
            .disabled(draft.account.usesCustomDomain)
            Toggle("Use a custom domain (CNAME)", isOn: $draft.account.usesCustomDomain)
            if draft.account.usesCustomDomain {
                TextField("Bucket bound to the domain", text: $draft.account.customDomainBucket, prompt: Text("my-bucket"))
            }
            Picker("Signature", selection: $draft.account.ossSignatureVersion) {
                Text("V4 (OSS4-HMAC-SHA256)").tag(OSSSignatureVersion.v4)
                Text("V1 (HMAC-SHA1, legacy)").tag(OSSSignatureVersion.v1)
            }
        }
    }

    @ViewBuilder
    private var credentialsSection: some View {
        Section {
            LabeledContent("Access key ID") {
                TextField("Access key ID", text: $draft.account.accessKeyID)
                    .labelsHidden()
                    .multilineTextAlignment(.trailing)
                    .font(Theme.monospacedSmall)
            }
            LabeledContent("Secret access key") {
                HStack {
                    Group {
                        if showSecret {
                            TextField("Secret access key", text: $draft.secretAccessKey)
                        } else {
                            SecureField("Secret access key", text: $draft.secretAccessKey)
                        }
                    }
                    .labelsHidden()
                    .multilineTextAlignment(.trailing)
                    .font(Theme.monospacedSmall)
                    Button { showSecret.toggle() } label: { Image(systemName: showSecret ? "eye.slash" : "eye") }
                        .buttonStyle(.borderless)
                }
            }
            LabeledContent("Session token (STS)") {
                SecureField("Session token", text: $draft.sessionToken, prompt: Text("optional"))
                    .labelsHidden()
                    .multilineTextAlignment(.trailing)
                    .font(Theme.monospacedSmall)
            }
        } header: {
            Text("Credentials")
        } footer: {
            Text("The secret key and session token are stored only in your macOS Keychain.")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }

    @ViewBuilder
    private func signInSection(_ service: OAuthService) -> some View {
        Section {
            TextField("Client ID", text: Binding(get: { draft.account.accessKeyID }, set: { draft.changeClient(id: $0) }))
            SecureField("Client secret", text: $draft.secretAccessKey, prompt: Text(service.needsClientSecret ? "" : "optional"))
            if let port = service.redirectPort {
                LabeledContent("Redirect URI") {
                    Text(service.redirectURI(port: port)).font(Theme.monospacedSmall).textSelection(.enabled)
                }
            }
            LabeledContent(draft.sessionToken.isEmpty ? "Not signed in" : "Signed in") {
                if draft.isSigningIn {
                    ProgressView().controlSize(.small)
                    Text("Continue in the browser").foregroundStyle(.secondary)
                    Button("Cancel") { draft.cancelSignIn() }
                } else {
                    Button(draft.sessionToken.isEmpty ? "Sign In…" : "Sign In Again…") { draft.signIn() }
                        .disabled(draft.account.accessKeyID.trimmingCharacters(in: .whitespaces).isEmpty)
                }
            }
        } header: {
            Text("Sign-In")
        } footer: {
            VStack(alignment: .leading, spacing: 4) {
                Text(service.clientSetupHint)
                Link("Create a client ID", destination: service.clientSetupURL)
                Text("The client secret and the sign-in are stored only in your macOS Keychain.")
            }
            .font(.caption)
            .foregroundStyle(.secondary)
            .multilineTextAlignment(.leading)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    @ViewBuilder
    private var serverSection: some View {
        Section {
            TextField("Address", text: Binding(get: { draft.account.endpoint }, set: { draft.changeServer(address: $0) }),
                      prompt: Text("files.example.com or 192.168.1.10:2222"))
            TextField("User name", text: $draft.account.accessKeyID, prompt: Text(NSUserName()))
            Picker("Sign in with", selection: Binding(get: { draft.account.server.usesKey }, set: { draft.changeServerSignIn(usesKey: $0) })) {
                Text("Password").tag(false)
                Text("SSH key").tag(true)
            }
            if draft.account.server.usesKey {
                LabeledContent("Key file") {
                    HStack {
                        Text(draft.account.server.keyFile.isEmpty ? "From ~/.ssh and the SSH agent" : draft.account.server.keyFile)
                            .foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                        if !draft.account.server.keyFile.isEmpty { Button("Clear") { draft.account.server.keyFile = "" } }
                        Button("Choose…", action: chooseKeyFile)
                    }
                }
            }
            SecureField(draft.account.server.usesKey ? "Key passphrase" : "Password", text: $draft.secretAccessKey,
                        prompt: Text(draft.account.server.usesKey ? "only if the key has one" : ""))
            TextField("Folder", text: $draft.account.server.folder, prompt: Text("optional: show only this folder, e.g. /srv/files"))
        } header: {
            Text("Server")
        } footer: {
            Text("Any server you can reach with SSH. Settings in ~/.ssh/config apply. The password is stored only in your macOS Keychain.")
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private func chooseKeyFile() {
        let panel = NSOpenPanel()
        panel.showsHiddenFiles = true
        panel.directoryURL = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".ssh", isDirectory: true)
        panel.message = "Choose the private key (the file without .pub)"
        if panel.runModal() == .OK, let url = panel.url { draft.account.server.keyFile = url.path }
    }

    @ViewBuilder
    private var optionsSection: some View {
        Section("Options") {
            if draft.account.kind.accessKeys != nil {
                TextField("Default bucket (optional)", text: $draft.account.defaultBucket,
                          prompt: Text("Opened on connect; used when listing buckets is not allowed"))
            }
            Toggle("Read-only (refuse uploads, deletes and every other change)", isOn: $draft.account.isReadOnly)
            if draft.account.kind.accessKeys != nil {
                Picker("List API", selection: $draft.account.listAPIVersion) {
                    Text("Automatic (V2, fall back to V1)").tag(ListAPIVersion.automatic)
                    Text("ListObjectsV2").tag(ListAPIVersion.v2)
                    Text("ListObjects (V1, older servers)").tag(ListAPIVersion.v1)
                }
            }
            if !draft.account.kind.isServer {
                Picker("Multipart part size", selection: $draft.account.partSizeMiB) {
                    ForEach([5, 8, 16, 32, 64, 128, 256], id: \.self) { Text("\($0) MiB").tag($0) }
                }
            }
        }
    }

    @ViewBuilder
    private var aiAccessSection: some View {
        Section {
            Picker("AI access via MCP", selection: $draft.account.mcpAccess) {
                ForEach(MCPAccess.allCases) { Text($0.title).tag($0) }
            }
        } header: {
            Text("AI Access")
        } footer: {
            Text(aiFooter)
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private var aiFooter: String {
        switch draft.account.mcpAccess {
        case .disabled:
            return "AI tools (Claude Code, Codex, Claude Desktop…) cannot use this account. Set up the MCP server in Settings → MCP."
        case .readOnly:
            return "AI tools may list buckets and objects and read text objects (bounded). They cannot change anything."
        case .readWrite:
            return draft.account.isReadOnly ? "This account is read-only, so AI access is capped at read-only."
                : "AI tools may also write text objects, delete objects by exact key, copy objects and create presigned links. Every call is logged."
        }
    }

    @ViewBuilder
    private var testResult: some View {
        switch draft.testState {
        case .idle:
            EmptyView()
        case .running:
            HStack(spacing: 8) {
                ProgressView().controlSize(.small)
                Text("Connecting…").foregroundStyle(.secondary)
                Spacer()
                Button("Cancel") { draft.cancelTest() }.buttonStyle(.borderless)
            }
            .padding(10)
            .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: Theme.Metrics.smallCornerRadius))
        case let .succeeded(message):
            Label {
                Text(message).textSelection(.enabled)
            } icon: {
                Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
            }
            .padding(10)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Color.green.opacity(0.1), in: RoundedRectangle(cornerRadius: Theme.Metrics.smallCornerRadius))
        case let .failed(message):
            ErrorBanner(message: message) { draft.testState = .idle }
        }
    }

    private var actionBar: some View {
        HStack {
            Button { draft.test() } label: { Label("Test", systemImage: "bolt.horizontal.circle") }
                .disabled(!draft.isValid)
            Spacer()
            Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
            Button("Save") { if save() != nil { dismiss() } }
                .keyboardShortcut("s", modifiers: .command)
                .disabled(!draft.isValid)
            Button {
                whenConfirmed {
                    guard let account = save() else { return }
                    dismiss()
                    session.go(to: .storage(account.id))
                }
            } label: {
                Text(draft.accountID == nil ? "Add" : "Save & Open").frame(minWidth: 90)
            }
            .buttonStyle(.borderedProminent)
            .keyboardShortcut(.defaultAction)
            .disabled(!draft.isValid)
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 12)
        .background(.bar)
    }

    /// A new server is tried before it is opened, so its key can be confirmed here.
    private func whenConfirmed(_ action: @escaping () -> Void) {
        if draft.account.kind.isServer, draft.account.server.hostKeys.isEmpty {
            draft.test(onSuccess: action)
        } else {
            action()
        }
    }

    private func save() -> StorageAccount? {
        // A connection keeps the settings it was made with, so it ends here.
        guard session.confirmDisconnect(draft.account.id, action: "Save") else { return nil }
        do {
            let saved = try store.save(draft.accountToSave(latest: store.account(id: draft.accountID)),
                                       secretAccessKey: draft.credentials.secretAccessKey, sessionToken: draft.tokenToSave)
            draft.didSave()
            saveError = nil
            session.disconnect(saved.id)
            return saved
        } catch {
            saveError = describe(error)
            return nil
        }
    }
}

/// Grid of provider presets.
private struct ProviderPicker: View {
    @Binding var selection: AccountKind

    var body: some View {
        LazyVGrid(columns: [GridItem(.adaptive(minimum: 150), spacing: 8)], spacing: 8) {
            ForEach(AccountKind.allCases) { kind in
                Button {
                    selection = kind
                } label: {
                    HStack(spacing: 8) {
                        Image(systemName: kind.symbolName)
                            .frame(width: 18)
                            .foregroundStyle(selection == kind ? Color.white : Theme.accent)
                        Text(kind.displayName).lineLimit(1).font(.callout)
                        Spacer(minLength: 0)
                    }
                    .padding(.horizontal, 10)
                    .frame(height: 34)
                    .foregroundStyle(selection == kind ? Color.white : Color.primary)
                    .background(selection == kind ? AnyShapeStyle(Theme.accent.gradient) : AnyShapeStyle(.quaternary.opacity(0.5)),
                                in: RoundedRectangle(cornerRadius: 8))
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
        }
    }
}

/// Lists credentials found in CLI configuration files and imports the selected ones.
struct ImportCredentialsSheet: View {
    let store: AccountStore
    @Environment(\.dismiss) private var dismiss
    @State private var found: [ImportedCredential] = []
    @State private var chosen = Set<String>()
    @State private var scanned = false
    @State private var error: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Label("Import Credentials", systemImage: "square.and.arrow.down").font(.headline)
            Text("Read-only scan of ~/.aws/credentials (+ config), ~/.alibabacloud/credentials, ~/.ossutilconfig and ~/.aliyun/config.json. These files are never modified; imported secrets go to the Keychain.")
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            if !scanned {
                ProgressView().controlSize(.small)
            } else if found.isEmpty {
                NoticeBanner(message: "No access-key profiles were found.", systemImage: "doc.questionmark")
            } else {
                List(found) { credential in
                    Toggle(isOn: Binding(get: { chosen.contains(credential.id) }, set: { on in
                        if on { chosen.insert(credential.id) } else { chosen.remove(credential.id) }
                    })) {
                        VStack(alignment: .leading, spacing: 2) {
                            HStack {
                                Text(credential.profileName).font(.callout.weight(.medium))
                                Badge(text: credential.provider == .oss ? "OSS" : "S3", color: credential.provider == .oss ? .orange : Theme.accent)
                                if credential.sessionToken != nil { Badge(text: "STS", color: .purple) }
                            }
                            Text([credential.source, credential.region, credential.endpoint].compactMap { $0 }.joined(separator: " · "))
                                .font(.caption).foregroundStyle(.secondary)
                        }
                    }
                }
                .frame(height: 240)
            }
            if let error { ErrorBanner(message: error) }
            HStack {
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Import \(chosen.count)") { importChosen() }
                    .keyboardShortcut(.defaultAction)
                    .disabled(chosen.isEmpty)
            }
        }
        .padding(20)
        .frame(width: 560)
        .task {
            let results = await Task.detached { CredentialImport.scan() }.value
            found = results
            scanned = true
        }
    }

    private func importChosen() {
        for credential in found where chosen.contains(credential.id) {
            do {
                try store.save(credential.makeAccount(), secretAccessKey: credential.secretAccessKey, sessionToken: credential.sessionToken)
            } catch {
                self.error = describe(error)
                return
            }
        }
        dismiss()
    }
}
