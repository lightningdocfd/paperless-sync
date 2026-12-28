# Changelog

No publicly known vulnerability (CVE) has been reported in any release.

## Unreleased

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
