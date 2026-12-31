#!/bin/bash
# Record the AOJIT images of the iOS 15.5 candidate on an Apple arm64 Mac and
# assemble deps/libs/libish_aot.a, following deps/ish/benchmark/aojit/README.md
# ("Regenerate"), with the app's own rootfs as the recording base:
#
#   - one realfs rootfs from the Alpine 3.21.0 minirootfs the app bundles
#     (deps/prepare_alpine_rootfs.sh), never upgraded: musl, busybox, zlib,
#     libcrypto3 and libssl3 keep the bundled build-ids (checked before and
#     after the package install); every other module is what `apk add`
#     installs today, the build an app user gets;
#   - TLS certificates made on the host (a guest openssl could pull a newer
#     libcrypto3 into the rootfs);
#   - the sshd of the ssh/scp workload in a second ish on a fakefs rootfs
#     (sshd rejects a realfs /var/empty that is not owned by root);
#   - one image per ish run, one run at a time (workloads share ports
#     8450-8452 and 8470 and their work directories);
#   - an AOT-only CLI (-Djit_emit=false, as in the app) must accept an image
#     and run blocks from it before the archive is built.
#
# Images (25): the official app catalog (OpenMinis ios-v1.17-beta-build16,
# AOJITCatalog.swift). Its PCRE2 workload is not in the public tree; use the
# public rg/rg_train.sh workload instead. It exercises `rg -P`, which loads
# libpcre2-8.so.0, while the other rg image is not put in the app catalog.
# images.json's gh, rg and pyssl app images remain excluded.
#
# usage: record_aojit_macos.sh [work dir]      (default: $RUNNER_TEMP/aojit)
# Needs: Xcode (iphoneos SDK), meson, ninja, Homebrew llvm + lld (guest VDSO),
# libarchive (fakefsify), openssl@3, and a python3 on PATH with tqdm.
# Writes: deps/aot/aot_<name>.S, deps/libs/libish_aot.a, <work>/logs/.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
WORK="${1:-${RUNNER_TEMP:-$ROOT/.tmp}/aojit}"
ISH="$ROOT/deps/ish"
OUT="$ROOT/deps/aot"
LOGS="$WORK/logs"
MINIROOTFS=alpine-minirootfs-3.21.0-aarch64.tar.gz
MINIROOTFS_URL="https://dl-cdn.alpinelinux.org/alpine/v3.21/releases/aarch64/$MINIROOTFS"
MINIROOTFS_SHA256=f31202c4070c4ef7de9e157e1bd01cb4da3a2150035d74ea5372c5e86f1efac1
SSH_PORT=2222
EXPECTED_IMAGES=25

# name, module substring (ISH_JIT_RECORD_MOD), workload under /tmp/aojit;
# the same values as benchmark/aojit/images.json.
IMAGES="
musl ld-musl shell/musl_train.sh
busybox /bin/busybox busybox/busybox_train.sh
zlib libz.so zlib/zlib_train.sh
crypto libcrypto.so net/tls_train.sh
ssl libssl.so net/tls_train.sh
python libpython3.12 py/python_train.sh
node /usr/bin/node node/node_train.sh
sqlite libsqlite3.so net/sqlite_train.sh
pcre2 libpcre2-8.so.0 rg/rg_train.sh
imaging PIL/_imaging.cpython pil/pil_train.sh
webp libwebp.so pil/pil_train.sh
jpeg libjpeg.so pil/pil_train.sh
numpy _multiarray_umath doc/numpy_train.sh
ssh /usr/bin/ssh ssh/ssh_train.sh
scp /usr/bin/scp ssh/ssh_train.sh
pyjson lib-dynload/_json.cpython-312 pyext/pyext_train.sh
pyhashlib lib-dynload/_hashlib.cpython-312 pyext/pyext_train.sh
pyblake2 lib-dynload/_blake2.cpython-312 pyext/pyext_train.sh
pystruct lib-dynload/_struct.cpython-312 pyext/pyext_train.sh
pydatetime lib-dynload/_datetime.cpython-312 pyext/pyext_train.sh
pybinascii lib-dynload/binascii.cpython-312 pyext/pyext_train.sh
pymath lib-dynload/math.cpython-312 pyext/pyext_train.sh
pyzlib lib-dynload/zlib.cpython-312 pyext/pyext_train.sh
pysocket lib-dynload/_socket.cpython-312 pyext/pyext_train.sh
pyselect lib-dynload/select.cpython-312 pyext/pyext_train.sh
"
# images.json's apk set, excluding only openssl (certificates come from the
# host). ripgrep is included specifically for the PCRE2 -P workload; the extra
# rg workload is NOT recorded as an app image.
APK_PACKAGES="python3=3.12.16-r0 py3-pip zlib=1.3.1-r2 nodejs=22.23.5-r0 bzip2 sqlite-libs=3.48.0-r4
pcre2=10.43-r1 py3-numpy=2.1.3-r0 py3-pandas py3-matplotlib py3-pillow=11.0.0-r0
npm=10.9.1-r0 py3-reportlab py3-lxml py3-requests py3-httpx py3-jwt py3-cryptography py3-beautifulsoup4
libwebp=1.4.0-r0 libjpeg-turbo=3.0.4-r0 openssh-client-default=9.9_p2-r1
openssh-client-common=9.9_p2-r1 ripgrep"
PIP_PACKAGES="python-pptx"
NPM_PACKAGES="cf@1.0.0-beta.6 @modelcontextprotocol/server-filesystem @modelcontextprotocol/server-memory
@modelcontextprotocol/server-everything @upstash/context7-mcp mcp-remote firecrawl-mcp
@modelcontextprotocol/server-github"

