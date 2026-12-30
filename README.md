<p align="center">
  <img src="docs/images/icon.png" width="128" alt="Paperless Sync app icon">
</p>

<h1 align="center">Paperless Sync</h1>

**Drop a file in a folder. It shows up in Paperless-ngx.**

Paperless Sync is a small macOS menu bar app that watches the folders you choose and sends every new
document to your [Paperless-ngx](https://docs.paperless-ngx.com/) server, tagged and ready to search.
Point your scanner at a folder, save a PDF from your browser, or drag in a photo of a receipt.
Paperless Sync does the rest, quietly, in the background.

![Upload history in Paperless Sync](docs/images/history.png)

> Paperless Sync is an independent project. It is not affiliated with, endorsed by, or sponsored by the
> Paperless-ngx project. "Paperless-ngx" is named only to describe the server this app uploads to.

## Why you might want it

Paperless-ngx is a great home for your documents, but getting files into it usually means opening a
browser, dragging them in, and remembering what you already uploaded. Paperless-ngx's own consume folder
needs to live on the server. Paperless Sync fills the gap for the files that start life on your Mac.

- **Set it and forget it.** Choose your folders once. New files are picked up within seconds.
- **It never loses a file.** Uploads are queued on disk, so a closed laptop lid, a dropped connection or
  a server restart only delays things. Everything is retried automatically.
- **It never deletes a file before Paperless has it.** If you ask it to move or trash originals after
  upload, it waits until your server confirms the document was actually stored.
  If the server finishes a file without saying which document it became (split or collated scans), the
  original stays where it is.
- **No double uploads.** Files are fingerprinted, so a document you already sent is recognized and
  skipped, even if you renamed it.
- **It stays out of the way.** It lives in the menu bar, pauses itself on Low Power Mode or when the
  network is down, and stops when you tell it to.

## Features

**Folder watching**
- Watch any number of folders, including their sub-folders
- Waits until a file has finished being written before uploading it, so half-saved scans are never sent;
  unfinished browser downloads (`.crdownload`, `.opdownload`, `.download`) are always skipped
- One **What to Upload** pane with a switch per kind of file: PDF, images (JPEG, PNG, GIF, TIFF, WebP, BMP,
  HEIC), word processing, spreadsheets (CSV included), presentations, and text and Markdown. Paperless-ngx
  reads office files through its optional Tika add-on; CSV, text and Markdown need no add-on. A file whose
  contents show a different kind from its name is uploaded only when both kinds are on
- Always-skip switches for temporary files, system files and developer folders, plus your own rules by
  extension, folder or filename. **Preview Changes** shows which files would start or stop uploading before
  you apply anything
- Files that iCloud Drive or another cloud provider has not downloaded yet are left alone, so
  scanning never forces a download; they are picked up once they are on the Mac
- Folders on drives that are not mounted are remembered and never lose their history

**Organizing**
- Turn folder names into Paperless tags automatically (`Scans/Taxes/2025` can become the tags
  *Scans*, *Taxes*, *2025*)
- Rules that set tags, correspondents and document types from folder or filename patterns

**Reliable uploading**
- Token or username and password sign-in, an optional second server address for when you are away
  from home, custom headers, self-signed certificate support (for the host and port of an `https://` Primary URL only; a configured pin takes precedence) and certificate pinning (by certificate or public-key fingerprint)
- Automatic retry with back-off, and a circuit breaker that stops hammering a server that is down
- When the server is simply unreachable, uploads wait quietly instead of counting as failures
- Optional post-upload action: keep the original, move it to an archive folder, or move it to the Trash

**See what is happening**
- A history of every file with its status, a link that opens the finished document in Paperless, and a
  built-in preview
- Exclude failed or skipped files from History, one or several at once, so they are never tried again, even
  after they change. **Excluded by You** lists them all and puts any of them back in the queue. Your originals
  are not touched. The exclusion follows the file's location: a file you rename or move counts as a new one, and
  a new file saved under an excluded name stays excluded, but shows up in History again
- **Preview Upload** shows exactly which tags, correspondent and server a file would get, before it goes
- Stats for queue age, retries and server reachability
- Notifications for failures that need your attention
- An optional Dock icon (**Show in Dock**, off by default) that opens the main window, for when the menu
  bar icon is hidden
- Start at login, database backup and restore, and a diagnostics export for bug reports

**Private by design**
- Credentials live in the macOS Keychain, never in plain preference files. They are in your login
  keychain, so a Time Machine restore or Migration Assistant can carry them to another Mac
- Your documents go only to the server you configure. There is no telemetry; the only other service contacted is GitHub, for update checks you start
- Diagnostics exports redact file names, folder names and server addresses
- **Settings → About → Check for Updates** asks GitHub for the latest release, only when you press it.
  GitHub sees your IP address; no account, file or settings data is sent. Nothing is downloaded or installed

## Getting started

Each [release](https://github.com/lightningdocfd/paperless-sync/releases) has a zipped app with a SHA-256
checksum. It is ad-hoc signed and not notarized, so macOS Gatekeeper will block the first launch.
Try to open it once, then choose **Open Anyway** in System Settings → Privacy & Security, or build it
yourself from source as below. The executable is
stripped of local symbols; each release also ships a `.dSYM.zip` for reading crash reports.

**You need:** a Mac running macOS 15 or later, Xcode 16 or later (or its command-line tools), and a
Paperless-ngx server with an API token (create one under your profile in Paperless-ngx).

```bash
git clone https://github.com/lightningdocfd/paperless-sync.git
cd paperless-sync
./scripts/build-app.sh
open "build/Paperless Sync.app"
```

Set `OPTIMIZE_FOR_SIZE=1` before `./scripts/build-app.sh` to build with `-Osize` for a smaller binary (off by default).

To install it into `/Applications` (it asks for your password so the app can be owned by root):

```bash
./scripts/install-app.sh
```

Then:

1. Click the Paperless Sync icon in the menu bar and open **Settings**. To keep an icon in the Dock as
   well, turn on **Show in Dock** under **Connection → Startup**.
2. On **Connection**, enter your Paperless-ngx address and API token, then press **Test Connection**.
3. On **Sync Rules**, add the folders to watch.
4. Drop a file into one of them and watch it appear under **History**.

macOS will ask for permission the first time a folder is used. Pick folders with the folder chooser in
Settings. If a protected folder cannot be read, grant Paperless Sync access in
System Settings → Privacy & Security.

### Good to know

- Use `https://`. Over plain `http://` your token travels unencrypted, so Paperless Sync refuses to send
  it to a non-local `http://` server unless you explicitly allow that in Settings.
- Behind a single sign-on proxy such as Authentik? See [docs/paperless-behind-sso.md](docs/paperless-behind-sso.md).
- When you add a folder that already contains files, Paperless Sync asks once whether to upload the
  existing files or only new ones from now on.
  A subfolder moved in later counts as new, including while the app is closed.
- Removing a watch folder drops its files that are still waiting to upload from the queue, except those
  also inside another watch folder. Uploads already started are still finished, including the After Upload
  action. No file is deleted or moved by the removal itself. A file you excluded in History stays
  excluded; to allow its uploads again, add its folder back first.
- It is a single-user app for one Mac. It does not browse or edit your library; the Paperless-ngx web
  interface does that.

## Contributing

Contributions are welcome, whether that is a bug report, a fix, a test, or an idea.

- **Found a bug?** Open an issue from the repository's **Issues** tab. Please include your macOS
  version, the app version, what you expected, and what happened. If you can, attach a diagnostics
  export from **Settings → Advanced → Export Diagnostics**. It redacts file names, folder names and
  server addresses, but skim it before sharing.
- **Have an idea?** Open an issue first so we can talk it through before you spend time on code.
- **Want to fix something?** Fork the repository, make your change on a branch, and open a pull
  request. Small, focused pull requests are easiest to review.
- **Security problem?** Please do not file it publicly. Use the repository's private vulnerability
  reporting (Security tab → Report a vulnerability).

Before you open a pull request, please make sure these pass:

```bash
swift build          # builds with zero warnings
swift test --no-parallel   # the full suite; suites share global state, so run serially
swiftlint lint --strict
```

New behavior should come with a test, and docs should change in the same pull request as the code.
Note that contributions are accepted under the project license below.

## For developers

Paperless Sync is a SwiftUI and Swift Package Manager app (Swift 6 language mode), using FSEvents for
file watching, SQLite for the durable upload queue and URLSession for networking.

- `Sources/PaperlessSyncApp/main.swift`: thin executable that calls `runPaperlessSyncApp()`
- `Sources/PaperlessSyncShared/`: logging, redaction, shared errors and the settings store, with no dependency on the other modules
- `Sources/PaperlessSyncCore/PaperlessSyncApp.swift`: SwiftUI app definition
- `Sources/PaperlessSyncCore/Utilities/`: sync engine, networking, persistence, monitoring, settings
- `Sources/PaperlessSyncCore/Views/`: SwiftUI views
- `Tests/PaperlessSyncTests/`: unit, integration and stress tests
- `docs/`: setup and distribution guides, README images and development notes

Useful commands: `swift run PaperlessSync` for a quick debug run, or `open -a Xcode .` to work in Xcode.
Use `./scripts/build-app.sh` for a real `.app` bundle, since menu bar behavior and notifications need
one.

## License

Paperless Sync is licensed under the GNU General Public License, version 3 only
(`GPL-3.0-only`); see [LICENSE](LICENSE). Copyright (C) Paperless Sync contributors.
The app and each release carry a copy of the license. The source for a release is the tag of the same
name. See [docs/distribution.md](docs/distribution.md) for signing, export and trademark notes.

The app icon (`Sources/PaperlessSyncCore/Resources/icon.png`) is AI-generated artwork.
