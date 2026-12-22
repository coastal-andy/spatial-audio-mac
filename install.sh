#!/bin/bash
# Installs or updates Spatial Audio from its latest release on GitHub:
#
#   curl -fsSL https://raw.githubusercontent.com/coastal-andy/spatial-audio-mac/main/install.sh | bash
#
# It downloads the app, checks it, puts it in Applications and opens it. Nothing else on the
# Mac is changed and no administrator password is needed.
#
# APP_DIR: another folder to install to. The app is then neither quit nor opened.
set -euo pipefail

main() {
    local repo="https://github.com/coastal-andy/spatial-audio-mac/releases/latest/download"
    local id="io.github.spotifyspatialaudio"
    local folder="${APP_DIR:-/Applications}"
    local target="$folder/Spatial Audio.app"

    fail() { echo "$1" >&2; exit 1; }
    id_of() { /usr/bin/defaults read "$1/Contents/Info" CFBundleIdentifier 2>/dev/null || true; }
    # True if macOS takes the second app for an update of the first, and so keeps its permissions.
    is_update() {
        local rule
        rule="$(/usr/bin/codesign -d -r- "$1" 2>/dev/null | sed -n 's/^.*designated => //p')"
        [[ -n "$rule" ]] && /usr/bin/codesign --verify -R="$rule" "$2" 2>/dev/null
    }
    running() { pgrep -f "Spatial Audio.app/Contents/MacOS/(SpatialAudio|SpotifySpatialAudio)$" >/dev/null; }

    [[ "$(uname -s)" == Darwin ]] || fail "This app is for macOS."
    local major minor
    IFS=. read -r major minor _ <<<"$(sw_vers -productVersion).0"
    ((major > 14 || (major == 14 && minor >= 4))) || fail "Spatial Audio needs macOS 14.4 or later."

    work="$(mktemp -d)"
    trap 'rm -rf "$work"' EXIT
    echo "Downloading Spatial Audio..."
    curl -fsSL "$repo/SpatialAudio.zip" -o "$work/SpatialAudio.zip" || fail "The download failed."
    curl -fsSL "$repo/SpatialAudio.zip.sha256" -o "$work/SpatialAudio.zip.sha256" || fail "The download failed."
    (cd "$work" && shasum -a 256 -c SpatialAudio.zip.sha256 >/dev/null) || fail "The download is damaged. Please try again."
    /usr/bin/ditto -x -k "$work/SpatialAudio.zip" "$work/app"
    local new="$work/app/Spatial Audio.app"
    [[ "$(id_of "$new")" == "$id" ]] || fail "The download does not contain Spatial Audio."
    /usr/bin/codesign --verify --deep --strict "$new" || fail "The app is damaged. Please try again."

    if [[ -e "$target" && "$(id_of "$target")" != "$id" ]]; then
        fail "$target is a different app. Please move it away first."
    fi
    if [[ -z "${APP_DIR:-}" ]]; then
        if running; then
            echo "Closing the running version..."
            osascript -e "tell application id \"$id\" to quit" >/dev/null
            for _ in {1..25}; do running || break; sleep 0.2; done
            running && fail "The app did not quit. Quit it from its panel and try again."
        fi
        if [[ -e "$target" ]] && ! is_update "$target" "$new"; then
            # The permission belongs to a copy with another signature. Without the reset macOS
            # shows this one as allowed but delivers silence. This affects this app only.
            tccutil reset AudioCapture "$id" >/dev/null 2>&1 || true
        fi
    fi
    mkdir -p "$folder"
    rm -rf "$target"
    /usr/bin/ditto "$new" "$target"
    echo "Installed version $(/usr/bin/defaults read "$target/Contents/Info" CFBundleShortVersionString) in $folder."
    if [[ -z "${APP_DIR:-}" ]]; then
        open "$target"
        echo "Look for the waveform in the menu bar, then play something. The first time, macOS asks whether the app may hear other apps."
    fi
}

# Everything is in a function, so a download that breaks off cannot run half of it.
main "$@"
