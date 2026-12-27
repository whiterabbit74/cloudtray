import CloudtrayKit
import StorageKit
import SwiftUI

/// Bucket creation with live name validation.
struct CreateBucketSheet: View {
    let workspace: WorkspaceModel
    @Environment(\.dismiss) private var dismiss
    @State private var name = ""
    @State private var region = ""
    @State private var working = false

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Label("New Bucket", systemImage: "shippingbox").font(.headline)
            Form {
                TextField("Name", text: $name, prompt: Text("my-bucket"))
                if let preset = workspace.account.kind.accessKeys, preset.createsBucketsInAnyRegion {
                    Picker("Region", selection: $region) {
                        ForEach(preset.suggestedRegions, id: \.self) { Text($0).tag($0) }
                    }
                } else {
                    LabeledContent("Region", value: workspace.account.region)
                }
            }
            .formStyle(.grouped)
            .scrollDisabled(true)
            ForEach(problems, id: \.self) { problem in
                Label(problem, systemImage: "exclamationmark.circle").font(.caption).foregroundStyle(.red)
            }
            HStack {
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Create") {
                    working = true
                    Task {
                        let created = await workspace.createBucket(name: name, region: region.isEmpty ? nil : region)
                        working = false
                        if created { dismiss() }
                    }
                }
                .keyboardShortcut(.defaultAction)
                .disabled(name.isEmpty || !problems.isEmpty || working)
            }
        }
        .padding(20)
        .frame(width: 440)
        .onAppear { region = workspace.account.region }
    }

    private var problems: [String] {
        name.isEmpty ? [] : workspace.storage.bucketNameProblems(name)
    }
}

/// Bucket deletion requires typing the bucket name.
struct DeleteBucketSheet: View {
    let workspace: WorkspaceModel
    let bucket: BucketInfo
    @Environment(\.dismiss) private var dismiss
    @State private var typed = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Label("Delete bucket “\(bucket.name)”?", systemImage: "exclamationmark.triangle.fill")
                .font(.headline)
                .foregroundStyle(.red)
            Text("Only empty buckets can be deleted. This cannot be undone. Type the bucket name to confirm.")
                .font(.callout)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            TextField(bucket.name, text: $typed).textFieldStyle(.roundedBorder)
            HStack {
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Delete Bucket", role: .destructive) {
                    let target = bucket
                    dismiss()
                    Task { await workspace.deleteBucket(target) }
                }
                .disabled(typed != bucket.name)
            }
        }
        .padding(20)
        .frame(width: 420)
    }
}