say() { echo "== $*"; }
die() { echo "FAIL: $*" >&2; exit 1; }

[ "$(uname -s)" = Darwin ] || die 'AOJIT recording needs macOS'
[ "$(uname -m)" = arm64 ] || die 'AOJIT recording needs an Apple arm64 host'
for tool in meson ninja xcrun nm ar otool shasum hdiutil curl python3 brew; do
    command -v "$tool" > /dev/null || die "missing $tool"
done
python3 -c 'import tqdm' 2> /dev/null || die 'python3 on PATH has no tqdm (tools/jit_aot/gen.py needs it)'
OPENSSL="$(brew --prefix openssl@3)/bin/openssl"
LLD_BIN="$(brew --prefix lld)/bin"
[ -x "$OPENSSL" ] || die "missing $OPENSSL"
[ -x "$(brew --prefix llvm)/bin/clang" ] && [ -x "$LLD_BIN/ld.lld" ] || die 'missing Homebrew llvm/lld (guest VDSO)'
EXPECTED_ISH_COMMIT=8a61cd5d3a6e226d6a56cfd556123b8658225f69
ISH_COMMIT="$(git -C "$ISH" rev-parse HEAD)"
[ "$ISH_COMMIT" = "$EXPECTED_ISH_COMMIT" ] || die "unexpected recorder engine commit: $ISH_COMMIT"
python3 "$ROOT/scripts/patch_ish_uname.py" --apply "$ISH"
python3 "$ROOT/scripts/patch_ish_uname.py" --verify "$ISH"
# The CLI recorder needs the upstream engine, not the App's runtime gate.
# Reject unexpected deltas in the original tree *before* isolating the CLI.
APP_JIT=0
ISH_DIRTY="$(git -C "$ISH" status --porcelain --untracked-files=all)"
if [ -n "$ISH_DIRTY" ]; then
    while IFS= read -r status_line; do
        case "$status_line" in
            " M kernel/uname.c"|"?? build-ios/"*|"?? build-native/"*) ;;
            " M asbestos/guest-arm64/jit.c")
                python3 "$ROOT/scripts/patch_ish_runtime_jit.py" --verify "$ISH"
                APP_JIT=1 ;;
            *) die 'recorder engine has source changes or unexpected untracked files' ;;
        esac
    done <<< "$ISH_DIRTY"
fi
RECORDER_TREE=
if [ "$APP_JIT" = 1 ]; then
    # Both Meson builds and all workloads must use the same pinned CLI.
    # Never restore or rewrite the App checkout, even on cancellation.
    mkdir -p "$WORK"
    RECORDER_TREE="$(mktemp -d "$WORK/recorder-ish.XXXXXXXX")"
    trap 'rm -rf -- "$RECORDER_TREE"' EXIT
    git clone --quiet --local --no-hardlinks --no-checkout -- "$ISH" "$RECORDER_TREE"
    ISH="$RECORDER_TREE"
    git -C "$ISH" checkout --quiet --detach "$EXPECTED_ISH_COMMIT"
    python3 "$ROOT/scripts/patch_ish_uname.py" --apply "$ISH"
    python3 "$ROOT/scripts/patch_ish_uname.py" --verify "$ISH"
    RECORDER_DIRTY="$(git -C "$ISH" status --porcelain --untracked-files=all)"
    [ "$RECORDER_DIRTY" = ' M kernel/uname.c' ] || die 'unexpected isolated recorder source delta'
