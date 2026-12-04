#!/bin/sh
# macOS host Foundation test only; never builds/signs/installs an iOS app.
set -eu
case "$(uname -s)" in Darwin) ;; *) echo 'NOT_RUN: Apple Foundation host required; no native execution'; exit 2;; esac
command -v xcrun >/dev/null || { echo 'NOT_RUN: Xcode tools absent'; exit 2; }
ROOT=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
TEMP=$(mktemp -d "${TMPDIR:-/tmp}/mgb-native.XXXXXX")
trap 'rm -rf "$TEMP"' EXIT INT TERM
for TEST in native_foundation binding_order_native transport_native; do
 xcrun --sdk macosx clang -fobjc-arc -fblocks -Wall -Wextra -Werror -O1 \
  -I "$ROOT/Sources" "$ROOT/Sources/MGBHandshake.m" "$ROOT/Sources/MGBTransportLease.m" \
  "$ROOT/Sources/MGBConnectionEvents.m" "$ROOT/Tests/$TEST.m" \
  -framework Foundation -framework Security -o "$TEMP/$TEST"
 "$TEMP/$TEST"
done
