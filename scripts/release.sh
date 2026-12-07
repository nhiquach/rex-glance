#!/bin/bash
set -euo pipefail

usage() {
    cat <<'EOF'
Usage: scripts/release.sh [options]

Build versioned release artifacts (.zip, .dmg, glance.lua, SHA256SUMS.txt) under dist/release/.

Options:
  --version <semver>       Release version without leading v (default: 0.1.0 or $REX_GLANCE_VERSION)
  --build-number <n>       CFBundleVersion (default: 1)
  --bundle-id <id>         CFBundleIdentifier (default: io.github.nhiquach.rex-glance)
  --sign-identity <id>     codesign identity (default: "-" for ad-hoc signing)
  --notarize               Submit to Apple notarytool & staple (requires Developer ID + credentials)
  --skip-dmg               Skip building the .dmg disk image
  --print-cask             Print a Homebrew Cask stanza for the generated .zip to stdout
  -h, --help               Show this help message
EOF
}

version="${REX_GLANCE_VERSION:-0.1.0}"
build_number="${REX_GLANCE_BUILD_NUMBER:-1}"
bundle_id="${REX_GLANCE_BUNDLE_ID:-io.github.nhiquach.rex-glance}"
sign_identity="${REX_GLANCE_SIGN_IDENTITY:--}"
notarize=false
skip_dmg=false
print_cask=false

while [[ $# -gt 0 ]]; do
    case "$1" in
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
        --notarize) notarize=true; shift ;;
        --skip-dmg) skip_dmg=true; shift ;;
        --print-cask) print_cask=true; shift ;;
        -h|--help) usage; exit 0 ;;
        *) usage >&2; exit 2 ;;
    esac
done

cd "$(dirname "$0")/.."
arch="$(uname -m)"
release_dir="$PWD/dist/release"
rm -rf "$release_dir"
mkdir -p "$release_dir"

./scripts/package-app.sh \
    --version "$version" \
    --build-number "$build_number" \
    --bundle-id "$bundle_id" \
    --sign-identity "$sign_identity" \
    --no-register >&2

app_path="$PWD/dist/Rex Glance.app"
codesign --verify --deep --strict "$app_path" >&2

zip_name="RexGlance-${version}-macos-${arch}.zip"
zip_path="$release_dir/$zip_name"
ditto -c -k --keepParent "$app_path" "$zip_path"

notarize_artifact() {
    local artifact="$1"
    if [[ -n "${APPLE_NOTARY_PROFILE:-}" ]]; then
        xcrun notarytool submit "$artifact" --keychain-profile "$APPLE_NOTARY_PROFILE" --wait >&2
    elif [[ -n "${APPLE_NOTARY_KEY_PATH:-}" && -n "${APPLE_NOTARY_KEY_ID:-}" && -n "${APPLE_NOTARY_ISSUER_ID:-}" ]]; then
        xcrun notarytool submit "$artifact" \
            --key "$APPLE_NOTARY_KEY_PATH" \
            --key-id "$APPLE_NOTARY_KEY_ID" \
            --issuer "$APPLE_NOTARY_ISSUER_ID" \
            --wait >&2
    else
        echo "Notarization requires APPLE_NOTARY_PROFILE or APPLE_NOTARY_KEY_PATH + APPLE_NOTARY_KEY_ID + APPLE_NOTARY_ISSUER_ID" >&2
        exit 1
    fi
}

if "$notarize"; then
    if [[ "$sign_identity" == "-" ]]; then
        echo "--notarize requires a Developer ID --sign-identity" >&2
        exit 2
    fi
    notarize_artifact "$zip_path"
    xcrun stapler staple "$app_path" >&2
    rm -f "$zip_path"
    ditto -c -k --keepParent "$app_path" "$zip_path"
fi

if ! "$skip_dmg"; then
    dmg_name="RexGlance-${version}-macos-${arch}.dmg"
    dmg_path="$release_dir/$dmg_name"
    dmg_stage="$(mktemp -d "$release_dir/.dmg.XXXXXX")"
    trap 'rm -rf "$dmg_stage"' EXIT
    ditto "$app_path" "$dmg_stage/Rex Glance.app"
    ln -s /Applications "$dmg_stage/Applications"
    hdiutil create \
        -volname "Rex Glance ${version}" \
        -srcfolder "$dmg_stage" \
        -ov \
        -format UDZO \
        "$dmg_path" >&2
    rm -rf "$dmg_stage"
    trap - EXIT
    if "$notarize"; then
        codesign --force --timestamp --sign "$sign_identity" "$dmg_path" >&2
        notarize_artifact "$dmg_path"
        xcrun stapler staple "$dmg_path" >&2
    fi
fi

cp "$PWD/rex-plugin/glance.lua" "$release_dir/glance.lua"
cp "$PWD/scripts/glance-remote" "$release_dir/glance-remote"
cp "$PWD/scripts/glance-tunnel.sh" "$release_dir/glance-tunnel.sh"

(
    cd "$release_dir"
    shasum -a 256 * > .SHA256SUMS.tmp
    mv .SHA256SUMS.tmp SHA256SUMS.txt
)

zip_sha="$(shasum -a 256 "$zip_path" | awk '{print $1}')"
echo "Release artifacts ready in $release_dir:" >&2
ls -lh "$release_dir" >&2

if "$print_cask"; then
    cat <<CASK
cask "rex-glance" do
  version "${version}"
  sha256 "${zip_sha}"

  url "https://github.com/nhiquach/rex-glance/releases/download/v#{version}/RexGlance-#{version}-macos-${arch}.zip"
  name "Rex Glance"
  desc "Ephemeral native macOS floating HUD for inspecting coding agent diffs and assets in Rex"
  homepage "https://github.com/nhiquach/rex-glance"

  depends_on macos: ">= :sequoia"
  depends_on arch: :${arch}

  app "Rex Glance.app"
  binary "#{appdir}/Rex Glance.app/Contents/MacOS/glance"

  caveats <<~EOS
    Early pilot builds are ad-hoc signed. If macOS Gatekeeper blocks launch, run:
      xattr -dr com.apple.quarantine "#{appdir}/Rex Glance.app"

    To enable Rex keybindings (Cmd+G / Shift+Cmd+G / Ctrl+Cmd+G):
      mkdir -p ~/.config/rex
      curl -fsSL https://github.com/nhiquach/rex-glance/releases/download/v#{version}/glance.lua -o ~/.config/rex/glance.lua
    Then add to ~/.config/rex/init.lua and run \`rex config reload\`:
      local glance = require("glance")
      glance.setup({ key = "cmd+g", diff_key = "shift+cmd+g", inbox_key = "ctrl+cmd+g" })

    Optional: run \`glance skill setup\` so coding agents auto-discover Rex Glance.
  EOS
end
CASK
fi
