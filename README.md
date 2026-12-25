# Valkey.app

macOS menu-bar app for [Valkey](https://valkey.io) — the open-source Redis replacement.

Mimics [Postgres.app](https://postgresapp.com): run several Valkey servers side by side, each on its
own port, version and data directory, with its own live log. Valkey versions are installed from a signed
registry, so new Valkey releases don't need a new app release.

## Repository layout

| Path | What |
|------|------|
| `app/` | macOS app (Xcode project, SwiftUI sources, DMG script) |
| `registry/` | `registry.json` + signature, and tooling to build, package, sign and check Valkey versions |
| `website/` | valkey.app static site |
| `Artwork/` | logo and app icon sources |
| `.github/workflows/` | publish a Valkey version; deploy the website |

## Requirements

- macOS 13+
- Apple Silicon or Intel

## Install

Download `Valkey.dmg` from [valkey.app](https://valkey.app) or [Releases](https://github.com/alhassanaraouf/Valkey.app/releases/latest), open it and drag **Valkey.app** to `/Applications`. It isn't notarized yet, so allow it once on first launch ([steps](https://valkey.app/#install)).

Or with [Homebrew](https://brew.sh):

```sh
brew install --cask alhassanaraouf/tap/valkey
xattr -dr com.apple.quarantine /Applications/Valkey.app   # allow it once; not notarized yet
```

The cask lives in [alhassanaraouf/homebrew-tap](https://github.com/alhassanaraouf/homebrew-tap).

## Usage

- **Window** — sidebar lists servers (status, port, version); **+** / **−** add and remove servers,
  **Versions…** installs or removes Valkey versions. The detail pane has **Server Settings…**,
  **Connect…** (opens `valkey-cli` in Terminal), **Show in Finder**, **Start** / **Stop**, and the server's log.
- **New server** — pick any available version; it's downloaded on **Create Server** if not installed yet.
- **Server settings** — name, port and start-automatically can change any time (a running server restarts).
  The version can only move up to a newer installed version; older versions may not read newer data files.
- **Menu bar** — each server with Start/Stop, Connect and Show Data Directory; **Settings…**.
- **Dock** — the app is in the Dock while one of its windows is open and hides to the menu bar when
  they're all closed (it stays in the Dock if the menu-bar icon is turned off).
- **⌘Q** closes the windows and keeps Valkey (and your servers) running in the menu bar. To really quit,
  use **Quit** in the menu-bar menu or the Dock icon's menu. Without the menu-bar icon, ⌘Q quits.
- **Settings** (⌘,) — show in menu bar, open at login, and the terminal used by **Connect…**
  (any installed app that runs `.command` scripts: Terminal, iTerm2, Ghostty, …). Ghostty 1.3+ is
  driven through its AppleScript interface, which skips Ghostty's per-script "Allow" prompt; macOS asks
  once for permission to control Ghostty.
- Removing a server stops it but keeps its data directory. Quitting the app stops all servers gracefully.

- **Command line** — `valkey-app` does everything the UI does: servers, settings, users, modules, versions
  and app settings, with `--json` for scripts and AI agents. `valkey-app help` lists the commands, and
  [`app/CLI.md`](app/CLI.md) is the reference. Homebrew links it automatically. Otherwise run
  `/Applications/Valkey.app/Contents/MacOS/Valkey <command>`, or link that file as `valkey-app`.

Files, all under `~/Library/Application Support/Valkey/`:

- `Versions/<version>/bin/` — installed `valkey-server` / `valkey-cli`
- `var-<port>/` (default per server) — `valkey.conf` (from `app/Valkey/valkey.conf.default`), data files, `valkey.log`

## Version registry

The app reads `https://valkey.app/registry.json` plus `registry.json.sig`, kept in [`registry/`](registry/)
and deployed with the website.

```json
{
  "schemaVersion" : 1,
  "versions" : [
    {
      "version" : "9.1.2",
      "url" : "https://github.com/alhassanaraouf/Valkey.app/releases/download/valkey-9.1.2/valkey-9.1.2-macos-universal.tar.gz",
      "sha256" : "…",
      "size" : 3471939,
      "minimumMacOS" : "13.0",
      "published" : "2026-09-25"
    }
  ]
}
```

- `registry.json.sig` is an Ed25519 signature over the exact bytes of `registry.json`. The app only
  trusts the registry if it verifies against the public key in `app/Valkey/VersionStore.swift`, and only
  installs a download whose size and SHA-256 match its entry. Versions needing a newer macOS are hidden.
- Each package is a `.tar.gz` with `bin/valkey-server`, `bin/valkey-cli` (universal, signed) and Valkey's `COPYING`.
- To test against another registry: `defaults write app.valkey.Valkey registryURL http://127.0.0.1:8000/registry.json`.

### Modules

Official Valkey modules (JSON and Bloom so far) are listed under `modules` in the same signed registry
and turned on per server in **Server Settings → Modules**. The app starts the server with `--loadmodule`
for each, and refuses to start it if an enabled module isn't installed, since data saved with a module
won't load without it.

- Each build lists the Valkey minor lines it was tested with (`valkey`) and the architectures it contains;
  the app offers only matching builds. Some modules need different builds per line (Bloom has one for 8.0).
- Installed builds live in `~/Library/Application Support/Valkey/Modules/<id>/`.
- Publish with the **Publish module** workflow (module + version). `registry/scripts/package-module.sh`
  builds a universal `.dylib` hermetically (`hermetic.cmake` keeps Homebrew packages out), then
  `registry/scripts/check-module.sh` runs it against the newest registry Valkey of every claimed line —
  startup must finish within 10s (an incompatible module can hang), module commands must work, and
  module data must survive a restart — before anything is uploaded.

### Tracking upstream releases

[Check upstream releases](.github/workflows/check-releases.yml) runs daily at 06:17 UTC or manually
from Actions against the default branch. It updates one bot issue with upstream links and manual publish
workflows, closes it when caught up and reopens it for new gaps. It never publishes or needs signing keys.

For Valkey, it checks every stable patch from the first packaged version on each registered minor line
and every release on newer lines. For JSON, Bloom and Search it checks versions newer than each module's
highest packaged version, counting build variants once. Drafts, prereleases and non-release tags are ignored.

Run `python3 registry/scripts/check_releases.py` with authenticated GitHub CLI for a read-only preview.
Run `python3 -B registry/scripts/test_check_releases.py` for offline tests.

### Publishing a Valkey version

Run the **Publish Valkey version** workflow (Actions → Run workflow) with e.g. `9.1.3`. It:

1. builds arm64 + x86_64 from source verified against [valkey-io/valkey-hashes](https://github.com/valkey-io/valkey-hashes)
   (`registry/scripts/package-valkey.sh`),
2. uploads the package to the GitHub release `valkey-<version>`,
3. adds it to `registry/registry.json`, signs it, verifies the signature and commits both files,
4. redeploys the website so the new version is live.

It needs the repository secret `VALKEY_REGISTRY_PRIVATE_KEY` (contents of the private key file).

Locally, the same steps are:

```bash
registry/scripts/package-valkey.sh 9.1.3
swift registry/scripts/registry.swift add registry/registry.json 9.1.3 <release-asset-url> registry/dist/valkey-9.1.3-macos-universal.tar.gz
VALKEY_REGISTRY_PRIVATE_KEY=$(cat ~/.config/valkey-app/registry-signing-key) swift registry/scripts/registry.swift sign registry/registry.json
```

**Signing key.** Generated with `swift registry/scripts/registry.swift keygen <file>`, which writes the private key
to `<file>` (mode 600) and prints the public key for `VersionStore.releaseKey`. Keep the private key out of
the repo; anyone holding it can publish binaries the app will install. If it leaks, generate a new pair,
update `releaseKey`, re-sign the registry and ship an app update.

## App updates

Valkey.app 1.2+ updates itself with [Sparkle](https://sparkle-project.org). It checks the feed
`https://valkey.app/appcast.xml` ([`website/appcast.xml`](website/appcast.xml)) daily, or on demand via
**Check for Updates…** (app menu, menu-bar menu, Settings). **Settings → Updates** turns the daily check on or off.

- When an update is found, Sparkle shows its release notes and asks before downloading (**Install Update**,
  then **Install and Relaunch**); silent auto-install is disabled. A background check never takes focus, so
  keystrokes meant for another app can't accept it; the Dock icon bounces instead.
- The download must carry an Ed25519 signature from the same key as the Valkey registry (`SUPublicEDKey`).
  Sparkle replaces the app in place and relaunches it; servers that were running are stopped gracefully and
  started again.
- To test against a local feed: `defaults write app.valkey.Valkey updateFeedURL http://127.0.0.1:8000/appcast.xml`.

### Releasing the app

1. Bump `CFBundleShortVersionString` and `CFBundleVersion` (always increasing) in `app/Valkey/Info.plist`.
2. Write `app/release-notes/<version>.md` (Markdown, shown in the update window and on the release page).
3. Commit, push, then run the **Release app** workflow with the version. It builds the DMG and zip, publishes
   the `app-v<version>` GitHub release (marked Latest), signs the zip into `website/appcast.xml`
   (`app/scripts/appcast.swift`), commits it, and redeploys the site.

## Website

[`website/`](website/) is the static site for valkey.app (plain HTML, no build step). The **Deploy website**
workflow publishes it to GitHub Pages together with the registry files whenever either changes.
One-time setup: repo Settings → Pages → Source **GitHub Actions**, custom domain `valkey.app`.

Preview locally: `python3 -m http.server -d website` (copy `registry/registry.json` in to see the version list).

## Development

Needs Xcode. Valkey isn't bundled, so app builds are quick.

```bash
open app/Valkey.xcodeproj   # then Run (⌘R)

xcodebuild -project app/Valkey.xcodeproj -scheme Valkey -configuration Debug -derivedDataPath app/build/DerivedData build
app/scripts/create-dmg.sh              # universal Release build → app/build/Valkey.app.zip + Valkey.dmg
registry/scripts/check-registry.sh     # end-to-end check: signing, install, tampered registry, corrupted download
```

## License

Apache License 2.0 — see [LICENSE](LICENSE).

---

Made by [Al-Hassan Abdel-Raouf](https://alhassan.raoufs.me/work/valkey-app). If Valkey.app is useful to you, a ⭐ on this repo helps other Mac developers find it.
