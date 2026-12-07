#!/usr/bin/env bash
set -euo pipefail

REPO="${REX_GLANCE_REPO:-nhiquach/rex-glance}"
VERSION="latest"
APP_DIR="/Applications"
BIN_DIR="$HOME/.local/bin"
SETUP_REX=false
FROM_SOURCE=false
NO_LAUNCH=false

usage() {
    cat <<'EOF'
Rex Glance Installer (macOS 15+, Apple Silicon)

Usage: install.sh [options]

Options:
  --version <vX.Y.Z|latest>  Release tag to install (default: latest)
  --repo <owner/repo>        GitHub repository (default: nhiquach/rex-glance)
  --app-dir <dir>            App installation directory (default: /Applications, falls back to ~/Applications)
  --bin-dir <dir>            CLI symlink directory (default: ~/.local/bin)
  --setup-rex                Install ~/.config/rex/glance.lua and print init.lua snippet
  --from-source              Clone and build locally with SwiftPM instead of downloading a release archive
  --no-launch                Install without launching Rex Glance.app
  -h, --help                 Show this help message
EOF
}

while [[ $# -gt 0 ]]; do
    case "$1" in
        --version) VERSION="$2"; shift 2 ;;
        --repo) REPO="$2"; shift 2 ;;
        --app-dir) APP_DIR="$2"; shift 2 ;;
        --bin-dir) BIN_DIR="$2"; shift 2 ;;
        --setup-rex) SETUP_REX=true; shift ;;
        --from-source) FROM_SOURCE=true; shift ;;
        --no-launch) NO_LAUNCH=true; shift ;;
        -h|--help) usage; exit 0 ;;
        *) usage >&2; exit 2 ;;
    esac
done

log() { printf '==> %s\n' "$*"; }
warn() { printf 'warning: %s\n' "$*" >&2; }
die() { printf 'error: %s\n' "$*" >&2; exit 1; }

[[ "$(uname -s)" == "Darwin" ]] || die "Rex Glance requires macOS 15 or newer."
ARCH="$(uname -m)"
MACOS_MAJOR="$(sw_vers -productVersion | cut -d. -f1)"
if [[ "$MACOS_MAJOR" -lt 15 ]]; then
    die "Rex Glance requires macOS 15.0+ (detected $(sw_vers -productVersion))."
fi

if [[ "$APP_DIR" == "/Applications" && ! -w "/Applications" ]]; then
    APP_DIR="$HOME/Applications"
    mkdir -p "$APP_DIR"
    warn "/Applications is not writable; installing to $APP_DIR instead."
fi

CLI_PATH="$BIN_DIR/glance"
if [[ -e "$CLI_PATH" && ! -L "$CLI_PATH" ]]; then
    die "An existing file occupies $CLI_PATH. Remove it or pass --bin-dir <dir>."
fi

TMP_DIR="$(mktemp -d "${TMPDIR:-/tmp}/rex-glance-install.XXXXXX")"
trap 'rm -rf "$TMP_DIR"' EXIT

LUA_SRC=""

if "$FROM_SOURCE"; then
    command -v git >/dev/null 2>&1 || die "git is required for --from-source."
    command -v swift >/dev/null 2>&1 || die "Swift 6+ toolchain is required for --from-source."
    log "Cloning https://github.com/${REPO}.git ..."
    git clone --depth 1 "https://github.com/${REPO}.git" "$TMP_DIR/repo"
    log "Building Rex Glance from source (this may take 1-2 minutes on first build)..."
    "$TMP_DIR/repo/scripts/package-app.sh" --no-register --output "$TMP_DIR/out"
    STAGED_APP="$TMP_DIR/out/Rex Glance.app"
    LUA_SRC="$TMP_DIR/repo/rex-plugin/glance.lua"
