# Changelog

All notable changes to **Rex Glance** will be documented in this file.

The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.1.0/),
and this project adheres to [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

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
