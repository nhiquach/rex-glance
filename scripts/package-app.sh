#!/bin/bash
set -euo pipefail

usage() {
    cat <<'EOF'
Usage: scripts/package-app.sh [options]

Options:
  --install-cli            Symlink ~/.local/bin/glance to the packaged CLI binary
  --version <semver>       CFBundleShortVersionString (default: 0.1.0 or $REX_GLANCE_VERSION)
  --build-number <n>       CFBundleVersion (default: 1 or $REX_GLANCE_BUILD_NUMBER)
  --bundle-id <id>         CFBundleIdentifier (default: io.github.nhiquach.rex-glance)
  --sign-identity <id>     codesign identity (default: "-" for ad-hoc signing)
  --output <dir>           Output directory for Rex Glance.app (default: ./dist)
  --no-register            Skip LaunchServices lsregister
  -h, --help               Show this help message
EOF
}

install_cli=false
register_app=true
version="${REX_GLANCE_VERSION:-0.1.0}"
build_number="${REX_GLANCE_BUILD_NUMBER:-1}"
bundle_id="${REX_GLANCE_BUNDLE_ID:-io.github.nhiquach.rex-glance}"
sign_identity="${REX_GLANCE_SIGN_IDENTITY:--}"
output_dir=""

while [[ $# -gt 0 ]]; do
    case "$1" in
        --install-cli) install_cli=true; shift ;;
        --no-register) register_app=false; shift ;;
        --version)
            [[ $# -ge 2 ]] || { echo "Missing value for --version" >&2; exit 2; }
            version="${2#v}"; shift 2 ;;
        --build-number)
            [[ $# -ge 2 ]] || { echo "Missing value for --build-number" >&2; exit 2; }
            build_number="$2"; shift 2 ;;
        --bundle-id)
            [[ $# -ge 2 ]] || { echo "Missing value for --bundle-id" >&2; exit 2; }
            bundle_id="$2"; shift 2 ;;
        --sign-identity)
            [[ $# -ge 2 ]] || { echo "Missing value for --sign-identity" >&2; exit 2; }
            sign_identity="$2"; shift 2 ;;
        --output)
            [[ $# -ge 2 ]] || { echo "Missing value for --output" >&2; exit 2; }
            output_dir="$2"; shift 2 ;;
        -h|--help) usage; exit 0 ;;
        *) usage >&2; exit 2 ;;
    esac
done

for val in "$version" "$build_number" "$bundle_id"; do
    if [[ "$val" =~ [\<\>\&] ]]; then
        echo "Invalid XML character in metadata value: $val" >&2
        exit 2
    fi
done

cd "$(dirname "$0")/.."
output_dir="${output_dir:-$PWD/dist}"

swift build -c release --product RexGlanceApp
swift build -c release --product glance
bin_dir="$(swift build -c release --show-bin-path)"
mkdir -p "$output_dir"
app="$output_dir/Rex Glance.app"
cli="$HOME/.local/bin/glance"
if "$install_cli" && [[ -e "$cli" && ! -L "$cli" ]]; then
    echo "An existing file occupies $cli" >&2
    exit 1
fi

staging_dir="$(mktemp -d "$output_dir/.package.XXXXXX")"
trap 'rm -rf "$staging_dir"' EXIT
bundle="$staging_dir/Rex Glance.app"
mkdir -p "$bundle/Contents/MacOS" "$bundle/Contents/Resources"
install -m 755 "$bin_dir/RexGlanceApp" "$bin_dir/glance" "$bundle/Contents/MacOS/"

cat > "$bundle/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleName</key><string>Rex Glance</string>
    <key>CFBundleIdentifier</key><string>${bundle_id}</string>
    <key>CFBundleExecutable</key><string>RexGlanceApp</string>
    <key>CFBundlePackageType</key><string>APPL</string>
    <key>CFBundleShortVersionString</key><string>${version}</string>
    <key>CFBundleVersion</key><string>${build_number}</string>
    <key>LSUIElement</key><true/>
    <key>LSMinimumSystemVersion</key><string>15.0</string>
    <key>NSHighResolutionCapable</key><true/>
    <key>CFBundleURLTypes</key>
    <array>
        <dict>
            <key>CFBundleURLName</key><string>${bundle_id}</string>
            <key>CFBundleTypeRole</key><string>Viewer</string>
            <key>CFBundleURLSchemes</key><array><string>glance</string></array>
        </dict>
    </array>
</dict>
</plist>
PLIST

if [[ "$sign_identity" == "-" ]]; then
    codesign --force --deep --sign - "$bundle"
else
    codesign --force --options runtime --timestamp --sign "$sign_identity" "$bundle/Contents/MacOS/glance"
    codesign --force --options runtime --timestamp --sign "$sign_identity" "$bundle/Contents/MacOS/RexGlanceApp"
    codesign --force --options runtime --timestamp --sign "$sign_identity" "$bundle"
fi

if [[ -e "$app" ]]; then
    mv "$app" "$staging_dir/previous.app"
fi
if ! mv "$bundle" "$app"; then
    if [[ -e "$staging_dir/previous.app" ]]; then
        mv "$staging_dir/previous.app" "$app"
    fi
    exit 1
fi

if "$register_app"; then
    /System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister -f "$app"
fi

if "$install_cli"; then
    mkdir -p "$HOME/.local/bin"
    ln -sfn "$app/Contents/MacOS/glance" "$cli"
fi
printf 'Packaged %s (v%s, bundle %s, sign %s)\n' "$app" "$version" "$bundle_id" "$sign_identity"
