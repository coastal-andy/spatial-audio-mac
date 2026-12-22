#!/bin/bash
# Builds "build/Spatial Audio.app". Needs only the Xcode Command Line Tools.
#
#   ./scripts/build.sh            build only
#   ./scripts/build.sh install    build, replace the copy in /Applications and open it
#
# ARCHS: processors to build for, such as "arm64 x86_64". The default is this Mac's.
# Signs with the certificate from scripts/make-certificate.sh, or with SIGN_IDENTITY if set.
# Without either, macOS asks for the audio permission again after each changed build.
set -euo pipefail
cd "$(dirname "$0")/.."

id=io.github.spotifyspatialaudio
final="build/Spatial Audio.app"
# Assembled outside the project: codesign rejects the extended attributes that Finder and
# iCloud add to files in folders such as Desktop and Documents.
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
app="$work/Spatial Audio.app"
icon="Resources/AppIcon.png"
store="${SIGN_STORE:-$HOME/Library/Application Support/Spatial Audio Signing}"
keychain="$store/signing.keychain-db"

bins=()
for arch in ${ARCHS:-$(uname -m)}; do
    swift build -c release --arch "$arch" --product SpotifySpatialAudio
    bins+=("$(swift build -c release --arch "$arch" --show-bin-path)/SpotifySpatialAudio")
done

mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources"
/usr/bin/lipo -create "${bins[@]}" -output "$app/Contents/MacOS/SpatialAudio"
/usr/bin/strip -Sx "$app/Contents/MacOS/SpatialAudio" 2>/dev/null # debug symbols contain folder names of this Mac
cp Resources/Info.plist "$app/Contents/Info.plist"

set="$work/AppIcon.iconset"
mkdir -p "$set"
for s in 16 32 128 256; do
    sips -z $s $s "$icon" --out "$set/icon_${s}x${s}.png" >/dev/null
    sips -z $((s * 2)) $((s * 2)) "$icon" --out "$set/icon_${s}x${s}@2x.png" >/dev/null
done
cp "$icon" "$set/icon_512x512.png"
iconutil -c icns "$set" -o "$app/Contents/Resources/AppIcon.icns"

xattr -cr "$app"
if [[ -n "${SIGN_IDENTITY:-}" ]]; then
    /usr/bin/codesign --force --sign "$SIGN_IDENTITY" --identifier "$id" "$app"
elif [[ -e "$keychain" ]]; then
    security unlock-keychain -p "$(cat "$store/password")" "$keychain"
    /usr/bin/codesign --force --timestamp=none --keychain "$keychain" --sign "$(cat "$store/identity")" --identifier "$id" "$app"
else
    /usr/bin/codesign --force --sign - --identifier "$id" "$app"
fi
mkdir -p build
rm -rf "$final"
ditto --norsrc --noextattr "$app" "$final"
echo "Built $final"

[[ "${1:-}" == install ]] || exit 0

# True if macOS takes the second app for an update of the first, and so keeps its permissions.
is_update() {
    local rule
    rule="$(/usr/bin/codesign -d -r- "$1" 2>/dev/null | sed -n 's/^.*designated => //p')"
    [[ -n "$rule" ]] && /usr/bin/codesign --verify -R="$rule" "$2" 2>/dev/null
}
id_of() { defaults read "$1/Contents/Info" CFBundleIdentifier 2>/dev/null || true; }
target="/Applications/Spatial Audio.app"
renamed="/Applications/Spotify Spatial Audio.app" # name of version 2
if [[ -e "$target" && "$(id_of "$target")" != "$id" ]]; then
    echo "Not replacing $target: it is a different app." >&2
    exit 1
fi
installed="$target"
[[ ! -e "$target" && "$(id_of "$renamed")" == "$id" ]] && installed="$renamed"

running() { pgrep -f "Spatial Audio.app/Contents/MacOS/(SpatialAudio|SpotifySpatialAudio)$" >/dev/null; }
if running; then
    osascript -e "tell application id \"$id\" to quit"
    for _ in {1..25}; do running || break; sleep 0.2; done
    if running; then echo "The app did not quit. Quit it from its panel and try again." >&2; exit 1; fi
fi
if [[ -e "$installed" ]] && ! is_update "$installed" "$final"; then
    # The old permission no longer matches this build. Without the reset macOS shows it as
    # allowed but delivers silence. This touches the permission of this app only.
    tccutil reset AudioCapture "$id" >/dev/null 2>&1 || true
fi
rm -rf "$target"
ditto "$final" "$target"
[[ "$(id_of "$renamed")" == "$id" ]] && rm -rf "$renamed"
open "$target"
echo "Installed $target"
