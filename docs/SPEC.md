# Rex Glance — Technical Architecture Spec

## Identity & Constants
- **App Name:** `Rex Glance`
- **Bundle ID:** `io.github.nhiquach.rex-glance`
- **URL Scheme:** `glance://open?...`
- **CLI Binary:** `glance`
- **App Binary:** `RexGlanceApp` (packaged into `dist/Rex Glance.app` with `LSUIElement = true`)
- **Unix Socket:** `~/Library/Caches/RexGlance/hud.sock` (newline-delimited JSON)
- **SSH ControlPath:** `~/Library/Caches/RexGlance/ssh-%C`
- **Target Platform:** macOS 15+ (Apple Silicon primary, built with SwiftPM 6 — no Xcode.app required)

## Verified Rex APIs (Rex 1.0.1, API rev 31)
- `rex capture -b <block> --trim --unwrap` (`com.superlogical.terminal.format`)
- `rex block call -b <block> com.superlogical.terminal.pwd '{}'` (fallback: `com.superlogical.terminal.process` for `foreground.cwd` / `child.cwd` / `home`)
- `rex block call -b <block> com.superlogical.terminal.modes '{}'` (check bracketed paste mode)
- `rex block call -b <block> com.superlogical.terminal.list_dir '{"path":"...","files":true}'`
- `rex send -b <block>` (stdin or arg, appends no newline) + `rex send-key -b <block> enter`
- `rex open "glance://open?..."` (routes remote URLs to local Mac Rex client)
- `rex -S <server> cp <host:path> <local>` (fallback file fetch when direct SSH is unavailable)
- `rex events` + OSC 7501 `program_status` (live multi-agent Review Inbox tracking)
- Rex Lua config (`~/.config/rex/init.lua`): `rex.action{ name, title, args, run = function(ctx, args) ... end }`, `rex.bind(key, action, args)`, `rex.exec(argv, opts)`

## Module Structure
- `Sources/GlanceCore` — Shared contracts (`Contracts.swift`), URL codec, smart path extractor, unified diff parser, steering note formatter, visual grounding crop renderer, Unix socket IPC.
- `Sources/RemoteTransport` — `LocalAdapter`, `SSHControlMasterAdapter`, `RexTransportAdapter`, `SteeringInjector`, `RexInboxWatcher`, `CropUploader`.
- `Sources/HUDUI` — AppKit `NSPanel`, Tree-sitter syntax highlighting, diff folding, agent callouts, before/after visual diff comparison, inline steering composer, image annotator, JSON tree, Markdown preview.
- `Sources/AppCore` — Coordinator, Review Inbox, CLI argument parser & client, `GlanceSkill`, `GlanceMCPServer`, Accessibility window positioner.
- `Sources/RexGlanceApp` & `Sources/glance` — Menu-bar daemon and CLI entrypoints.
