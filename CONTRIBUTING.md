# Contributing to Rex Glance

Thanks for your interest in contributing to **Rex Glance**!

## Requirements

- **macOS 15+** (Apple Silicon primary)
- **Swift 6.0+** (Xcode Command Line Tools or Xcode; no `.xcodeproj` required)
- **[Rex](https://rex.dev) 1.0.1+** for testing live terminal integration and Lua bindings

## Local Development

```bash
# Run the test suite
swift run GlanceTests

# Build and package dist/Rex Glance.app + symlink ~/.local/bin/glance
./scripts/package-app.sh --install-cli

# Launch or restart the menu-bar daemon
open "dist/Rex Glance.app"

# Check daemon health
glance status
glance ping
```

To test the Rex Lua plugin locally:

```bash
mkdir -p ~/.config/rex
cp rex-plugin/glance.lua ~/.config/rex/glance.lua
rex config reload
```

## Repository Layout

| Path | Purpose |
| --- | --- |
| `Sources/GlanceCore` | Shared contracts, `glance://` URL parser/encoder, path extractor, unified diff parser, steering formatter, Unix socket IPC |
| `Sources/RemoteTransport` | `LocalAdapter`, `SSHControlMasterAdapter`, `RexTransportAdapter`, `SteeringInjector` |
| `Sources/HUDUI` | Floating AppKit `NSPanel` (`NSVisualEffectView`), Tree-sitter syntax highlighting, diff folding, image annotator, JSON tree, Markdown preview |
| `Sources/AppCore` | Coordinator, CLI argument parser, CLI client, Accessibility window positioner |
| `Sources/RexGlanceApp` | Resident `LSUIElement` menu-bar daemon |
| `Sources/glance` | Thin CLI entrypoint |
| `Tests/GlanceTests` | Automated test runner (`swift run GlanceTests`) |
| `rex-plugin/` | Rex 1.0.1 Lua plugin (`glance.lua`) |
| `scripts/` | macOS `.app` packaging and release archive scripts |

## Pull Request Guidelines

1. Keep PRs focused on a single bug fix, improvement, or feature.
2. Run `swift run GlanceTests` and `./scripts/package-app.sh` locally before opening a PR.
3. Keep `Sources/GlanceCore/Contracts.swift` backwards-compatible when evolving IPC or CLI payloads.
4. For UI or Rex integration changes, include a short description of how you verified the behavior on macOS (and over SSH/remote Rex if applicable).
5. By submitting a pull request, you agree that your contributions will be licensed under the [MIT License](LICENSE).

## Reporting Issues

Please open a GitHub issue using the bug report or feature request template and include:
- macOS version (`sw_vers`) and chip architecture (`uname -m`)
- Output of `glance status` and `rex --version`
- Whether the target pane is local or remote (SSH / Tailscale / Rex Remote Control)
