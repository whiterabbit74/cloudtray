<p align="center">
  <img src="docs/images/icon.png" width="128" height="128" alt="Cloudtray icon">
</p>

<h1 align="center">Cloudtray</h1>

<p align="center">
  <b>Your cloud storages and servers as folders on your Mac.</b><br>
  Amazon S3 and compatible services, Alibaba Cloud OSS, Google Drive, Yandex.Disk and any server over SFTP, in one native app.
</p>

<p align="center">
  <a href="https://github.com/whiterabbit74/cloudtray/releases/latest"><b>Download for macOS</b></a> ·
  <a href="https://rabbitmade.com/cloudtray/">Website</a> ·
  <a href="CHANGELOG.md">What's new</a>
</p>

<p align="center">
  <img src="https://img.shields.io/github/v/release/whiterabbit74/cloudtray" alt="Latest release">
  <img src="https://img.shields.io/badge/macOS-14%2B-blue" alt="macOS 14 or later">
  <img src="https://img.shields.io/badge/Swift-6-orange" alt="Swift 6">
  <a href="LICENSE"><img src="https://img.shields.io/badge/license-MIT-lightgrey" alt="MIT license"></a>
</p>

<p align="center">
  <img src="docs/screenshots/home.png" alt="The home screen: every storage is a folder, with the space left on it" width="900">
</p>

## What it does

- **Every storage is a folder.** Open it and everything inside is folders and files. The sidebar has the complete tree, and folders can be shown as icons, a list or columns.
- **Drag and drop does the work.** Drag between folders, between storages, and to and from Finder. Inside one storage dragging moves, between storages it copies. Nothing is replaced without asking.
- **A storage can be a disk in Finder.** Turn it on for the storages you want: each gets its own entry in Finder's sidebar, and every program can open and save files there. [More](#disks-in-finder)
- **You see how much space is left.** Used, free and total space for drives and servers, used space for object stores.
- **Large files arrive.** Transfers run in parallel parts, can be paused, and continue after a crash or a restart where the service allows it.
- **Previews without downloading.** Images, PDF, text and JSON, and `.gz` and `.zst` files, which are unpacked while they load. Small text files can be edited in place.
- **Secrets stay in the Keychain.** No telemetry and no third-party code. Any storage can be made read-only, and then the app refuses every change to it.

| | |
|---|---|
| ![A folder with pictures as icons, with a preview on the right](docs/screenshots/folder.png) | ![Columns in dark mode](docs/screenshots/columns-dark.png) |
| Folders, files and a preview | Columns, dark mode |
| ![A gzip file unpacked in the preview](docs/screenshots/preview-gzip.png) | ![An upload in progress](docs/screenshots/transfers.png) |
| A gzip log, unpacked while it loads | Transfers |
| ![Every file in a bucket, newest first](docs/screenshots/all-files-dark.png) | ![Adding a storage](docs/screenshots/add-storage.png) |
| All files below a folder, newest first | Adding a storage |

## Install