fi
git -C "$ISH" diff --quiet "$EXPECTED_ISH_COMMIT" -- asbestos/guest-arm64/jit.c \
    || die 'recorder must use the pinned upstream jit.c'
SUITE="$ISH/benchmark/aojit"
RECORD="$ISH/tools/jit_aot/record.sh"

# Host PATH for record.sh and gen.py (the python3 with tqdm first). ish copies
# its environment into the guest (about 4 KB at most), so every ish runs with
# this small fixed environment instead of the runner's; the guest only finds
# its own /usr/bin, /bin, ... on it.
HOST_PATH="$(dirname "$(command -v python3)"):/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin"
run() { env -i PATH="$HOST_PATH" HOME=/root LANG=C.UTF-8 TERM=dumb "$@"; }

mkdir -p "$WORK" "$LOGS"
rm -rf "$OUT" "$ROOT"/deps/aot/.build* "$ROOT"/deps/aot/.build-iphonesimulator "$ROOT"/deps/aot/.build-macosx
mkdir -p "$OUT"
{ sw_vers; sysctl -n hw.memsize hw.ncpu; df -h "$WORK"; xcrun --sdk iphoneos --show-sdk-version; } > "$LOGS/host.txt" 2>&1 || true

# The rootfs trees and build directories live on a case-sensitive volume (the
# runner's APFS is case-insensitive; Linux package trees can differ by case).
VOL="$WORK/vol"
SSHD_PID=
cleanup() {
    local rc=$?
    trap - EXIT
    if [ -n "$SSHD_PID" ]; then
        kill "$SSHD_PID" 2> /dev/null || true
        sleep 1
        kill -9 "$SSHD_PID" 2> /dev/null || true
    fi
    if mount | grep -q " on $VOL "; then hdiutil detach "$VOL" -force > /dev/null 2>&1 || true; fi
    if [ -n "$RECORDER_TREE" ]; then rm -rf -- "$RECORDER_TREE"; fi
    # Never leave a buildable-looking archive behind when a later gate fails.
    if [ "$rc" -ne 0 ]; then rm -f "$ROOT/deps/libs/libish_aot.a"; fi
    exit "$rc"
}
trap cleanup EXIT
rm -rf "$VOL" "$WORK/vol.sparseimage"
hdiutil create -quiet -size 60g -type SPARSE -fs 'Case-sensitive APFS' -volname AOJIT "$WORK/vol.sparseimage"
mkdir -p "$VOL"
hdiutil attach -quiet -nobrowse -mountpoint "$VOL" "$WORK/vol.sparseimage"

say "recorder: ish $ISH_COMMIT, -Djit=true -Djit_emit=true (asserts off, as in the app's libish)"
COMMON=(--buildtype=release -Db_ndebug=true -Dlog= -Dkernel=ish -Dengine=asbestos -Dguest_arch=arm64 -Djit=true)
PATH="$PATH:$LLD_BIN" meson setup "$VOL/build-jit" "$ISH" "${COMMON[@]}" -Djit_emit=true > "$LOGS/meson-jit.log" 2>&1 \
    || { tail -40 "$LOGS/meson-jit.log"; die 'meson setup (recorder)'; }
PATH="$PATH:$LLD_BIN" ninja -C "$VOL/build-jit" ish tools/fakefsify > "$LOGS/ninja-jit.log" 2>&1 \
    || { tail -40 "$LOGS/ninja-jit.log"; die 'ninja (recorder)'; }
JIT="$VOL/build-jit/ish"
FAKEFSIFY="$VOL/build-jit/tools/fakefsify"
[ -s "$VOL/build-jit/vdso/arm64/libvdso.so.elf" ] || die 'guest VDSO not built (llvm/lld)'

