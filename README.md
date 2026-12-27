<p align="center">
  <img src="docs/images/icon.png" width="128" height="128" alt="Cloudtray icon">
</p>

<h1 align="center">Cloudtray</h1>

<p align="center">
  <b>All your storages as folders in one native macOS app: Amazon S3 and S3-compatible services, Alibaba Cloud OSS, Google Drive, Yandex.Disk and your own servers over SFTP.</b><br>
  Drag files between them and Finder, see how much space is left, and show any of them as a disk in Finder.
</p>

<p align="center">
  <img src="https://img.shields.io/badge/macOS-14%2B-blue" alt="macOS 14+">
  <img src="https://img.shields.io/badge/S3%20%7C%20OSS-SigV4%20%C2%B7%20OSS4-0284c7" alt="S3 and OSS">
  <img src="https://img.shields.io/badge/MCP-server-8a2be2" alt="MCP server">
  <img src="https://img.shields.io/badge/Swift-6-orange" alt="Swift 6">
  <a href="LICENSE"><img src="https://img.shields.io/badge/license-MIT-lightgrey" alt="MIT license"></a>
</p>

<p align="center">
  English · <a href="README.zh-CN.md">简体中文</a>
</p>

<p align="center">
  <img src="docs/screenshots/home-light.png" alt="The home screen: every storage is a folder" width="900">
</p>

