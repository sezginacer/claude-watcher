<p align="center"><img src="docs/icon.png" width="128" alt="Claude Watcher icon"></p>

<h1 align="center">Claude Watcher</h1>

<p align="center">A tiny macOS menu bar app that shows your Claude plan usage limits at a glance.</p>

<p align="center"><img src="docs/menubar.png" width="74" alt="Menu bar item: two stacked bars and 42%"></p>

<p align="center">
  <img src="docs/panel.png" width="300" alt="Panel showing session and weekly usage">
  &nbsp;&nbsp;
  <img src="docs/settings.png" width="300" alt="Settings screen">
</p>

---

Claude Watcher lives in the menu bar and shows how much of your **5-hour session** and **weekly** Claude limits you've used, the same numbers Claude Code's `/usage` command shows.

- **Menu bar:** two stacked bars (top = session, bottom = week) plus the session percent. A dot flags a limit above 90% or an error. Pick **Bars**, **Rings** (double ring + both percents) or **Numbers** (`42 · 18`, no icon) in Settings.
- **Panel:** a status line, then one row per limit with its percent, a thin bar and when it resets ("Resets in 2h 14m · Tomorrow, 0:21"). Pastel colors: sage green under 70%, peach under 90%, soft red from 90%.
- **Rate limits and errors:** a tinted notice explains what happened; on HTTP 429 the bars go empty and the app waits before retrying on its own.
- **Icon-only controls:** refresh, settings and quit at the bottom of the panel; hover for a tooltip.
- **Settings** (gear icon): refresh interval (1, 3, 5, 10, 15 or 30 minutes, default 3), menu bar style, launch at login, the app version and a GitHub link. Choices are remembered. Panel and settings share one size, and closing the panel always brings you back to the main view.
- **Light on battery:** about 0% CPU between refreshes. No requests while the display is off (lid closed, screen dimmed, or the Mac's background wakes during sleep); it refreshes once when the display comes back.
- **No Dock icon, no window.** Single Swift file, no dependencies.

> Unofficial. Not affiliated with or endorsed by Anthropic. It uses the same undocumented endpoint Claude Code uses, which may change without notice.

## Requirements

- macOS 13 (Ventura) or later, Apple Silicon or Intel
- [Claude Code](https://docs.anthropic.com/en/docs/claude-code) installed and logged in with a Claude Pro/Max account (`claude` → `/login`)

## Install

### Homebrew (recommended)

```bash
brew install sezginacer/tap/claude-watcher
```

Upgrade with `brew upgrade claude-watcher`. The cask clears the download quarantine flag, so the app opens without the Gatekeeper prompt.

### Manual

1. Download `ClaudeWatcher-x.y.z.zip` from the [Releases](../../releases) page and unzip it.
2. Move **Claude Watcher.app** to `/Applications`.
3. The app is not notarized, so the first launch needs one extra step: right-click the app → **Open** → **Open**.
   If macOS still blocks it: `xattr -dr com.apple.quarantine "/Applications/Claude Watcher.app"`
4. When macOS asks whether `security` may access the *Claude Code-credentials* keychain item, click **Always Allow**.

To start it at login, open **Settings** in the panel and tick **Launch at login** (it shows up in System Settings → General → Login Items). This only works for the `.app`, not the bare dev binary.

## Build from source

```bash
git clone https://github.com/sezginacer/claude-watcher.git
cd claude-watcher
./build.sh
```

This produces `dist/Claude Watcher.app` (universal, ad-hoc signed) and `dist/ClaudeWatcher-<version>.zip`. Only the Xcode Command Line Tools are needed.

For a quick dev run without bundling:

```bash
swiftc -O -parse-as-library ClaudeWatcher.swift -o ClaudeWatcher && ./ClaudeWatcher
```

## Releasing

Push a version tag; [the Release workflow](.github/workflows/release.yml) does the rest:

```bash
git tag v1.3.0 && git push origin v1.3.0
```

It sets the app version from the tag, builds the universal app, publishes a GitHub release with the zip and updates the version and checksum in the [Homebrew cask](https://github.com/sezginacer/homebrew-tap). The cask update needs a `TAP_DEPLOY_KEY` secret: the private half of an SSH deploy key with write access to `homebrew-tap`.

## How it works

1. Reads the OAuth credentials Claude Code stores in your login keychain (service `Claude Code-credentials`) via `/usr/bin/security`.
2. Calls `GET https://api.anthropic.com/api/oauth/usage` and shows `five_hour` and `seven_day` utilization and reset times.
3. If the access token is expired (or the API returns 401), it refreshes it with the stored refresh token and **writes the new tokens back to the same keychain item**, so Claude Code CLI stays logged in.

Nothing is sent anywhere except Anthropic's own API. No analytics.

### Security notes

- While writing refreshed tokens back, the credentials JSON is briefly passed to `/usr/bin/security` as a command-line argument, so another process running as your user could see it during that moment.
- If refreshing fails, the panel says so; run `claude /login` in Terminal to log in again.

## Troubleshooting

| Panel says | Fix |
| --- | --- |
| `Claude Code login not found in Keychain` | Install Claude Code and run `claude` → `/login`. |
| `Login expired, run claude /login in Terminal` | Run `claude /login`. |
| `HTTP 429` / other HTTP errors | Temporary; increase the refresh interval. |

## Project layout

| File | What |
| --- | --- |
| `ClaudeWatcher.swift` | The whole app (SwiftUI `MenuBarExtra`) |
| `Info.plist` | App bundle metadata (`LSUIElement` hides the Dock icon) |
| `build.sh` | Builds the universal `.app`, icon and zip |
| `scripts/make-icon.swift` | Draws the app icon |
| `scripts/snapshot.sh` | Regenerates the README screenshots from the real views with sample data (no keychain, no network) |

## License

[MIT](LICENSE)