say "rootfs: $MINIROOTFS"
curl -fsSL --retry 3 -o "$WORK/$MINIROOTFS" "$MINIROOTFS_URL"
echo "$MINIROOTFS_SHA256  $WORK/$MINIROOTFS" | shasum -a 256 -c - > /dev/null || die "$MINIROOTFS digest differs"
R="$VOL/rootfs"
mkdir -p "$R"
tar -xzf "$WORK/$MINIROOTFS" -C "$R"
# realfs maps these /dev paths to devices when a placeholder file exists
# (fs/real.c realfs_devnum_for_path); /proc and /dev/pts are mounted by ish.
mkdir -p "$R/dev/pts" "$R/proc" "$R/tmp"
for d in null zero full random urandom tty console ptmx; do : > "$R/dev/$d"; done
printf 'nameserver 8.8.8.8\nnameserver 1.1.1.1\n' > "$R/etc/resolv.conf"
python3 "$ROOT/scripts/aojit_ci.py" core "$R" | tee "$LOGS/core-before.txt"

say 'packages: apk add (no upgrade), pip, npm'
# shellcheck disable=SC2086
run "$JIT" -r "$R" /sbin/apk add --no-progress $APK_PACKAGES > "$LOGS/apk.log" 2>&1 \
    || { tail -40 "$LOGS/apk.log"; die 'apk add'; }
run "$JIT" -r "$R" /sbin/apk info -v > "$LOGS/apk-installed.txt" 2>&1 || die 'apk info -v'
run "$JIT" -r "$R" /bin/sh -c 'for c in node npm ssh scp; do command -v "$c" || exit 1; done' \
    > "$LOGS/package-commands.txt" 2>&1 || { cat "$LOGS/package-commands.txt"; die 'required AOJIT package commands missing'; }
# shellcheck disable=SC2086
run "$JIT" -r "$R" /usr/bin/pip install --disable-pip-version-check --break-system-packages $PIP_PACKAGES \
    > "$LOGS/pip.log" 2>&1 || { tail -40 "$LOGS/pip.log"; die 'pip install'; }
# shellcheck disable=SC2086
run "$JIT" -r "$R" /bin/sh -c "npm i -g --no-audit --no-fund $(echo $NPM_PACKAGES)" \
    > "$LOGS/npm.log" 2>&1 || { tail -40 "$LOGS/npm.log"; die 'npm i -g'; }
python3 "$ROOT/scripts/aojit_ci.py" core "$R" | tee "$LOGS/core-after.txt"

say 'suite -> /tmp/aojit, inputs, certificates'
run "$SUITE/install.sh" "$JIT" "$R" > "$LOGS/install.log" 2>&1 || { tail -40 "$LOGS/install.log"; die 'install.sh'; }
python3 "$ROOT/scripts/patch_aojit_node_workload.py" --apply "$R"
python3 "$ROOT/scripts/patch_aojit_node_workload.py" --verify "$R"
printf 'ab\n' > "$R/tmp/aojit/pcre-smoke.txt"
PCRE_SMOKE="$(run "$JIT" -r "$R" /usr/bin/rg -P 'a(?=b)' /tmp/aojit/pcre-smoke.txt)" \
    || die 'ripgrep was not built with PCRE2 support'
[ "$PCRE_SMOKE" = 'ab' ] || die 'PCRE2 smoke test returned unexpected output'
echo 'PASS rg -P PCRE2 smoke' > "$LOGS/pcre-smoke.txt"
(
    cd "$R/tmp/aojit/net"
    "$OPENSSL" req -x509 -newkey rsa:2048 -nodes -keyout rsa.key -out rsa.crt -days 30 -subj /CN=localhost \
        -addext subjectAltName=DNS:localhost,IP:127.0.0.1 2> /dev/null
    "$OPENSSL" req -x509 -newkey ec -pkeyopt ec_paramgen_curve:P-256 -nodes -keyout ec.key -out ec.crt -days 30 \
        -subj /CN=localhost -addext subjectAltName=DNS:localhost,IP:127.0.0.1 2> /dev/null
    cat "$R/etc/ssl/certs/ca-certificates.crt" rsa.crt ec.crt > ca_bundle.pem
)
[ -s "$R/tmp/aojit/net/rsa.crt" ] && [ -s "$R/tmp/aojit/net/ec.crt" ] || die 'certificates'

