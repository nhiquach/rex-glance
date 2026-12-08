# Rex Glance

**An ephemeral, sub-50ms native macOS floating HUD and agent-native visual review primitive for Rex — inspect diffs, files, and before/after screenshots, triage fleets of waiting coding agents, and steer them in seconds without leaving your terminal.**

Built with AppKit + SwiftUI (`NSPanel` / `NSVisualEffectView`), `SwiftTreeSitter`, and a resident menu-bar daemon talking over a local Unix socket (`~/Library/Caches/RexGlance/hud.sock`).

---

## Why Rex Glance?

When coding agents edit files or generate screenshots in local or remote Linux devboxes, switching to a heavy IDE just to read a 40-line diff or point at a misaligned button breaks your flow.

Rex Glance stays invisible until you press **`Cmd+G`** — or until a coding agent asks for human review:

- **Sub-50ms floating inspection:** Automatically extracts touched file paths from the focused Rex pane and opens a translucent HUD centered over your Rex window without stealing app activation.
- **Rich native viewers, Split Diff & live Web preview:** Tree-sitter syntax-highlighted Unified & side-by-side **Split Diff (`S`)** with word-level inline highlights, collapsible unchanged hunks, in-review search (`/` / `⌘F`) across folds, `⌘K` Quick Switcher (pending reviews, candidates, current-file symbols), rendered Markdown preview, interactive JSON tree, zoomable image preview, and a live `WKWebView` dev-server preview with viewport presets, 2× Retina **Browse ↔ Annotate (`A`)** snapshot capture, and isolated-world **DOM element grounding**.
- **Origin-aware remote dev-server previews:** Opening or reviewing a remote loopback URL (e.g. `http://localhost:3000` on a remote Rex host) automatically allocates and owns a Mac loopback `-L` forward through `rex -S <host> forward`, isolates cookies per origin, shows the remote host badge, keeps notes/crops bound to the remote origin, and cleans up forwards on close/expiry.
- **Native Settings & Match Rex theming:** Press `Cmd+,` (or click the gear icon) for a Settings window floating above the HUD — live **Match Rex** theme & code font inheritance (plus System / Dark / Light), configurable Carbon global Review Inbox hotkey (default `Ctrl+Option+G`), diff context lines, web data cleanup, and async SSH socket reset.
- **Durable review gates, delta follow-ups & drift checks:** Agents summon `glance review ... --wait --json` with `--idempotency-key`, query durable receipts via `glance review status` (or MCP `glance_review_status`), submit second-pass `--parent <review-id>` delta reviews showing changed hunks beside prior notes with `Fix`/`Incidental`/`New` badges, and receive a `reviewedManifest` backed by pre-approval drift validation (`File changed — Reload (⌘R)`).
- **Parkable multi-agent Review Inbox & origin jump:** Park reviews mid-draft (`Esc` / `⌘G` / inbox switch) preserving drafts, queues, cursors, and web snapshots across restarts, jump back to the originating Rex pane (`⌘J`), reload in place (`⌘R`), inspect explicit delivery outcomes, and triage fleets with **`Ctrl+Cmd+G`** or **`Ctrl+Option+G`**.
- **Visual grounding crops:** Drop a pin or bounding box on an image or web snapshot and Rex Glance renders a zoomed annotated PNG crop (and uploads it to remote Rex hosts automatically) alongside `(x, y, w, h)` coordinates and DOM element metadata for multimodal agents.
- **Built-in Agent Skill & MCP Server:** Run `glance skill setup` or connect any MCP client to `glance mcp` (`glance_show_preview`, `glance_request_review`, `glance_review_status`, `glance_inbox_list`).
- **Local & remote ready:** Works across local folders, multiplexed SSH (`ControlMaster`) over Tailscale/SSH, Rex Remote Control (`rex -S` / `rex open`), and remote-initiated blocking reviews via `scripts/glance-remote` + `scripts/glance-tunnel.sh`.

---

## Requirements

