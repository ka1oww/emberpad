#!/bin/zsh
# Builds the ink engine's shaders (Shaders/InkEngine.metal) into the two libraries the app carries,
# Apps/EmberPad/InkEngine/InkEngine-{iphoneos,iphonesimulator}.metallib, and records the source they were made from.
#
#     scripts/build-ink-shaders.sh
#
# Run it after any change to the shaders and commit what it writes; scripts/check_ink_shaders.py fails until you do.
# Only this script needs Xcode's Metal toolchain (`xcodebuild -downloadComponent MetalToolchain`). Building the app
# does not.
set -euo pipefail
ROOT=${0:A:h:h}
SOURCE=$ROOT/Shaders/InkEngine.metal
OUT=$ROOT/Apps/EmberPad/InkEngine
WORK=$(mktemp -d)
trap 'rm -rf "$WORK"' EXIT

build() { # <sdk> <READS_TILE> <minimum version flag>
    # Built from a copy in a plain folder, so no path of this Mac's ends up in the library.
    cp "$SOURCE" "$WORK/InkEngine.metal"
    ( cd "$WORK" && xcrun -sdk "$1" metal -std=ios-metal2.4 -O2 "$3" -DREADS_TILE="$2" -o "$1.metallib" InkEngine.metal )
    mv "$WORK/$1.metallib" "$OUT/InkEngine-$1.metallib"
}
build iphoneos 1 -mios-version-min=17.5
build iphonesimulator 0 -mios-simulator-version-min=17.5
python3 -I "$ROOT/scripts/check_ink_shaders.py" --record