say "sshd on 127.0.0.1:$SSH_PORT in a second ish (fakefs)"
S="$VOL/ssh-rootfs"
"$FAKEFSIFY" "$WORK/$MINIROOTFS" "$S" > "$LOGS/fakefsify.log" 2>&1 || die 'fakefsify'
run "$JIT" -f "$S" /bin/sh -c 'printf "nameserver 8.8.8.8\n" > /etc/resolv.conf && apk add --no-progress openssh-server openssh-sftp-server openssh-client-common=9.9_p2-r1 && command -v scp' \
    > "$LOGS/sshd-apk.log" 2>&1 || { tail -40 "$LOGS/sshd-apk.log"; die 'sshd packages/scp server command'; }
run "$JIT" -r "$R" /bin/sh /tmp/aojit/ssh/keys.sh > "$WORK/client-keys.pub"
# env, not run(): env execs ish, so $! is the ish process itself.
env -i PATH="$HOST_PATH" HOME=/root LANG=C.UTF-8 TERM=dumb \
    "$JIT" -f "$S" /bin/sh -c "$(cat "$SUITE/guest/ssh/server.sh")" sh "$SSH_PORT" \
    < "$WORK/client-keys.pub" > "$LOGS/sshd.log" 2>&1 &
SSHD_PID=$!
SSH_OPTS="-p $SSH_PORT -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o BatchMode=yes -o ConnectTimeout=5"
ready=0
for _ in $(seq 1 60); do
    kill -0 "$SSHD_PID" 2> /dev/null || { cat "$LOGS/sshd.log" >&2; die 'sshd exited'; }
    if run ISH_JIT_PIC=1 "$JIT" -r "$R" /bin/sh -c "ssh $SSH_OPTS root@127.0.0.1 true" < /dev/null > /dev/null 2>&1; then ready=1; break; fi
    sleep 2
done
[ "$ready" = 1 ] || { cat "$LOGS/sshd.log" >&2; die 'sshd not reachable'; }

say 'recording, one image at a time'
: > "$LOGS/record-summary.txt"
echo "$IMAGES" | while read -r name module workload; do
    [ -n "$name" ] || continue
    start=$(date +%s)
    if run RECORDING="$WORK/rec-$name.jsonl" AOJIT_SSH="127.0.0.1:$SSH_PORT" /usr/bin/time -l \
        sh "$RECORD" "$JIT" "$R" "/tmp/aojit/$workload" "$OUT/aot_$name.S" "$module" \
        < /dev/null > "$LOGS/record-$name.txt" 2>&1; then
        status=ok
    else
        status=failed
        rm -f "$OUT/aot_$name.S"
    fi
    if grep -Eqi '❌|⚠️.*exited [1-9][0-9]*' "$LOGS/record-$name.txt"; then
        status=failed
        rm -f "$OUT/aot_$name.S"
    fi
    if [ -f "$WORK/rec-$name.jsonl.log" ]; then mv "$WORK/rec-$name.jsonl.log" "$LOGS/workload-$name.log"; fi
    rm -f "$WORK/rec-$name.jsonl"   # a recording runs to hundreds of MB; the .S is kept
    echo "$name $status $(( $(date +%s) - start ))s" | tee -a "$LOGS/record-summary.txt"
done
kill "$SSHD_PID" 2> /dev/null || true
wait "$SSHD_PID" 2> /dev/null || true
SSHD_PID=
if grep -q ' failed ' "$LOGS/record-summary.txt"; then
    # Preserve actionable context for the public build-evidence artifact and
    # runner log. record-*.txt describes recorder/runtime setup; workload-*.log
    # contains the guest command's actual stdout/stderr and the likely cause.
    while read -r name status _; do
        [ "$status" = failed ] || continue
        for log in "$LOGS/record-$name.txt" "$LOGS/workload-$name.log"; do
            [ -f "$log" ] || continue
            echo "--- failed AOJIT $name: $log"
            tail -150 "$log"
        done
    done < "$LOGS/record-summary.txt"
    die 'some images were not recorded (full failed-workload tails above; logs retained for artifact upload)'
fi
python3 "$ROOT/scripts/aojit_ci.py" verify "$OUT" | tee "$LOGS/verify.txt"

ABI="$(run ISH_JIT_PIC=1 "$JIT" -r "$R" /bin/cat /proc/ish/jit | sed -n 's/^images: .*(abi \([0-9a-f]*\)).*/\1/p')"
[ -n "$ABI" ] || die 'recorder abi'
say "recorder abi $ABI"
# Check every recorded image against the official 25-entry catalog before
# spending time assembling/linking anything. This rejects newer APK builds.
python3 "$ROOT/scripts/aojit_ci.py" manifest "$OUT" "$R" "$ABI" - "$LOGS/aojit-manifest.json" \
    "ish_commit=$ISH_COMMIT" "minirootfs=$MINIROOTFS" "minirootfs_sha256=$MINIROOTFS_SHA256"

