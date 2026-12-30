# Changelog

No publicly known vulnerability (CVE) has been reported in any release.

## 1.2.0 - 2026-12-29

- **Allow Self-Signed Certificates** now applies to the host and port of the Primary URL only, and only when it starts with `https://`. A Secondary URL on a different host or port needs a certificate macOS trusts, or one that matches the pinned fingerprint if pinning is on.
- Clearing History or deleting failed uploads no longer undoes the exclusion of a file whose upload failed just after you excluded it, and also takes it out of the failed count. The exclusion also stays with the file's location if the file or its folder is removed and later put back; a renamed or moved file still counts as a new one. Changing the connection settings, which retries all failures, no longer moves such a file back to pending.
- Removing a watch folder now removes its files that are still waiting to upload from the queue, so they are no longer uploaded, moved or trashed. Files also inside another watch folder stay queued. Uploads already started are still finished, and no file is deleted or changed by removing the folder. For a file in a removed folder, Allow Uploads Again in History now keeps it excluded and says to add its folder back first.
- With an After Upload action of move or trash, the original is kept when the server finishes a file without naming a document and holds no document matching it, as when Paperless-ngx splits a scan on barcodes or collates a double-sided scan. History shows why.
- The automatic rescan (after macOS drops file events, or when a full queue frees up) no longer queues the existing files you chose to skip. Files you chose to upload that a full queue refused are still queued once it has room, unless the app quits first.
- That rescan no longer queues files from a watch folder you removed when no other folder is left to watch.
- Restoring a backup rescans the watch folders from the backup's newest entry (or, for an empty queue, the backup file's date), so files added since the backup are queued again instead of being left behind. This includes files you excluded after the backup. The automatic scan does not go further back in a folder than when you added it, so files you skipped then stay skipped unless you ask for a rescan; files you chose to upload from a folder added after the backup, and still pending, are not found again.
- A file is no longer uploaded only because macOS treats its extension as another name for a supported type, so a Graphviz `.dot` file is not sent as a Word document. This applies to `.dot`, `.xlt`, `.pot`, `.pps` and the like; they upload only when their contents are a type that is on. Real Office templates, shows and workspaces with these extensions (including `.xlw`) are no longer uploaded either; save them as `.doc`, `.xls` or `.ppt`.
- `.text` files are still uploaded as plain text, and now follow the Text & Markdown switch instead of Other Types. If Other Types is off and Text & Markdown is on, they are now uploaded.
- Tag, correspondent and document type patterns with `*` or `?` that contain accented letters, such as `Café*`, now match accented file names (before, a typed `Café*` matched none of them), and ignore the case of accented letters. An unaccented letter before a wildcard no longer matches its accented form: `Cafe*` no longer matches `Café-invoice.pdf`, so use `Café*`, or `Caf*` for both. A pattern with more than 64 `*` or longer than 1,024 characters now matches nothing.
- Time the Mac spends asleep no longer counts toward the "Sync Stalled" warning.
- A stalled sync loop is now detected while a folder permission or monitor error is showing.
- Diagnostics exports no longer reveal custom header names or certificate fingerprints, and the Wi-Fi name is now hashed with a random value per export so it cannot be guessed from the hash.

## 1.1.1 - 2026-12-28

- Pressing Pause while a sync cycle is starting no longer lets that cycle upload a new batch.
- **Settings → About** shows the version, license, source, privacy and reporting links.
- **Check for Updates** compares with the latest GitHub release when you press it. Nothing is downloaded or installed.
- The app bundle and each release include the license.
- **Show in Dock** (Connection settings, off by default) adds a Dock icon that opens the main window, for Macs where the menu bar icon is not visible.
- The Archives and Audio & Video switches no longer turn off after going back to 1.0.3, saving a setting there and upgrading again.
- Preview Changes no longer reads files that are already uploaded or excluded in History, and lists paths relative to a watch folder that is a symbolic link.
- Restoring a backup clears the History selection and list, so an action cannot land on a different file that has the same row id in the backup.

## 1.1.0 - 2026-12-28

- **What to Upload** replaces the Exclusions pane: one switch per kind of file, presets, and a preview of which files would start or stop uploading. Changes take effect when you choose Apply, and are kept until then if you leave the pane. Existing exclusions are kept.
- Markdown, CSV, BMP and HEIC files are uploaded. If you watch a folder that holds code or notes, its `.md` and `.csv` files are now picked up; turn off Text & Markdown or Spreadsheets to keep them out. The After Upload action applies to these files too, so with Move to Trash or an archive folder the originals are moved once the server has them.
- A file with a missing or unusual extension follows the switch for what its contents are, so a scan saved without `.pdf` or `.tiff` is still uploaded. Turn off Other Types to skip these files.
- A file whose contents show a different kind from its name, such as a photo saved as `.pdf`, is uploaded only when both kinds are on.
- A Windows program named `.csv`, `.txt` or `.md` is refused.
- Switches for the new kinds of file are kept if you go back to 1.0.3, change a setting there and upgrade again.
- Files whose type the app cannot upload are left alone and no longer cause a failure notification. A program or script named as a document is still reported.
- A file an older version skipped as unsupported is uploaded before any After Upload action applies to it.
- Retry on a skipped duplicate no longer lets the After Upload action move the kept original.
- Turning a kind of file back on queues the files it had skipped the next time they are scanned.
- The Images switch covers `.tif` as well as `.tiff`.
- History can exclude failed and skipped files from uploads for good, one or several at once, and list or allow them again. Excluded files do not count towards the queue limit.
- A queued file replaced by a symbolic link, or moved behind a linked subfolder, is skipped instead of uploaded.
- The database schema moves from v13 to v14 on first launch; 1.0.3 cannot open it afterwards.

## 1.0.3 - 2026-12-25

- Files that iCloud Drive or another cloud provider has not downloaded yet are left alone and picked up once they are on the Mac, including after a relaunch.
- Unfinished browser downloads (`.crdownload`, `.opdownload`, `.download`) are always skipped.
- A subfolder moved into a watched folder counts as new, including while the app is closed.
- Certificate pinning also accepts a public-key fingerprint.
- Redirect login parameters and Cloudflare Access headers are kept out of the log.
- Less memory is used while hashing and uploading large files; the unused incoming-network entitlement is removed.

## 1.0.2 - 2026-12-16

- An upload cancelled by the watchdog counts as "server unreachable".
- Restoring a backup rejects file times stored in the wrong format.
- Every folder scan is tracked.

## 1.0.1 - 2026-12-15

- A reliability and privacy release fixing 19 issues from a code audit. Upload safety, restore, folder monitoring, and log redaction are all affected.
- The database schema moves from v11 to v13 on first launch; 1.0.0 cannot open it afterwards.
- Full notes: https://github.com/lightningdocfd/paperless-sync/releases/tag/v1.0.1

## 1.0.0 - 2026-12-12

- First release: watches chosen folders and uploads new documents to a Paperless-ngx server.
