#!/bin/bash
# [T-ios-aojit] Assemble generated AOJIT images into libish_aot.a.
# Images are deliberately untracked: deps/aot/aot_<name>.S comes from
# scripts/record_aojit_macos.sh (tools/jit_aot/gen.py) on an Apple arm64 Mac.
# The app force-loads the archive: each image registers itself from a
# constructor, and a plain -l would drop objects nothing references.
#
# PLATFORM=iphoneos (default) -> deps/libs/libish_aot.a
# PLATFORM=iphonesimulator   -> deps/libs/iphonesimulator/libish_aot.a
# PLATFORM=macosx             -> deps/libs/macosx/libish_aot.a
# AOJIT_EXPECTED_IMAGES=N     fail unless exactly N images are present (0: any)
# AOJIT_JOBS=N                images assembled at once (default 2; large images
#                             take several GB of memory each)
# Written for the bash 3.2 that macOS ships: no wait -n, and empty arrays are
# expanded as ${a[@]+"${a[@]}"} because set -u rejects "${a[@]}" there.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
AOT_DIR="$SCRIPT_DIR/aot"
MIN_IOS="${IOS_DEPLOYMENT_TARGET:-15.5}"
PLATFORM="${PLATFORM:-iphoneos}"
EXPECTED="${AOJIT_EXPECTED_IMAGES:-0}"
JOBS="${AOJIT_JOBS:-2}"
case "$PLATFORM" in
    iphoneos)
        OBJ_DIR="$AOT_DIR/.build"
        OUT_DIR="$SCRIPT_DIR/libs"
        MIN_FLAG="-miphoneos-version-min=$MIN_IOS"
        ;;
    iphonesimulator)
        OBJ_DIR="$AOT_DIR/.build-iphonesimulator"
        OUT_DIR="$SCRIPT_DIR/libs/iphonesimulator"
        MIN_FLAG="-mios-simulator-version-min=$MIN_IOS"
        ;;
    macosx)
        OBJ_DIR="$AOT_DIR/.build-macosx"
        OUT_DIR="$SCRIPT_DIR/libs/macosx"
        MIN_FLAG="-mmacosx-version-min=${MACOS_DEPLOYMENT_TARGET:-14.0}"
        ;;
    *) echo "unknown PLATFORM=$PLATFORM (iphoneos|iphonesimulator|macosx)" >&2; exit 1 ;;
esac
OUT="$OUT_DIR/libish_aot.a"
SDK="$(xcrun --sdk "$PLATFORM" --show-sdk-path)"
mkdir -p "$OBJ_DIR" "$OUT_DIR"
# Do not reuse objects assembled for another SDK, minimum OS, compiler or
# changed source. One stamp covers the whole set, so any input change forces
# every object to be rebuilt rather than trusting mtimes alone.
CONFIG="$PLATFORM|$MIN_FLAG|$SDK|$(xcrun --sdk "$PLATFORM" clang --version | head -1)"
shopt -s nullglob
images=("$AOT_DIR"/aot_*.S)
for src in ${images[@]+"${images[@]}"}; do
    CONFIG="$CONFIG\\n$(shasum -a 256 "$src")"
done
CONFIG_HASH="$(printf '%b' "$CONFIG" | shasum -a 256 | awk '{print $1}')"
STAMP="$OBJ_DIR/.aojit-config-sha256"
if [ ! -f "$STAMP" ] || [ "$(cat "$STAMP")" != "$CONFIG_HASH" ]; then
    rm -rf "$OBJ_DIR"
    mkdir -p "$OBJ_DIR"
    printf '%s\n' "$CONFIG_HASH" > "$STAMP"
fi
rm -f "$OUT"

images=("$AOT_DIR"/aot_*.S)
nimages=0
for src in ${images[@]+"${images[@]}"}; do nimages=$((nimages + 1)); done
if [ "$EXPECTED" -gt 0 ] && [ "$nimages" -ne "$EXPECTED" ]; then
    echo "expected $EXPECTED AOJIT images, found $nimages in $AOT_DIR" >&2
    exit 1
fi

objs=()
batch=()
for src in ${images[@]+"${images[@]}"}; do
    obj="$OBJ_DIR/$(basename "${src%.S}").o"
    objs+=("$obj")
    # Assembling the large images takes minutes: skip unchanged ones.
    if [ "$obj" -nt "$src" ]; then
        echo "unchanged $(basename "$src")"
        continue
    fi
    echo "assembling $(basename "$src") ($(du -h "$src" | cut -f1)) for $PLATFORM"
    xcrun --sdk "$PLATFORM" clang -c -arch arm64 -isysroot "$SDK" \
        "$MIN_FLAG" -o "$obj.tmp" "$src" && mv "$obj.tmp" "$obj" &
    batch+=("$!")
    if [ "${#batch[@]}" -ge "$JOBS" ]; then
        for pid in "${batch[@]}"; do wait "$pid"; done
        batch=()
    fi
done
for pid in ${batch[@]+"${batch[@]}"}; do wait "$pid"; done

if [ "$nimages" -eq 0 ]; then
    # No images: a stub member so -force_load still has an archive to load.
    echo "no AOT images in $AOT_DIR; building an empty libish_aot.a"
    stub="$OBJ_DIR/aot_none.o"
    echo 'void ish_aot_none(void) {}' | xcrun --sdk "$PLATFORM" clang -x c -c -arch arm64 \
        -isysroot "$SDK" "$MIN_FLAG" -o "$stub" -
    objs=("$stub")
fi

rm -f "$OUT"
xcrun libtool -static -o "$OUT" "${objs[@]}"
echo "built $OUT ($(du -h "$OUT" | cut -f1), $nimages image(s))"
