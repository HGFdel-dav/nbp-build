#!/bin/sh
# macOS host Foundation test only; never builds/signs/installs an iOS app.
set -eu
case "$(uname -s)" in Darwin) ;; *) echo 'NOT_RUN: Apple Foundation host required; no native execution'; exit 2;; esac
command -v xcrun >/dev/null || { echo 'NOT_RUN: Xcode tools absent'; exit 2; }
ROOT=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
command -v python3 >/dev/null || { echo 'NOT_RUN: Python3 diagnostic supervisor absent'; exit 2; }
exec python3 -B "$ROOT/Tools/native_test_driver.py"
