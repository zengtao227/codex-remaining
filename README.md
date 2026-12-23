# Codex Remaining

![CI](https://github.com/zengtao227/codex-remaining/actions/workflows/ci.yml/badge.svg)

**Current release:** [v0.3.0 — download the universal macOS build](https://github.com/zengtao227/codex-remaining/releases/tag/v0.3.0)

A tiny native app that keeps Codex quota visible at a glance: a macOS menu-bar app and a Windows system-tray app.

```text
⚡ 5h 84% 2h06m  W 67%
```

Click the menu-bar item for remaining-quota bars, reset countdowns, last-update status, manual refresh, Launch at Login, and quit.

## Why

Codex exposes 5-hour and weekly limits, but the official TUI status line is only visible while a Codex terminal session is open. Codex Remaining keeps the same two numbers visible wherever you are working.

## Install from GitHub Release

Codex Remaining is a menu-bar-only app. While it is running, it appears at the top of macOS; when you quit the process, the menu-bar item disappears.

1. Download both files from the [v0.3.0 GitHub Release](https://github.com/zengtao227/codex-remaining/releases/tag/v0.3.0):

   ```text
   Codex-Remaining-v0.3.0-universal.zip
   Codex-Remaining-v0.3.0-universal.zip.sha256
   ```

2. Optional but recommended: verify the downloaded archive before opening it.

   ```bash
   cd ~/Downloads
   shasum -a 256 -c Codex-Remaining-v0.3.0-universal.zip.sha256
   ```

   A successful verification ends with:

   ```text
   Codex-Remaining-v0.3.0-universal.zip: OK
   ```

3. Double-click the zip, then move `Codex Remaining.app` into `/Applications`.

4. Launch **Codex Remaining** from Applications or Spotlight. It appears in the macOS menu bar rather than the Dock.

### First launch and macOS Gatekeeper

The current v0.3.0 release is **ad-hoc signed and not Apple-notarized**. macOS may therefore block the first launch because it cannot verify an identified developer/notarization ticket.

Only override that warning if you downloaded the app from this repository's official GitHub Release and you trust the download. Verifying the SHA-256 checksum above provides an additional integrity check against the published release asset.

If macOS blocks the app:

1. Try to open `Codex Remaining.app` once.
2. Open **System Settings → Privacy & Security**.
3. Scroll to the **Security** section and choose **Open Anyway** for Codex Remaining.
4. Confirm **Open** when macOS asks again.

Apple documents this exception flow for apps that have not been notarized or are from an unidentified developer: <https://support.apple.com/102445>.

macOS then remembers that exception for the app, so subsequent launches can be done normally from Applications or Spotlight. Apple notes that **Open Anyway** is available for about an hour after the blocked launch attempt.

Do **not** disable Gatekeeper globally and do not remove quarantine attributes just to run Codex Remaining. On managed Macs, your organization may prevent security overrides; follow your administrator's policy in that case.

### Launch at Login

Launch at Login is **off by default**. After the app is running, open the Codex Remaining menu and enable **Launch at Login** if you want it to return automatically after signing in to macOS.

V0.2.0 uses Apple's native `SMAppService.mainApp` API. If macOS requires approval, the menu shows that state and provides **Open Login Items Settings…**. No LaunchAgent or helper app is installed by Codex Remaining.

### Launch from Terminal

After installing into `/Applications`:

```bash
open -a "Codex Remaining"
```

During source development:

```bash
./scripts/build-app.sh
open "build/Codex Remaining.app"
```

## Windows (64-bit)

The Windows version uses a native Windows system-tray icon instead of a macOS-style persistent text label. Hover over the ⚡ tray icon to see 5-hour and weekly remaining percentages; click it to see 20-cell quota bars, reset countdowns, last-update status, manual **Refresh**, **Launch at Login**, and **Quit**. Windows may put the icon under the hidden-icons arrow.

1. Download or build `Codex-Remaining-v0.3.0-windows-x64.zip`, unzip it into a permanent folder, and double-click `CodexRemaining.exe`. The executable is self-contained (no separate .NET installation needed).
2. Install the Codex CLI on Windows, sign in with Codex, and ensure `codex.exe` or npm's `codex.cmd` is available on your user PATH. Alternatively, set the `CODEX_BIN` environment variable to the full executable path **before launching the app**.
3. Optional: choose **Launch at Login** from the tray menu after moving the executable to its final location. This sets the current user's Windows startup registry entry; it is **off by default**, requires no administrator privileges, and does not install a background service.

Windows 10/11 x64 is the target. The executable is not Authenticode-signed; Windows SmartScreen may show a publisher warning on first launch. Only run files you trust and verify their SHA-256 checksum. No security protections need to be disabled.

From macOS or another machine with the .NET 10 SDK, build the Windows package using:

```bash
bash scripts/package-windows.sh v0.3.0
```

Outputs: `dist/Codex-Remaining-v0.3.0-windows-x64.zip` and a `.sha256` file. Windows build sources live in `windows/CodexRemaining/`; shared parser and business-rule tests in `windows/CodexRemaining.SelfTests/` run on macOS too.

## Data source and privacy

Codex Remaining does not read Codex credential files, copy access tokens, scrape Codex SQLite logs, or call private ChatGPT backend endpoints.

Each refresh starts the locally installed Codex CLI briefly and asks its `app-server` for the read-only `account/rateLimits/read` result over stdio:

```text
Codex Remaining
      ↓
codex app-server --stdio
      ↓
initialize
      ↓
account/rateLimits/read
      ↓
map 300 min → 5h, 10080 min → weekly
      ↓
remaining = 100 - usedPercent
```

The child process is terminated after the response. No daemon, database, HTTP service, usage-history store, or disk cache is used.

## Refresh behavior

- on launch
- every **5 minutes**
- manual **Refresh**
- opening the menu never starts an overlapping refresh

A failed refresh keeps the last successful values in memory and shows the failure in the dropdown. Before the first successful read, unavailable values are shown as `--`.

On macOS, **Refresh** also rereads the Antigravity Tools cache for every account. The section's age reflects the last update from Antigravity Tools.

For personal Muse, choose **Connect Muse…**, sign in on Muse's website in the window that opens, then close the window. Once connected, both the timer and **Refresh** read the Muse Settings usage section. The menu shows the data source and age. Muse's page gives only the reset date; to see a countdown, save one known past reset time with `defaults write dev.zengtao.codex-remaining museResetAnchor -date "YYYY-MM-DD HH:MM:SS +0000"` (UTC) and refresh. Without a successful web reading, the app can display an existing `~/.muse-usage.json` snapshot.

The 5-minute default reduces repeated short-lived app-server launches and related network activity. V1 host acceptance measured one short-lived app-server child per refresh at roughly one second end-to-end on one Apple Silicon Mac, 0.0% app idle CPU between refreshes, brief low-single-digit CPU during refresh, 40–55 MB RSS, and no leaked/zombie child processes during the observation window. This is one measured host, not a guarantee for every machine or future Codex CLI version.

## Requirements

- macOS 13 or later
- Codex, signed in: the ChatGPT desktop app (which bundles the CLI) or a standalone `codex` CLI with `app-server` and `account/rateLimits/read`
- Apple Command Line Tools or Xcode only if building from source

The app looks for `codex` in `CODEX_BIN`, the inherited `PATH`, common Homebrew/local install locations, and the CLI bundled in supported OpenAI desktop app locations.

## Build

```bash
./scripts/build-app.sh
```

The default build targets the current Mac architecture and produces:

```text
build/Codex Remaining.app
```

## Test

```bash
./scripts/test.sh
```

The test command builds the app and runs parser/business-rule self-tests without querying your Codex account.

## Package a release

V0.2.0 adds a universal `arm64 + x86_64` package for distribution:

```bash
./scripts/package-release.sh v0.3.0
```

It produces:

```text
dist/Codex-Remaining-v0.3.0-universal.zip
dist/Codex-Remaining-v0.3.0-universal.zip.sha256
```

The packaging script rejects a tag that does not match `CFBundleShortVersionString`.

A push of a matching `v*` tag triggers `.github/workflows/release.yml`, runs the self-tests, builds the universal archive, and publishes the archive plus SHA-256 checksum to the GitHub Release.

## Signing and notarization

The current v0.3.0 public release is **ad-hoc signed**, not Developer ID signed or Apple-notarized. That is sufficient for development and host acceptance, but it means a freshly downloaded copy may require the one-time **Open Anyway** flow described above.

Developer ID signing/notarization is intentionally deferred. Do not disable Gatekeeper or remove quarantine attributes for this app; use macOS's per-app security exception only if you trust and have verified the official release download.

## Current scope

Included in V0.3.0:

- menu-bar remaining percentages for 5-hour and weekly windows
- detail bars and reset countdowns
- 5-minute refresh and manual refresh
- last-good values on transient failure
- native Launch at Login control
- universal release packaging
- tag-driven GitHub Release workflow

Deliberately not included:

- notifications
- usage history/graphs
- monthly/credit UI
- settings/preferences window
- telemetry
- auto-update
- persistent app-server connection

## Security model

The app delegates authentication to the installed Codex CLI. It never parses or stores Codex credentials itself. Unknown response fields are ignored; unknown or missing limit windows degrade to `--` rather than being treated as zero.

## Project status

V0.3.0 is the current stable release. Quota display, 5-minute refresh, Launch at Login, universal packaging, and the GitHub Release flow are host-accepted. Developer ID signing/notarization is deferred; the current release therefore uses the documented one-time Gatekeeper exception flow. The Codex `app-server` interface remains experimental and may change in future Codex releases.

## License

MIT
