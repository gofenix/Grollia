#!/bin/bash
# Build locally. Never upload, notarize, or change privacy permissions.
set -euo pipefail
root=$(cd "$(dirname "$0")/.." && pwd)
team=993F5N3HV6
bundle=com.gofenix.Grollia
dest=/Applications/Loki.app
derived="$root/.build/release-signed"
app="$derived/Build/Products/Release/Loki.app"
components=("" "/Contents/Library/LoginItems/LokiHost.app" "/Contents/Helpers/LokiMLXWorker")
identifiers=("$bundle" "$bundle.Host" "LokiMLXWorker")

fail() { echo "$*" >&2; exit 1; }

verify() {
    local path=$1 i bin info rule
    codesign --verify --deep --strict "$path"
    for i in "${!components[@]}"; do
        bin="$path${components[$i]}"
        rule="identifier \"${identifiers[$i]}\" and anchor apple generic and certificate 1[field.1.2.840.113635.100.6.2.6] exists and certificate leaf[field.1.2.840.113635.100.6.1.13] exists and certificate leaf[subject.OU] = \"$team\""
        codesign --verify --strict -R "=$rule" "$bin" || fail "Expected Developer ID Application ($team) for $bin"
        info=$(codesign -dv --verbose=4 "$bin" 2>&1)
        [[ "$info" == *"(runtime)"* ]] || fail "Missing hardened runtime for $bin"
    done
    codesign -d --entitlements - --xml "$path" 2>/dev/null | plutil -p - |
        grep -F '"com.apple.security.device.audio-input" => true' >/dev/null || fail "Missing microphone entitlement"
    [[ -s "$path/Contents/Resources/loki-hub.tar.gz" ]] || fail "Missing Home Lab runtime"
    echo "Verified Developer ID Application ($team)  $path"
}

requirement() {
    codesign -dr - "$1" 2>&1 | sed -n 's/^designated => //p'
}

match_builds() {
    local sub old new
    for sub in "${components[@]}"; do
        old=$(requirement "$1$sub")
        new=$(requirement "$2$sub")
        [[ -n "$old" && -n "$new" ]] || fail "Missing designated requirement"
        codesign --verify --strict -R "=$old" "$2$sub"
        codesign --verify --strict -R "=$new" "$1$sub"
    done
    echo "Both builds satisfy each other's designated requirements."
}

case "${1:-build}" in
    verify)
        [[ $# = 2 || $# = 3 ]] || fail "Usage: $0 verify app [other-app]"
        verify "$2"
        if [[ $# = 3 ]]; then verify "$3"; match_builds "$2" "$3"; fi
        exit 0 ;;
    build|install) [[ $# -le 1 ]] || fail "Usage: $0 [build|install]" ;;
    *) fail "Usage: $0 [build|install|verify app [other-app]]" ;;
esac

cd "$root"
security find-identity -v -p codesigning | grep -F '"Developer ID Application:' |
    grep -F "($team)\"" >/dev/null || fail "Developer ID Application ($team) with private key required"
# CudaBuild is a no-op on macOS at the reviewed mlx-swift revision. Allow
# unattended builds only with this exact lockfile; otherwise use Xcode trust.
lock=Loki.xcodeproj/project.xcworkspace/xcshareddata/swiftpm/Package.resolved
flags=(-onlyUsePackageVersionsFromResolvedFile)
if [[ $(shasum -a 256 "$lock" | awk '{print $1}') = 4bb6bba12229ec7d50811388e9e8fabc39d1d40ea6930eb90b25806a260d1566 ]]; then
    flags+=(-skipPackagePluginValidation)
fi
xcodebuild -project Loki.xcodeproj -scheme Loki -configuration Release \
    -destination 'platform=macOS,arch=arm64' -derivedDataPath "$derived" \
    "${flags[@]}" ARCHS=arm64 ONLY_ACTIVE_ARCH=YES build
verify "$app"
[[ ${1:-build} = install ]] || exit 0

[[ ! -L "$dest" ]] || fail "Refusing to replace a symlink"
if [[ -e "$dest" ]]; then
    [[ $(plutil -extract CFBundleIdentifier raw "$dest/Contents/Info.plist") = "$bundle" ]] ||
        fail "Unexpected application at $dest"
    # A previous development build can migrate once. Never change a production identity silently.
    if codesign -dv --verbose=4 "$dest" 2>&1 | grep '^Authority=Developer ID Application:' >/dev/null; then
        match_builds "$dest" "$app"
    fi
fi
stage=$(mktemp -d /Applications/.Loki-install.XXXXXX)
trap 'rm -rf "$stage"' EXIT
ditto "$app" "$stage/Loki.app"
verify "$stage/Loki.app"
xcrun swift "$root/scripts/replace-loki.swift" "$stage/Loki.app" "$dest"
verify "$dest"
open "$dest"
