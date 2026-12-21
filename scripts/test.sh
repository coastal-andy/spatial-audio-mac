#!/bin/bash
# Runs the audio tests. Works with Xcode or with the Command Line Tools alone.
set -euo pipefail
cd "$(dirname "$0")/.."
dev="$(xcode-select -p)"
flags=()
if [[ "$dev" == *CommandLineTools* ]]; then
    fw="$dev/Library/Developer/Frameworks"
    flags=(-Xswiftc "-F$fw" -Xlinker "-F$fw" -Xlinker -rpath -Xlinker "$fw"
           -Xlinker -rpath -Xlinker "$dev/Library/Developer/usr/lib")
fi
exec swift test ${flags[@]+"${flags[@]}"} "$@"