- **macOS 15.0+** (Apple Silicon `arm64`)
- **[Rex](https://rex.dev) 1.0.1+** for keybindings, pane capture, live inbox events, and steering injection (standalone `glance open <path>` also works with clipboard fallback)
- **Swift 6.0+** (only needed if building from source; no Xcode.app required — Command Line Tools suffice)

---

## Quick Install (Pilot / Beta)

> **Note on macOS Gatekeeper (Pilot / Beta Builds):**
> Early beta releases are **ad-hoc signed** (not yet notarized with an Apple Developer ID).
> - `install.sh` verifies the SHA-256 checksum and clears the download quarantine attribute automatically.
> - If you download a `.zip` or `.dmg` manually from GitHub Releases, run:
>   ```bash
>   xattr -dr com.apple.quarantine "/Applications/Rex Glance.app"
>   ```
>   before launching, or build from source locally (zero Gatekeeper prompts).

### Option 1: One-Line Installer (Recommended)

Installs `/Applications/Rex Glance.app`, symlinks `~/.local/bin/glance`, installs `~/.config/rex/glance.lua`, and launches the menu-bar daemon:

```bash
curl -fsSL https://raw.githubusercontent.com/nhiquach/rex-glance/main/install.sh | bash -s -- --setup-rex
```

*(You can also pass `--from-source` to clone and build locally with SwiftPM.)*

### Option 2: Homebrew Cask

```bash
brew install --cask --no-quarantine nhiquach/tap/rex-glance
```

### Option 3: Build from Source

```bash
git clone https://github.com/nhiquach/rex-glance.git
cd rex-glance
./scripts/package-app.sh --install-cli
open "dist/Rex Glance.app"
```

Ensure `~/.local/bin` is on your `PATH`.

---

## Rex Plugin & Agent Setup

If you ran `install.sh --setup-rex`, `~/.config/rex/glance.lua` is already installed. Otherwise copy it manually:

```bash
mkdir -p ~/.config/rex
cp rex-plugin/glance.lua ~/.config/rex/glance.lua
```

Add this to `~/.config/rex/init.lua`:

```lua
local glance = require("glance")
glance.setup({
  key = "cmd+g",
  diff_key = "shift+cmd+g",
  inbox_key = "ctrl+cmd+g",
})
```

Reload Rex configuration:

```bash
rex config reload
```

### Optional: Make Coding Agents Auto-Discover Rex Glance

```bash
# Install the agent skill (~/.gemini/config/skills/rex-glance/SKILL.md)
glance skill setup

# Or inspect the skill text to paste into any agent prompt / CLAUDE.md / AGENTS.md
glance skill show
```

To connect an MCP-capable client (Claude Code, Codex, Antigravity, etc.), configure it to launch **`glance mcp`** over stdio. It exposes:
- `glance_show_preview` *(supports optional `url`, `base`, and `pwd`)*
- `glance_request_review` *(supports optional `url`, `base`, and `pwd`)*
- `glance_inbox_list`

See [rex-plugin/README.md](rex-plugin/README.md) for advanced Lua options (`glance_bin`, `rex_bin`, custom keys, or standalone remote Rex server setup).

---

## CLI & Agent Workflows

```bash
# Inspect files detected in the focused Rex pane
glance open

# Open a specific file at a line/column (or force diff mode)
glance open Sources/GlanceCore/Contracts.swift:42 --mode diff

# Preview a live local dev server or capture annotated UI review feedback
glance open http://localhost:3000
glance review --url http://localhost:3000/settings --question "Check header alignment?" --wait --json

# Review an entire branch (commits + uncommitted edits) against a base ref
glance open --base main
glance review --base main --question "Ready to merge?" --wait --json

# Open a filename that literally ends with :number
glance open --literal-path 'fixture:12'

# Blocking human-in-the-loop review gate with inline agent callouts
glance review src/store.ts:56 tests/store.test.ts \
  --callout 'src/store.ts:56-70:warn:Atomic rename fallback on cross-device links' \
  --question "Approve atomic write refactor?" \
  --actions approve,request-changes \
  --wait --json

# Before/after visual screenshot comparison (side-by-side or swipe slider)
glance open --compare before.png after.png
glance review --compare before.png after.png \
  --question "Does modal spacing look aligned?" --wait --json

# Multi-agent Review Inbox
glance inbox --json
glance inbox next

# Daemon health & control
glance status
glance ping
glance close
```

Add `--text` to the status command for readable output with HUD timings and the last delivery.

---

## Keyboard Shortcuts

### Inside Rex & System-Wide
| Shortcut | Action |
| --- | --- |
| `Cmd+G` | Summon Rex Glance for the focused pane (auto mode) |
| `Shift+Cmd+G` | Summon Rex Glance in diff mode |
| `Ctrl+Cmd+G` | Open the next waiting item in the Multi-Agent Review Inbox (in Rex) |
| `Ctrl+Option+G` | System-wide global hotkey to open the next Review Inbox item *(customizable in Settings)* |

### Inside the HUD
| Shortcut | Action |
| --- | --- |
| `Cmd+,` | Open native Settings window (floating above HUD) |
| `j` / `k` or `↓` / `↑` | Move line cursor |
| `V` | Toggle visual line-range selection |
| `n` / `p` | Jump to next / previous diff hunk (in diff view) |
| `d` | Toggle Diff / Raw File view |
| `W` | Toggle line wrap in Code / Diff view |
| `Space` | Expand / collapse folded unchanged code block |
| `p` | Toggle Markdown preview or JSON tree (outside diff view) |
| `A` / `Cmd+R` | Toggle Browse ↔ Annotate (2× Retina snapshot) / Reload in live Web preview |
| `M` | Cycle Swipe / Side-by-Side modes in Image Compare view |
| `1`–`9`, `Tab` / `Shift+Tab`, `Cmd+]` / `Cmd+[` | Switch between detected candidate files |
| `+` / `=` / `-` / `0` | Zoom image in / out / reset (click to pin, drag to draw box) |
| `Enter`, `c`, or double-click line | Open inline steering note composer for current selection or file |
| `Enter` *(in composer)* | Queue note and keep browsing |
| `Cmd+Return` | Submit all queued notes to the Rex pane (or **Request Changes** in a review gate) |
| `Cmd+Shift+A` | **Approve** in an agent review gate |
| `Esc` | Cancel draft → clear selection → dismiss HUD |

---

## Remote Servers (SSH, Tailscale & Rex Remote Control)

Rex Glance runs natively on your Mac and fetches files, diffs, and screenshots from remote Linux or macOS devboxes with ~100–150 ms round-trips using multiplexed SSH (`ControlMaster`) with automatic fallback to `rex cp` / `rex block call`.

Remote coding agents can also trigger blocking reviews directly from a remote Linux/macOS host over a forwarded Unix socket (`rex forward new -R` or OpenSSH reverse socket forwarding):

```bash
# On your Mac: install glance-remote on the host and forward hud.sock
./scripts/glance-tunnel.sh my-devbox --install-remote

# On the remote host:
export GLANCE_SERVER=my-devbox
glance-remote review --base main --question "Ready to merge?" --wait --json
```

Read the full setup and troubleshooting guide in **[docs/REMOTE-SETUP.md](docs/REMOTE-SETUP.md)**.

---

## Permissions & Privacy

- **Local-only:** Rex Glance has no telemetry, cloud backend, or third-party servers. Remote fetches and visual crop uploads run exclusively over your existing SSH / Tailscale / Rex connections.
- **Accessibility permission (optional):** Granting Accessibility access to `Rex Glance.app` (*System Settings → Privacy & Security → Accessibility*) lets the HUD center directly over your active Rex window across multi-monitor setups. Without it, the HUD centers cleanly on the active screen.

---

## Architecture & Development

- `Sources/GlanceCore` — Shared contracts, `glance://` URL codec, smart path extractor, unified diff parser, steering note formatter, visual grounding crop renderer, Unix socket IPC (`~/Library/Caches/RexGlance/hud.sock`).
- `Sources/RemoteTransport` — `LocalAdapter`, `SSHControlMasterAdapter`, `RexTransportAdapter`, `SteeringInjector`, `RexInboxWatcher`, and remote `CropUploader`.
- `Sources/HUDUI` — `.nonactivatingPanel` floating AppKit `NSPanel`, `SwiftTreeSitter` syntax highlighting, diff folding, agent callouts, before/after image comparison, Vim/mouse selection, inline steering composer, image pin/box annotator, JSON tree, and Markdown preview.
- `Sources/AppCore` — Coordinator, Review Inbox, CLI parser & client, `GlanceSkill`, `GlanceMCPServer`, and Accessibility window positioner.
- `Sources/RexGlanceApp` — Resident `LSUIElement` menu-bar daemon.
- `Sources/glance` — Thin CLI client.
- `rex-plugin/glance.lua` — Rex 1.0.1 Lua plugin.
- `scripts/` — Pure SwiftPM `.app` packager (`package-app.sh`), release archive builder (`release.sh`), remote Python CLI (`glance-remote`), and Unix socket tunnel helper (`glance-tunnel.sh`).

### Build & Test

```bash
swift run GlanceTests
python3 -m unittest discover -s Tests/RemoteCLI -v
./scripts/package-app.sh --install-cli
```

See [CONTRIBUTING.md](CONTRIBUTING.md) for development details and [CHANGELOG.md](CHANGELOG.md) for release history.

---

## License

Released under the [MIT License](LICENSE).
