# Distribution notes

What applies to giving Paperless Sync to other people outside the Mac App Store. These are engineering
notes, not legal advice.

## License (GPL-3.0-only)

- `scripts/build-app.sh` copies `LICENSE` into `Paperless Sync.app/Contents/Resources`, and the release
  workflow also attaches it to each release.
- **Settings → About** shows the copyright line, the no-warranty statement, the license and a source link.
- The corresponding source of a release binary is the Git tag it was built from, offered beside the binary
  on the same release page (GPL section 6d). Keep the tag and repository public for as long as the binary is.
  If you hand a build to someone any other way, give them the matching source too.
- The package has no third-party dependencies, so there are no other license notices to ship.

## Release notes

Each user-visible change gets an entry under `## Unreleased` in `CHANGELOG.md`. The release commit renames
that heading to `## X.Y.Z - YYYY-MM-DD`. The release workflow puts that section at the top of the GitHub
release notes, above GitHub's generated list, and stops before building if the section is missing or empty.

## CI gate

The release workflow builds nothing until `scripts/require-ci.sh` confirms that the tagged commit is on
`main` and that its CI run there passed with every job run. It waits while CI is queued or running. A
failed, cancelled, missing or docs-only run stops the release. To recover, re-run the CI run (or start CI
by hand on `main` while it still points at the tagged commit), then re-run the release workflow.

## Signing and notarization

Release builds are ad-hoc signed with the hardened runtime and are not notarized. Users must allow the app
in System Settings → Privacy & Security. A Developer ID build needs a paid Apple Developer Program
membership; see the notes at the top of `scripts/build-app.sh`.

## Encryption and export

The app implements no encryption algorithm of its own. It uses the operating system's TLS (URLSession),
Keychain and CryptoKit SHA-256 hashing. No App Store export declaration applies to GitHub distribution.
Whether any other export rule applies where you are is the publisher's call.

## GitHub API

The update check is one unauthenticated request to the public releases endpoint, made only when the user
asks. GitHub requires a `User-Agent` (the app sends `PaperlessSync`) and limits unauthenticated requests
per IP address; the app reports the limit and does not retry on its own. Use is subject to GitHub's Terms
of Service.

## Names and artwork

"Paperless-ngx" is used only to say which server the app works with, next to a statement that the project
does not endorse it. The app does not use the Paperless-ngx logo. The app icon is AI-generated artwork.
Toolbar and sidebar symbols are Apple's SF Symbols, used inside the app's interface only.