1. Download `Cloudtray-<version>.dmg` from the [latest release](https://github.com/whiterabbit74/cloudtray/releases/latest).
2. Open it and drag **Cloudtray** onto **Applications**.

The app is signed and notarized by Apple. It needs macOS 14 Sonoma or later and runs on Apple silicon and Intel.

Once a day Cloudtray asks GitHub whether there is a newer version. You can turn this off in **Settings ▸ General**, or check yourself with **Cloudtray ▸ Check for Updates…**. The app never replaces itself: it downloads the disk image, verifies its checksum, and you drag the new version in.

## First steps

1. Click **Add Storage**, choose the service and fill in its fields. **Import from CLI Config…** takes over the keys of the AWS and Alibaba Cloud command-line tools.
2. Press **Test**, then **Add**.
3. Double-click folders, press **Space** for a preview, and drag files in and out.

## Services

| Service | Signs in with | Checked |
|---|---|---|
| Amazon S3 | Access key | Signatures compared with AWS's own examples and SDK |
| MinIO | Access key | Integration tests against a real server |
| Cloudflare R2 | Access key | By hand with a real account |
| Ceph RGW, Wasabi, Tencent COS, other S3 services | Access key | Same code as MinIO; not tried with real accounts |
| Alibaba Cloud OSS | Access key | Signatures compared with the official SDKs; not tried with a real account |
| Google Drive | Your Google account | By hand with a real account |
| Yandex.Disk | Your Yandex account | Against a simulated service only |
| Your own server | Password or SSH key, over SFTP | Against OpenSSH with a key |

If something does not work with your service, please [open an issue](https://github.com/whiterabbit74/cloudtray/issues/new/choose).

## Connecting drives and servers

**Google Drive.** Google requires a client ID of your own:

1. In the [Google Cloud console](https://console.cloud.google.com/apis/credentials) create a project, enable the **Google Drive API** and create an OAuth client ID of type **Desktop app**.
2. On the **Audience** page add yourself as a test user. While the app is in testing, the sign-in expires after 7 days. To avoid that, publish the app there; Google requires the addresses of a home page and a privacy policy on the **Branding** page first.
3. In Cloudtray choose **Add Storage ▸ Google Drive**, enter the client ID and client secret, and press **Sign In…**.

Google documents are downloaded as Office files. “Shared with me” is not shown.

**Yandex.Disk.** Create an application at [oauth.yandex.com](https://oauth.yandex.com/client/new) for web services with the redirect URI `http://127.0.0.1:52847/` and the Yandex.Disk REST API rights to read and write the whole disk. Enter its client ID in Cloudtray and press **Sign In…**.

**SFTP.** Enter the address and user name, and choose a password or an SSH key. Settings in `~/.ssh/config` apply. The first time, Cloudtray shows the server's fingerprint and asks; when the key changes later, it refuses to connect. There is no trash on a server: deleting is final. Sign-in with one-time codes is not supported.

## Disks in Finder

Right-click a storage and choose **Show as Disk in Finder**. It appears in Finder's sidebar, and every program can open and save files on it. Ejecting it in Finder turns it off again.

- The disk is there while Cloudtray runs, and comes back when it starts.
- No system extension is needed: Cloudtray runs a WebDAV server that only this Mac can reach, with a new random password every time, and macOS connects to it.
- Finder does not show the free space of these disks, because macOS 27 hangs when a WebDAV disk reports it. Look at it in Cloudtray.
- Changes made elsewhere appear after about 10 seconds. Google documents show a size of 0 until they are opened.
- `.DS_Store` and `._` files never reach the storage.
- Object stores cannot rename: moving a big folder copies it first and takes time.

## For object storage

Besides files and folders, S3 and OSS storages have:

- versions and delete markers, with restore;
- temporary links to files, with an expiry time;
- content type, cache headers, metadata, tags and storage class, all editable;
- bucket settings: versioning, lifecycle, CORS, policy, ACL and encryption;
- unfinished multipart uploads, to review and remove;
- smooth lists in buckets with 50,000 objects and more, and a filter that runs on the server.

**File ▸ Export Connections…** moves all storages to another Mac in one file. Secret keys are included only if you set a passphrase.

## Keyboard shortcuts

| | |
|---|---|
| ⌘1 / ⌘2 / ⌘3 | Icons / list / columns |
| ⌘[ / ⌘] / ⌘↑ | Back / forward / enclosing folder |
| Space | Preview |
| ⇧⌘N / ⇧⌘U / ⌥⌘D | New folder / upload / download |
| ⌘⌫ | Delete |
| ⌥⌘A / ⌥⌘V | All files / versions |
| ⌥⌘I / ⌥⌘T | Inspector / transfers |
| ⇧⌘H | All storages |
| ⌘N / ⌥⌘N | New window / new window with this connection |

## AI access (MCP)

Cloudtray includes a [Model Context Protocol](https://modelcontextprotocol.io) server, so AI tools can browse and read your object storage through your saved accounts. It is the same app binary started with the `mcp` subcommand; it runs headless over stdio and needs no extra installation.

**1. Enable an account.** Accounts are **off** by default. In the account editor (or **Settings → MCP**) set *AI access via MCP* to **Read-only** or **Read & write**.

**2. Add the server to your client.** The exact commands, with the path of your copy of the app, are in **Settings → MCP** with copy buttons.

```bash
# Claude Code
claude mcp add cloudtray -- "/Applications/Cloudtray.app/Contents/MacOS/Cloudtray" mcp
```

```toml
# Codex (~/.codex/config.toml)
[mcp_servers.cloudtray]
command = "/Applications/Cloudtray.app/Contents/MacOS/Cloudtray"
args = ["mcp"]
```

```json
{
  "mcpServers": {
    "cloudtray": {
      "command": "/Applications/Cloudtray.app/Contents/MacOS/Cloudtray",
      "args": ["mcp"]
    }
  }
}
```

The JSON form works for Claude Desktop (`claude_desktop_config.json`) and most other MCP clients. Add `--read-only` after `mcp` to cap every account at read-only, or `--profile "<account name>"` to choose a default account.

**Tools**

| Tool | Access | What it does |
|---|---|---|
| `list_connections` | read | Accounts enabled for AI access (name, provider, endpoint, region, access level — never secrets) |
| `list_buckets` | read | Buckets with creation date and region |
| `list_objects` | read | One page of objects and folders under a prefix (`delimiter`, `continuation_token`, up to 1,000 entries) |
| `head_object` | read | Size, ETag, dates, content type, storage class, encryption, user metadata |
| `read_object_text` | read | A byte range of a text/JSON object (up to 256 KiB per call); binary objects are refused |
| `object_versions` | read | Versions and delete markers under a prefix |
| `put_text_object` | read & write | Create or replace a UTF-8 text object (up to 1 MiB) |
| `delete_objects` | read & write | Delete up to 100 objects by exact key (no prefixes or wildcards) |
| `copy_object` | read & write | Server-side copy of one object |
| `presign_url` | read & write | Time-limited download link (treated as write-level, because it grants access outside the app) |

**Safety model**

- Consent is per account and **enforced by the app**: disabled accounts are invisible, read-only accounts get a storage client that refuses every write before a request is sent, and an account's own read-only flag (or `--read-only`) caps AI access. Changes in the app apply to running AI clients immediately.
- Hard limits: at most 1,000 entries per listing call, 256 KiB of text per read, 1 MiB per write, 100 keys per delete, a 30-second timeout per call, and results capped at 256 KB (pages shrink rather than skip data).
- Secrets stay in the Keychain and are never sent to the client or logged. Every tool call (time, account, tool, bucket/key arguments, duration, error — never object contents) is appended to `~/Library/Application Support/Cloudtray/mcp-audit.jsonl`.
- Only protocol messages are written to standard output; the server exits when the client closes the connection.

## Building from source

Requirements: macOS 14+, Xcode 16 or later (Swift 6). No third-party packages.

```bash
git clone https://github.com/whiterabbit74/cloudtray.git
cd cloudtray
xcrun swift build                         # debug build
xcrun swift test --skip IntegrationTests  # unit tests
scripts/build-app.sh --open               # build, install to /Applications and launch
```

`scripts/build-app.sh` signs with the maintainer's certificate; set `CLOUDTRAY_SIGN_IDENTITY` to one of yours (`security find-identity -v -p codesigning`). The integration tests against MinIO and the reference vectors for the signatures are described in [CONTRIBUTING.md](CONTRIBUTING.md).

## Architecture

```
Cloudtray (SwiftUI + AppKit app; `Cloudtray mcp` runs the MCP server headless)
 └─ CloudtrayKit   accounts & Keychain, credential import, connection export, provider descriptors, navigation, previews and text saving, transfer queue, disks for Finder, MCP server and tools
     ├─ StorageKit   URLSession transport, retries & clock skew, S3/OSS dialects, Google Drive, Yandex.Disk, SFTP, XML, listing, multipart & download engines
     │   └─ StorageSigning   AWS SigV4, OSS V4/V1, presigning (pure, no I/O)
     └─ Decompression   streaming gzip (RFC 1952) and Zstandard (RFC 8878) decoders, encoders for saving edits (pure, no I/O)
```

- **Providers:** every service implements `ObjectStorage` and tells what it can do in `StorageCapabilities.features`; `ProviderDescriptor` says how it is presented and signed in to. The interface asks for features and never for service names, so a new service needs a client and a descriptor.
- **S3 and OSS dialects:** one client implements every operation; a dialect supplies what differs (signing, addressing, header prefixes, storage classes, copy limits, ACL format).
- **Bounded everything:** XML parsing rejects DTDs and limits size and depth; in-memory bodies are capped; uploads keep at most a fixed amount of part data in memory; downloads stream to disk with `pwrite`. Previews decode a bounded window (64 KiB in the inspector, 8 MiB at a time and at most 64 MiB in the preview window); gzip headers are capped at 128 KB, a stream that reads 64 MiB without producing output is stopped, and JSON indenting is limited in depth and growth.
- **Resilience:** retries with exponential backoff and full jitter on throttling and 5xx, automatic clock-skew correction, bucket-region discovery with re-signing, and cancellation that reaches the network task.
- **Concurrency safety:** Swift 6 strict concurrency, actors for shared state and small unfair locks only on hot paths.

## Contributing

Contributions are welcome: see [CONTRIBUTING.md](CONTRIBUTING.md). Please report security issues privately, as described in [SECURITY.md](SECURITY.md).

## Credits and license

Cloudtray is a fork of [CcinnBucket](https://github.com/whiteCcinn/ccinnbucket) by whiteCcinn. The S3 and OSS engine, the previews and the MCP server are that author's work. Cloudtray adds drives and servers, disks in Finder, the folder view of all storages, and drag and drop between them.

[MIT](LICENSE). Product names are trademarks of their owners; this project is not affiliated with or endorsed by any of them.
