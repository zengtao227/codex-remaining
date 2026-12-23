# Codex Remaining — Context

## Product

Codex Remaining is a native macOS menu-bar app that keeps Codex 5-hour and weekly **remaining** quota visible outside the Codex TUI.

Primary UX:

```text
⚡ 5h 84%  W 67%
```

## V1 status

V1 is complete and host-accepted.

Verified on a real Apple Silicon Mac with codex-cli 0.147.0:

- native AppKit menu-bar UI works;
- real `account/rateLimits/read` data matches the displayed 5h/weekly remaining values;
- 30-second refresh (the V1 interval; 5 minutes since 2026-11-15) works without overlap or leaked child processes;
- one-shot app-server child lifetime is roughly one second on the measured host;
- idle CPU is effectively zero between refreshes and RSS remained stable during the acceptance window;
- transient failures preserve last-good values;
- GitHub macOS CI builds and runs the parser/business-rule self-tests.

Do not reopen the V1 quota/data architecture without a concrete regression.

## Core architecture

### Native menu bar

Use AppKit `NSStatusItem`. `LSUIElement=true` keeps the app out of the Dock and presents it as a menu-bar utility.

### Codex data boundary

Use the installed Codex CLI as the authentication/data boundary:

```text
codex app-server --stdio
  → initialize
  → account/rateLimits/read
```

Never parse Codex credential files, call private ChatGPT endpoints, or scrape local databases/logs.

### Window mapping

Prefer `rateLimitsByLimitId["codex"]`; fall back to legacy `rateLimits`.

Map by duration, never by primary/secondary position:

- `300` minutes → 5-hour window
- `10080` minutes → weekly window

For each recognized window:

```text
remaining = clamp(100 - usedPercent, 0...100)
```

Null/missing values mean unavailable and render as `--`.

### Refresh lifecycle

Refresh on launch, every 5 minutes, and manually. Each refresh starts one short-lived `codex app-server` child and terminates it after receiving the target JSON-RPC response. The measured V1 host behavior is good enough that there is no current requirement for a persistent app-server connection.

### Last-good behavior

Transient failures retain the last successful snapshot in memory. There is no disk usage cache.

## V1.1 — Distribution and startup UX

V1.1 addresses the concrete product gap discovered after V1: the menu-bar item exists only while the app process is running, and ordinary users should not need to clone/build the project to use it.

### Launch at Login

Use macOS 13+ `ServiceManagement.SMAppService.mainApp`.

Requirements:

- default OFF; never silently register the app;
- menu item reflects the real ServiceManagement state;
- enabled → checked;
- not registered → unchecked;
- requires approval → mixed state plus a visible route to macOS Login Items settings;
- `notFound` remains actionable because ServiceManagement can report it before the system has seen the main-app login item; registration then provides the concrete success/error result;
- unknown future state → disabled with a concise explanation;
- register/unregister failures are surfaced in the menu;
- no LaunchAgent and no helper login app.

The menu state is refreshed whenever the menu opens so changes made in System Settings are reflected immediately.

### Installation model

Normal-user flow:

```text
GitHub Release zip
  → unzip
  → move Codex Remaining.app to /Applications
  → launch from Applications / Spotlight
  → optionally enable Launch at Login from the menu
```

Manual developer launch remains:

```bash
open "build/Codex Remaining.app"
```

### Release packaging

`Info.plist` version for this phase is `0.3.0` (adds the CLI bundled in ChatGPT.app and the menu-bar reset countdown).

Release packaging must produce one universal `arm64 + x86_64` app archive so users do not have to choose an architecture.

Expected asset shape:

```text
dist/Codex-Remaining-v0.3.0-universal.zip
dist/Codex-Remaining-v0.3.0-universal.zip.sha256
```

A tag-driven GitHub Actions workflow should:

1. check out the tagged commit;
2. build and run self-tests;
3. require the tag to match `CFBundleShortVersionString`;
4. build the universal package;
5. publish the zip and checksum as a GitHub Release.

### Signing/notarization boundary

Local and CI builds are currently ad-hoc signed. That is sufficient for development and acceptance but is **not** Developer ID signing/notarization.

Do not claim a Gatekeeper-clean public distribution until Apple Developer ID credentials and notarization are configured. Do not invent credentials or weaken Gatekeeper. The release workflow can be structurally ready before those credentials exist.

## Explicitly out of scope for V1.1

- persistent app-server connection
- daemon/service architecture
- LaunchAgent
- helper login app
- settings/preferences window
- notifications
- usage history/graphs
- monthly quota or credits UI
- telemetry
- auto updater
- multi-account support

## Implementation shape

Keep the implementation deliberately small:

```text
Sources/CodexRemaining/main.swift
Info.plist
scripts/build-app.sh
scripts/test.sh
scripts/package-release.sh
.github/workflows/ci.yml
.github/workflows/release.yml
```

Do not split the Swift source into service/controller/repository layers until a concrete maintenance or correctness problem requires it.

## Compatibility risk

`codex app-server` remains experimental. The proportionate compatibility strategy is tolerant decoding and graceful unavailable/error states, not a version matrix or compatibility framework.

## Antigravity section (2026-12-07)

The menu also shows Google Antigravity quota (Gemini weekly only; Claude/GPT pool removed from UI after Antigravity dropped third-party quota).

- **All accounts**: read from the Antigravity Tools cache, `~/.antigravity_tools/accounts.json` and `accounts/<id>.json` → `quota.quota_groups[].buckets[]` by `bucket_id` (`gemini-weekly`). Only the quota object is used; token fields in those files are never read into the model. Freshness follows Antigravity Tools' own refresh interval and is shown per account.
- **CLI account**: `~/.gemini/google_accounts.json` → `active` (e-mail only), used just to mark the row. The former live `agy -p /usage` call was removed on 2026-12-22: Antigravity Tools already refreshes that account every 15 minutes.
- **Desktop account**: `~/Library/Application Support/Antigravity/app_storage.json` flat key `agy.onboarding.lastLoginUsername` — the last sign-in, not proven to be the current one.
- Status bar: `AG <gemini>` for the desktop account, else the CLI's. Missing sources simply show fewer rows or `--`. A reset time already in the past is left blank.

## Muse section

- Read from the Usage section of `https://muse.ai/` in an invisible WebKit page that uses this app's own website session; the user signs in once through **Connect Muse…**.
- The page shows only the reset date. The optional `museResetAnchor` preference (one known past reset) supplies the time: it repeats weekly at the same local time and is used only while it matches the page's date; otherwise the date alone is shown.
- When the session ends, `muse.ai` redirects to `auth.muse.ai` and then Facebook (observed 2026-12-22). Background loads stop at that redirect and the menu shows `refresh failed` plus **Connect Muse…**.
- `~/.muse-usage.json` is a fallback until a web reading succeeds. No writer for it is known on the owner's Mac; it is a candidate for removal.

## Menu layout (2026-12-22)

- Quota lines are one view, `QuotaRowView`: label, bar, percent, reset time or balance. Bar colour: green above 25%, orange 11–25%, red 10% and below. Menu-bar numbers are not coloured.
- Rows are built when the menu opens, and rebuilt on new data only while it is open. The Antigravity header shows the oldest account's age.