else
    command -v curl >/dev/null 2>&1 || die "curl is required."
    if [[ "$VERSION" == "latest" ]]; then
        log "Checking latest release for ${REPO}..."
        TAG="$(curl -fsSL "https://api.github.com/repos/${REPO}/releases/latest" 2>/dev/null \
            | sed -n 's/.*"tag_name"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' | head -n 1 || true)"
        if [[ -z "$TAG" ]]; then
            TAG="$(curl -fsSL "https://api.github.com/repos/${REPO}/releases?per_page=1" 2>/dev/null \
                | sed -n 's/.*"tag_name"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' | head -n 1 || true)"
        fi
        if [[ -z "$TAG" ]]; then
            die "No GitHub release found for ${REPO}. Re-run with --from-source to build locally."
        fi
    else
        TAG="v${VERSION#v}"
    fi

    VER="${TAG#v}"
    ZIP_NAME="RexGlance-${VER}-macos-${ARCH}.zip"
    BASE_URL="https://github.com/${REPO}/releases/download/${TAG}"

    log "Downloading ${ZIP_NAME} and SHA256SUMS.txt (${TAG})..."
    curl -fsSL "${BASE_URL}/${ZIP_NAME}" -o "$TMP_DIR/${ZIP_NAME}"
    curl -fsSL "${BASE_URL}/SHA256SUMS.txt" -o "$TMP_DIR/SHA256SUMS.txt"

    EXPECTED_SHA="$(awk -v f="$ZIP_NAME" '$2 == f { print $1 }' "$TMP_DIR/SHA256SUMS.txt")"
    [[ -n "$EXPECTED_SHA" ]] || die "Checksum entry for ${ZIP_NAME} not found in SHA256SUMS.txt."
    ACTUAL_SHA="$(shasum -a 256 "$TMP_DIR/${ZIP_NAME}" | awk '{print $1}')"
    if [[ "$EXPECTED_SHA" != "$ACTUAL_SHA" ]]; then
        die "SHA-256 mismatch for ${ZIP_NAME}! Expected ${EXPECTED_SHA}, got ${ACTUAL_SHA}."
    fi
    log "Verified SHA-256 checksum (${ACTUAL_SHA:0:12}...)."

    ditto -x -k "$TMP_DIR/${ZIP_NAME}" "$TMP_DIR/extracted"
    STAGED_APP="$TMP_DIR/extracted/Rex Glance.app"
    [[ -d "$STAGED_APP" ]] || die "Archive did not contain Rex Glance.app."

    if "$SETUP_REX"; then
        if curl -fsSL "${BASE_URL}/glance.lua" -o "$TMP_DIR/glance.lua" 2>/dev/null; then
            LUA_SRC="$TMP_DIR/glance.lua"
        else
            curl -fsSL "https://raw.githubusercontent.com/${REPO}/main/rex-plugin/glance.lua" -o "$TMP_DIR/glance.lua"
            LUA_SRC="$TMP_DIR/glance.lua"
        fi
    fi
fi

TARGET_APP="$APP_DIR/Rex Glance.app"
if pgrep -x RexGlanceApp >/dev/null 2>&1; then
    log "Stopping running Rex Glance daemon before updating..."
    pkill -x RexGlanceApp || true
    sleep 0.3
fi

log "Installing Rex Glance.app to $APP_DIR ..."
rm -rf "$TARGET_APP"
ditto "$STAGED_APP" "$TARGET_APP"

if xattr -p com.apple.quarantine "$TARGET_APP" >/dev/null 2>&1; then
    log "Clearing macOS quarantine flag on verified pilot build..."
    xattr -dr com.apple.quarantine "$TARGET_APP" || true
fi

/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister -f "$TARGET_APP"

mkdir -p "$BIN_DIR"
ln -sfn "$TARGET_APP/Contents/MacOS/glance" "$CLI_PATH"
log "Linked CLI binary at $CLI_PATH"

if "$SETUP_REX" && [[ -n "$LUA_SRC" ]]; then
    mkdir -p "$HOME/.config/rex"
    cp "$LUA_SRC" "$HOME/.config/rex/glance.lua"
    log "Installed Rex Lua plugin to $HOME/.config/rex/glance.lua"
    cat <<'REX_SNIPPET'

Add this to ~/.config/rex/init.lua (if not already present), then run `rex config reload`:

  local glance = require("glance")
  glance.setup({
    key = "cmd+g",
    diff_key = "shift+cmd+g",
    inbox_key = "ctrl+cmd+g",
  })

Optional: run `glance skill setup` so coding agents auto-discover Rex Glance.

REX_SNIPPET
fi

if ! "$NO_LAUNCH"; then
    log "Launching Rex Glance.app..."
    open -g "$TARGET_APP"
fi

case ":${PATH}:" in
    *":${BIN_DIR}:"*) ;;
    *)
        warn "${BIN_DIR} is not in your PATH. Add this to your shell profile (~/.zshrc):"
        printf '  export PATH="%s:$PATH"\n' "$BIN_DIR" >&2
        ;;
esac

log "Done! Run 'glance status' to verify the daemon is listening."