> Cloudtray is a private fork of [CcinnBucket](https://github.com/whiteCcinn/ccinnbucket) by whiteCcinn (MIT). The object storage engine, previews and MCP server are the author's work.

## Why Cloudtray?

Object storage tools tend to be web consoles, command-line tools or cross-platform apps that treat Alibaba Cloud OSS as an afterthought. Cloudtray is a native SwiftUI/AppKit app with its **own signing and storage stack** — AWS Signature V4, OSS Signature V4 (`OSS4-HMAC-SHA256`) and the legacy OSS V1 signature — written from scratch and verified byte for byte against the official SDKs. One interface works for Amazon S3, MinIO, Cloudflare R2, Ceph RGW, Wasabi, Tencent COS (S3 API) and Alibaba Cloud OSS. No Electron, no bundled runtimes, no telemetry, no third-party dependencies.

## Features

- **Storages are folders** — the home screen shows every storage as a folder; open one and everything inside is folders and files too. The sidebar has the complete tree, so any place is one click away. View as icons, list or columns (⌘1 / ⌘2 / ⌘3).
- **Drag and drop everywhere** — between folders, between storages, and to and from Finder. Inside one storage dragging moves, between storages it copies; hold ⌥ to copy. Nothing is replaced without asking.
- **Cloud drives and servers** — Google Drive, Yandex.Disk and any server you can reach with SSH (SFTP). See [Connecting drives and servers](#connecting-drives-and-servers).
- **Space at a glance** — used, free and total space on the home screen, in the sidebar and in the status bar. Object stores have no limit, so only the used space is shown there.
- **Disks in Finder** *(optional, per storage)* — see [Disks in Finder](#disks-in-finder).
- **Every common provider** — Amazon S3 (virtual-hosted or path-style, automatic bucket-region discovery, STS session tokens), S3-compatible services with custom endpoints, and the native Alibaba Cloud OSS API (public, internal and accelerate endpoints, custom domains, OSS V4 or V1 signatures).
- **Huge buckets stay smooth** — prefix/folder navigation with breadcrumbs and back/forward, ListObjectsV2 paging with continuation tokens (automatic V1 fallback for older servers), a virtualised table that scrolls through 50,000+ objects, server-side prefix filter, sorting and multi-select.
- **List or Finder-style columns** — switch with the toolbar or **View ▸ as List / as Columns** (⌘2 / ⌘3). Column view keeps every folder on the path on screen: select a folder to open it in the next column, use ← → ↑ ↓ to walk the tree, and every column pages through big folders on its own. Moving between columns reuses what is already listed, so there is no re-listing and no flicker.
- **All Files, newest first** — **All Files** (next to Objects and Versions, or **Object ▸ Show All Files** ⌥⌘A, or **Show All Files** on a folder) lists every file below the current folder, at any depth, in one list sorted by last-modified date. Find what changed in a period without opening each subfolder. Each row shows its path below the folder. Listing continues by itself up to 100,000 files, with progress and Stop (**Load All** lists the rest). The filter narrows by path (`2024/06`), and every object action works on the rows. **Show in Enclosing Folder** jumps to a file's folder with the file selected.
- **Inspector and previews** — size, ETag, dates, storage class, content type, cache headers, user metadata, tags, version and encryption. Text, indented JSON, the first lines of gzip and Zstandard objects, images, PDF and anything QuickLook understands; **Preview** opens the full preview window.
- **gzip and Zstandard, any size** — `.gz` and `.zst`/`.zstd` objects are decompressed while they stream from the start of the object, with live progress (downloaded and decompressed bytes); **Show More** continues where it stopped. JSON inside (`bids.json.gz`) is indented. Select and copy any text, or **Copy All** the exact stored text. Decoders written from scratch in Swift (RFC 1952 and RFC 8878), fuzz-tested and checked against the real `gzip` and `zstd` tools.
- **Edit text in place** *(writable accounts)* — fix a config or a JSON file in the preview window. Saving asks twice, shows the size change, warns about invalid JSON, compresses again as gzip or Zstandard, keeps headers, metadata, storage class, encryption and tags, and refuses if the object changed since you opened it. Minified JSON is edited indented and saved minified again.
- **Edit metadata and tags** — change content type, cache headers, user metadata, storage class and tags; header changes use a server-side self-copy (multipart copy for big objects) that keeps everything you did not change.
- **Transfers built for multi-GB files** — drag and drop files and folders, memory-bounded parallel multipart uploads with configurable part size, pause / resume / cancel (cancel aborts the multipart upload), resumable parallel ranged downloads into a partial file that is renamed only when complete, and a transfer queue with per-job and aggregate throughput.
- **Everyday operations** — create folders, rename, copy and move (server-side; multipart copy above 5 GiB on S3 and 1 GiB on OSS), batch delete with a confirmation that states the object count, presigned links with an expiry picker, versions and delete markers with restore, and incomplete multipart uploads you can review and abort.
- **Bucket settings** — versioning (enable/suspend), lifecycle, CORS, bucket policy, ACL and default encryption, shown as readable summaries plus the raw document.
- **Multiple windows** — every window has its own connection, so you can browse different accounts side by side or keep two views of the same account. **File ▸ New Cloudtray Window** (⌘N) opens the account screen. **New Window with This Connection** (⌥⌘N), also on the **New Window** toolbar button, connects another window to the current account with the same credentials, even when the account is not saved. **Open in New Window** in a saved account's context menu connects a new window to that account. Closing a window disconnects only that window.
- **Move to a new Mac in one step** — **File ▸ Export Connections…** saves every connection (with its OSS options, colours, favourites, read-only and AI access settings) and your preferences to one file; secret keys are included only with a passphrase (AES-256-GCM, PBKDF2-SHA256 with 600,000 rounds). On the new Mac, **Import Connections…** shows what will be added and imports everything with one click.
- **Safe by design** — secret keys and session tokens live only in the macOS Keychain; per-account **read-only mode** refuses every change below the user interface; destructive actions always ask first; credentials from `~/.aws`, `~/.alibabacloud`, `~/.ossutilconfig` and `~/.aliyun/config.json` can be imported read-only.
- **AI access over MCP** *(opt-in)* — a built-in Model Context Protocol server lets Claude Code, Codex, Claude Desktop and other MCP clients list buckets and read objects through the accounts you enable. See [MCP server](#mcp-server--ai-access).

## Supported services

| Service | API | Signature | Tested |
|---|---|---|---|
| Amazon S3 | S3 REST | AWS SigV4 (header and presigned) | ✅ AWS-documented SigV4 examples and botocore-generated vectors |
| MinIO | S3 REST | AWS SigV4 | ✅ Live integration suite (MinIO RELEASE.2025-07-23) |
| Cloudflare R2, Ceph RGW, Wasabi, Tencent COS (S3 API), other S3-compatible | S3 REST | AWS SigV4 | Presets; same code path as MinIO |
| Google Drive | Drive API v3 | OAuth 2.0 with PKCE | Simulated service only |
| Yandex.Disk | Disk REST API | OAuth 2.0 with PKCE | Simulated service only |
| Your own server | SFTP through the system's `ssh` | Password or SSH key | ✅ Live against OpenSSH with a key |
| Alibaba Cloud OSS | OSS REST | `OSS4-HMAC-SHA256` (V4), HMAC-SHA1 (V1) | ✅ Vectors from `alibabacloud-oss-v2` (cross-checked with `oss2`) and `oss2`; request-construction tests. Not exercised against a live OSS endpoint in CI. |

Cloudtray runs on **macOS 14 Sonoma or later** (Apple silicon and Intel).

## Screenshots

![Inside a storage: the full tree on the left, folders and files as icons](docs/screenshots/icons-light.png)

The pictures below were made before the new home screen and sidebar; the features they show are the same.

| Column view | A 172 MB gzip log, decompressed while it streams |
|---|---|
| ![Column view](docs/screenshots/columns-light.png) | ![Compressed preview](docs/screenshots/compressed-preview-light.png) |
| **50,000 objects, fully loaded** | **Multipart upload in the transfer queue** |
| ![Large listing](docs/screenshots/large-light.png) | ![Transfers](docs/screenshots/transfers-light.png) |
| **Accounts and providers** | **Versions and delete markers** |
| ![Accounts](docs/screenshots/accounts-light.png) | ![Versions](docs/screenshots/versions-dark.png) |
| **Text preview** | **Inspector in dark mode** |
| ![Preview](docs/screenshots/preview-dark.png) | ![Inspector](docs/screenshots/browser-dark.png) |
| **Editing metadata, storage class and tags** | **Presigned links** |
| ![Edit metadata](docs/screenshots/edit-light.png) | ![Share link](docs/screenshots/share-light.png) |
| **Incomplete multipart uploads** | **Settings → MCP** |
| ![Incomplete uploads](docs/screenshots/uploads-dark.png) | ![MCP settings](docs/screenshots/mcp-settings-light.png) |

## Installation

There are no releases of this fork: [build it from source](#building-from-source). `scripts/build-app.sh` puts the app into `/Applications`.

### Updating

> Updates are turned off in this build (`UpdateController.isEnabled`): the author's releases would replace local changes. With them turned on:

Choose **Cloudtray → Check for Updates…**. If a newer release exists, Cloudtray shows what's new. **Download & Open** saves the disk image to your Downloads folder, checks it against the release's `SHA256SUMS.txt`, and opens it. Quit Cloudtray, then drag the new version onto **Applications**.

Cloudtray also checks quietly once a day; turn this off in **Settings → General → Updates**. The check contacts only GitHub's public releases API, and you can **Skip This Version**.

The project page, release notes and issue tracker are also in the **Help** menu and the About window.

## Quick start

1. Click **Add Storage**, pick a service, and enter the endpoint (if needed), region and access key. Or click **Import from CLI Config…**, or **Import Connections…** to bring everything over from another Mac.
2. Press **Test** to list your buckets, then **Save & Connect**.
3. Double-click folders to open them, press **Space** to preview, drag files in and out.

Useful shortcuts: **⌘[ / ⌘]** back/forward · **⌘↑** enclosing folder · **⌘R** refresh · **⇧⌘N** new folder · **⇧⌘U** upload · **⌥⌘D** download · **⌘⌫** delete · **⌥⌘A** all files · **⌥⌘V** versions · **⌥⌘I** inspector · **⌥⌘T** transfers · **⇧⌘D** disconnect · **⌘N** new window · **⌥⌘N** new window with this connection · **⌘1 / ⌘2 / ⌘3** icons / list / columns · **⇧⌘H** all storages · **⌘S** save an edited preview.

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

## MCP server / AI access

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
xcrun swift build                          # debug build
xcrun swift test --skip IntegrationTests   # unit tests
scripts/build-app.sh --open          # build, install to /Applications and launch
scripts/package-release.sh 1.0.0     # universal .app, .zip, .dmg and checksums in dist/
```

### Integration tests against MinIO

Docker is required. The script starts a MinIO container bound to `127.0.0.1:19900` and seeds a demo tree, a bucket with 50,000 objects, unicode and special-character keys, a versioned bucket and an incomplete multipart upload:

```bash
eval "$(scripts/storage-up.sh)"   # exports CLOUDTRAY_IT_* variables
swift build                       # the MCP test drives the built binary
swift test --filter IntegrationTests
scripts/storage-down.sh
```

The suite covers paging through 50,000 keys, V1 listing, special keys, 300 MiB multipart round trips, pause/resume and abort, gzip-encoded objects, versions, settings, clock-skew and region correction, presigned links and a full MCP session against the built binary. Never point it at a real cloud account.

The MCP tests use two variables that are **for tests only**: `CLOUDTRAY_ACCOUNTS_DIR` (read accounts from another folder) and `CLOUDTRAY_TEST_INSECURE_SECRETS` (secrets from a JSON string instead of the Keychain). Never use them with real credentials.

Signature tests use reference vectors produced by the official SDKs (`scripts/vectors/generate_signing_vectors.py`, run in a throw-away virtualenv; the SDKs are not project dependencies).

Codec tests decode fixtures made with the real `gzip` and `zstd` tools (`scripts/vectors/make-decompression-fixtures.sh`; `manifest.json` records each file's decoded size and SHA-256) with any chunking and output limit, truncate and mutate them at random, round-trip our encoders (through `gzip -d` and `zstd -d` too when they are installed), and decode 30 MiB in bounded time. Set `DECOMPRESSION_FUZZ_ITERATIONS` for a deeper local fuzz run.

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

Contributions are welcome! Please read [CONTRIBUTING.md](CONTRIBUTING.md), and report security issues privately as described in [SECURITY.md](SECURITY.md).

## License

[MIT](LICENSE) © 2026 whiteCcinn. Amazon S3 is a trademark of Amazon.com, Inc. or its affiliates; Alibaba Cloud and OSS are trademarks of Alibaba Group. MinIO, Cloudflare R2, Ceph, Wasabi and Tencent Cloud are trademarks of their respective owners, as are Google Drive and Yandex.Disk. This project is not affiliated with or endorsed by any of them.