say 'AOT-only CLI (-Djit_emit=false, as in the app) with the pyjson image'
PATH="$PATH:$LLD_BIN" meson setup "$VOL/build-aot" "$ISH" "${COMMON[@]}" -Djit_emit=false \
    "-Dcli_aot=$OUT/aot_pyjson.S" > "$LOGS/meson-aot.log" 2>&1 || { tail -40 "$LOGS/meson-aot.log"; die 'meson setup (AOT-only)'; }
PATH="$PATH:$LLD_BIN" ninja -C "$VOL/build-aot" ish > "$LOGS/ninja-aot.log" 2>&1 || { tail -40 "$LOGS/ninja-aot.log"; die 'ninja (AOT-only)'; }
run "$VOL/build-aot/ish" -r "$R" /bin/sh -c \
    'set -e; python3 -c "import json; print(len(json.dumps(list(range(20000)))))"; echo AOJIT_JSON_WORKLOAD_OK; cat /proc/ish/jit' \
    < /dev/null > "$LOGS/aot-only-check.txt" 2>&1 || { cat "$LOGS/aot-only-check.txt"; die 'AOT-only CLI workload failed'; }
grep -q '^AOJIT_JSON_WORKLOAD_OK$' "$LOGS/aot-only-check.txt" || { cat "$LOGS/aot-only-check.txt"; die 'AOT-only JSON workload did not complete'; }
grep -q "^images: 1 in use, 0 rejected (abi $ABI)" "$LOGS/aot-only-check.txt" \
    || { cat "$LOGS/aot-only-check.txt"; die 'AOT-only CLI did not accept the image with the recorder abi'; }
HITS="$(sed -n 's/^ *[^ ]*_json\.cpython-312[^ ]* *[0-9][0-9]* *\/ *\([0-9][0-9]*\).*/\1/p' "$LOGS/aot-only-check.txt" | head -1)"
[ "${HITS:-0}" -gt 0 ] || { cat "$LOGS/aot-only-check.txt"; die 'AOT-only CLI ran no block from the image'; }
say "AOT-only CLI: accepted, $HITS AOT hits"

say 'libish_aot.a for iphoneos (iOS 15.5)'
AOJIT_EXPECTED_IMAGES=$EXPECTED_IMAGES AOJIT_JOBS="${AOJIT_JOBS:-1}" IOS_DEPLOYMENT_TARGET=15.5 PLATFORM=iphoneos \
    bash "$ROOT/deps/build_aot.sh" | tee "$LOGS/build-aot.txt"
ARCHIVE="$ROOT/deps/libs/libish_aot.a"
members="$(ar -t "$ARCHIVE" | grep -c '^aot_.*\.o$' || true)"
[ "$members" = "$EXPECTED_IMAGES" ] || die "archive has $members image objects, want $EXPECTED_IMAGES"
modules="$(nm -g "$ARCHIVE" 2> /dev/null | grep -c -E ' [DS] _ish_aot_module_' || true)"
[ "$modules" = "$EXPECTED_IMAGES" ] || die "archive defines $modules _ish_aot_module_* symbols, want $EXPECTED_IMAGES"
mkdir -p "$WORK/probe"
(cd "$WORK/probe" && ar -x "$ARCHIVE" aot_pyselect.o)
otool -l "$WORK/probe/aot_pyselect.o" | grep -A4 LC_BUILD_VERSION > "$LOGS/archive-build-version.txt" || true
grep -q 'platform 2' "$LOGS/archive-build-version.txt" && grep -q 'minos 15.5' "$LOGS/archive-build-version.txt" \
    || { cat "$LOGS/archive-build-version.txt"; die 'archive objects are not iOS 15.5'; }

python3 "$ROOT/scripts/aojit_ci.py" manifest "$OUT" "$R" "$ABI" "$ARCHIVE" "$LOGS/aojit-manifest.json" \
    "ish_commit=$ISH_COMMIT" "minirootfs=$MINIROOTFS" "minirootfs_sha256=$MINIROOTFS_SHA256" \
    "aot_only_cli_hits=$HITS"
say "done: $ARCHIVE, logs in $LOGS"
