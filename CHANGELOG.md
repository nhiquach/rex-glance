# Changelog

All notable changes to **Rex Glance** will be documented in this file.

The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.1.0/),
and this project adheres to [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

## [0.3.0-beta.2] - 2026-12-07

### Added
- **Live Dev-Server Web Preview (`WKWebView`):**
  - Open or review live HTTP/HTTPS URLs directly inside the floating HUD (`glance open http://localhost:3000`, `glance review --url http://localhost:3000/settings --wait --json`, `--mode web`), with full support in `glance mcp` and `glance-remote`.
  - Responsive viewport presets, live reload (`Cmd+R`), and isolated link-scheme guard for safe local/dev previewing.
  - **Browse ↔ Annotate (`A`)**: captures a crisp 2× Retina snapshot of the live page so you can drop pins or bounding boxes wired directly into `ImageCropRenderer` and remote `CropUploader`.
- **Native Settings Window (`Cmd+,` / HUD gear button / menu bar):**
  - Floats cleanly above the HUD with a Carbon **Global Review Inbox Hotkey** (default `Ctrl+Option+G`) + interactive Shortcut Recorder.
  - **Match Rex** live theme and code font inheritance (reads Rex `themes.json` + defaults, alongside polished System / Dark / Light palettes).
  - Configurable diff context lines, **Clear Web Preview Data**, and safe async **Reset SSH ControlMaster Sockets**.
- **HUD Ergonomics & Code Viewer Polish:**
  - Resizable and header-draggable HUD with 1-click **Expand / Restore**.
  - Fixed full-width horizontal code scrolling plus 1-click **Line Wrap (`W`)** toggle.
  - Discoverable **Add Note** footer and double-click line composing.

## [0.3.0-beta.1] - 2026-12-06

### Added
- **Branch review (`--base <ref>`):** Diff the working tree (branch commits + uncommitted edits) against any git ref locally or over SSH with `glance open --base main` or `glance review --base main --question "Ready to merge?" --wait --json`. Omit `PATH` to inspect all changed files against the base ref.
- **Remote-initiated blocking reviews (`scripts/glance-remote` + `scripts/glance-tunnel.sh`):**
  - Zero-dependency Python 3.8+ remote CLI (`glance-remote open|review|inbox|ping|status|close`) that lets coding agents on remote Linux/macOS devboxes summon the local Mac HUD and block for structured JSON review decisions over a forwarded Unix socket.
  - Foreground socket forwarding helper (`./scripts/glance-tunnel.sh <host> --install-remote`) supporting Rex 1.0.1 `rex forward new -R` (default when available) and OpenSSH reverse Unix socket forwarding (`--mode ssh`) with stale-socket cleanup.
- **MCP & Agent Skill polish:**
  - Added optional `base` and `pwd` arguments to `glance_show_preview` and `glance_request_review` in `glance mcp`.
  - Updated `glance skill` (`SKILL.md`) with `--base` branch review, `glance-remote` socket-tunnel workflows, and MCP `base`/`pwd` usage.
- **CI & Release hardening:**
  - Added Python `Tests/RemoteCLI` unittest suite (`21` tests) and `bash -n` shell syntax checks (`scripts/glance-tunnel.sh`, `scripts/package-app.sh`, `scripts/release.sh`, `install.sh`) to GitHub Actions CI and Release workflows.
  - Bundled `glance-remote` and `glance-tunnel.sh` as verified GitHub Release assets alongside `.zip`, `.dmg`, `glance.lua`, and `SHA256SUMS.txt`.

## [0.2.0-beta.1] - 2026-12-06

First public pilot release of **Rex Glance** with the full v0.1 native HUD + v0.2 agent-native review primitive suite.

### Added
- **Native macOS 15+ Floating HUD (`RexGlanceApp` + `glance` CLI):**
  - Translucent `.nonactivatingPanel` AppKit HUD (`NSVisualEffectView`) with Tree-sitter syntax highlighting (Swift, TypeScript, Go, Rust, JSON, Bash), diff hunk folding, Vim/mouse selection, inline steering note composer, image pin/box annotator, JSON tree view, and Markdown preview.
  - Local, multiplexed SSH (`ControlMaster`), and Rex (`rex cp` / `rex block call`) file & diff transports with `rex send` steering injection and `--clipboard` fallback.
  - `--literal-path` CLI flag and `literal=1` URL parameter for filenames ending in `:number`.
- **v0.2 Agent-Native Review Primitives:**
  - **Blocking visual review gate (`glance review --wait --json`):** `--question`, `--actions approve,request-changes`, `--timeout`, multi-file targets, and `Cmd+Shift+A` / `Cmd+Return` shortcuts returning structured JSON decisions and notes.
  - **Multi-agent Review Inbox (`glance inbox [next]`):** Subscribes to live Rex events and OSC 7501 `program_status` (`blocked` / `needs_input`) plus active review requests, with a menu-bar waiting badge and `Ctrl+Cmd+G` Rex binding (`glance_inbox`).
  - **Agent-authored inline callouts & visual diffs:** Repeatable `--callout [PATH:]START[-END]:[warn:|question:]MESSAGE` highlights and `--compare BEFORE AFTER` side-by-side / swipe-slider image diff view.
  - **Visual grounding crops:** Renders zoomed annotated PNG crops for image pin/box notes and uploads crops to remote Rex hosts via `CropUploader`.
  - **Agent discovery (`glance skill` & `glance mcp`):** `glance skill [show|setup|remove]` installer and lightweight stdio MCP server (`glance_show_preview`, `glance_request_review`, `glance_inbox_list`).
- **Open-Source Distribution & Packaging:**
  - MIT `LICENSE`, `CONTRIBUTING.md`, `docs/REMOTE-SETUP.md`, GitHub issue/PR templates, and macOS GitHub Actions CI & tag-driven release workflows.
  - `scripts/package-app.sh`, `scripts/release.sh` (`.zip`, `.dmg`, `glance.lua`, `SHA256SUMS.txt`), `install.sh` one-line installer, and Homebrew Cask template.
