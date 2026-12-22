#!/bin/bash
# Publishes the version in Resources/Info.plist as a GitHub release.
# Needs the GitHub command line tool (gh). The notes come from CHANGELOG.md.
#
#   ./scripts/release.sh --dry-run    build, test and pack only
#   ./scripts/release.sh              the same, then publish
set -euo pipefail
cd "$(dirname "$0")/.."

version="$(/usr/libexec/PlistBuddy -c 'Print CFBundleShortVersionString' Resources/Info.plist)"
tag="v$version"
repo="$(git remote get-url origin | sed -E 's#^(https://github.com/|git@github.com:)##; s#\.git$##')"
notes="$(awk -v v="## $version" '$0 == v {on = 1; next} /^## / {on = 0} on' CHANGELOG.md)"
[[ -n "${notes//[[:space:]]/}" ]] || { echo "CHANGELOG.md has no section for $version." >&2; exit 1; }

if [[ "${1:-}" != --dry-run ]]; then
    [[ -z "$(git status --porcelain)" ]] || { echo "Commit your changes first." >&2; exit 1; }
    git fetch -q origin
    [[ "$(git rev-parse HEAD)" == "$(git rev-parse origin/main)" ]] || { echo "Push main first." >&2; exit 1; }
    ! gh release view "$tag" -R "$repo" >/dev/null 2>&1 || { echo "$tag exists already. Raise the version in Resources/Info.plist." >&2; exit 1; }
fi

./scripts/test.sh
ARCHS="arm64 x86_64" ./scripts/build.sh
rm -rf build/release
mkdir -p build/release
if /usr/bin/codesign -dv "build/Spatial Audio.app" 2>&1 | grep -q "Signature=adhoc"; then
    echo "Not signed with a certificate, so everybody would have to allow the app again. Run scripts/make-certificate.sh." >&2
    exit 1
fi
(cd build && /usr/bin/ditto -c -k --norsrc --noextattr --keepParent "Spatial Audio.app" release/SpatialAudio.zip)
(cd build/release && shasum -a 256 SpatialAudio.zip > SpatialAudio.zip.sha256 && cat SpatialAudio.zip.sha256)

[[ "${1:-}" != --dry-run ]] || { echo "Packed $tag, not published."; exit 0; }
gh release create "$tag" -R "$repo" --target "$(git rev-parse HEAD)" --title "Spatial Audio $version" --notes "$notes" \
    build/release/SpatialAudio.zip build/release/SpatialAudio.zip.sha256
