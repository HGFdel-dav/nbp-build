#!/usr/bin/env python3
"""Source-level guard for the local iOS 15 AOJIT app-layer candidate.

This does not compile Apple code or prove that any AOT archive is linked.
"""
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
IOS = ROOT / "src/ios"
kernel_h = (IOS / "iSH/ISHKernel.h").read_text()
kernel_m = (IOS / "iSH/ISHKernel.m").read_text()
rootfs_view = (IOS / "Views/Rootfs/RootfsManagementView.swift").read_text()
settings = (IOS / "Views/Rootfs/AOJITSettingsView.swift").read_text()
runtime_view = (IOS / "Views/Rootfs/RuntimeJITSettingsView.swift").read_text()
pbx = (IOS / "Minis.xcodeproj/project.pbxproj").read_text()
builder = (ROOT / "deps/build_ish.sh").read_text()
builder_aot = (ROOT / "deps/build_aot.sh").read_text()
recorder = (ROOT / "scripts/record_aojit_macos.sh").read_text()
uname_patch = (ROOT / "scripts/patch_ish_uname.py").read_text()
ish_uname = (ROOT / "deps/ish/kernel/uname.c").read_text()
record_wf = (ROOT / ".github/workflows/aojit-images.yml").read_text()
app_wf = (ROOT / ".github/workflows/openminis-app.yml").read_text()
gitignore = (ROOT / ".gitignore").read_text()

checks = {
    "public enabled getter/setter/status declarations": all(x in kernel_h for x in (
        "+ (BOOL)isAOJITEnabled;", "+ (void)setAOJITEnabled:(BOOL)enabled;",
        "+ (NSString *)aojitStatusReport;")),
    "runtime APIs linked through pinned engine": all(x in kernel_m for x in (
        "int jit_control(const char *cmd, size_t len);",
        "size_t jit_describe(char *buf, size_t size);")),
    "unset preference defaults on without masking stored off": (
        "if ([defaults objectForKey:AOJITEnabledDefaultsKey] == nil) return YES;" in kernel_m
        and "[defaults boolForKey:AOJITEnabledDefaultsKey]" in kernel_m),
    "setting applies only to an already booted kernel": "if (ISHKernel.shared.isBooted) [self applyAOJIT];" in kernel_m,
    "saved setting is applied after proc mount before guest start": (
        kernel_m.index('do_mount(&procfs, "proc", "/proc", "", 0);')
        < kernel_m.index("[ISHKernel applyAOJIT];")
        < kernel_m.index("[self setUpUnixSocketPrefix];")),
    "section only appears with installed rootfs": (
        "if viewModel.isInstalled {" in rootfs_view
        and rootfs_view.index("AOJITSettingsSection()") < rootfs_view.index('Section("Actions")')),
    "settings switch uses persisted kernel API and status report": all(x in settings for x in (
        "ISHKernel.setAOJITEnabled(value)", "ISHKernel.aojitStatusReport()",
        "刷新 AOJIT 运行状态", "本会话已用到的模块", "AOT 命中", "没有命中对应的预编译加速代码")),
    "runtime JIT status is truthful and TrollStore-triggered": (
        all(x in kernel_h for x in (
            "+ (BOOL)isRuntimeJITBuildEnabled;", "+ (BOOL)isRuntimeJITActive;", "+ (BOOL)isRuntimeJITProcessDebugged;"))
        and all(x in kernel_m for x in (
            'MINIS_CS_DEBUGGED', 'csops(getpid(), 0', 'MINIS_RUNTIME_JIT_COMPILED',
            'ish_runtime_jit_active()','jit_control(command, strlen(command))'))
        and all(x in runtime_view for x in (
            "RuntimeJITSettingsSection", "apple-magnifier://enable-jit", "已连接调试器",
            "没有调试状态时继续使用 AOJIT"))),
    "Rootfs separates runtime JIT from AOJIT": (
        "RuntimeJITSettingsSection()" in rootfs_view
        and rootfs_view.index("RuntimeJITSettingsSection()") < rootfs_view.index("AOJITSettingsSection()")),
    "Xcode registers view file, build phase and source group": all(x in pbx for x in (
        "AOJITSettingsView.swift in Sources", "path = AOJITSettingsView.swift;",
        "A0A017500000000000000001", "A0A017500000000000000002")),
    "native static library includes runtime JIT emission while retaining AOJIT": (
        "-Djit=true" in builder and "-Djit_emit=true" in builder
        and "-Djit_emit=false" not in builder),
    "build_ish invokes AOT archive assembly": (
        'bash "$SCRIPT_DIR/build_aot.sh"' in builder
        and "libish_aot.a" in builder_aot
        and "xcrun libtool -static" in builder_aot
        and "AOJIT_EXPECTED_IMAGES" in builder_aot),
    "main app force-loads generated AOT archive in both configs": (
        pbx.count('"-force_load"') == 2
        and pbx.count('"$(SRCROOT)/../../deps/libs/libish_aot.a"') == 2
        and '"$(ISH_AOT_OBJECTS)"' not in pbx),
    "no runtime executable-memory entitlement added": "dynamic-codesigning" not in (IOS / "Minis.entitlements").read_text(),
    "archive script runs on macOS bash 3.2 and gates the image count": (
        'for pid in "${batch[@]}"' in builder_aot
        and not any("wait -n" in line for line in builder_aot.splitlines() if not line.lstrip().startswith("#"))
        and '${images[@]+"${images[@]}"}' in builder_aot
        and 'if [ "$EXPECTED" -gt 0 ] && [ "$nimages" -ne "$EXPECTED" ]' in builder_aot
        and "CONFIG_HASH=\"$(printf '%b' \"$CONFIG\" | shasum -a 256" in builder_aot
        and "rm -f \"$OUT\"" in builder_aot),
    "generated images and object caches stay untracked": (
        "deps/aot/aot_*.S" in gitignore and "deps/aot/.build*/" in gitignore),
    "recorder keeps the bundled core builds and never upgrades the rootfs": (
        "f31202c4070c4ef7de9e157e1bd01cb4da3a2150035d74ea5372c5e86f1efac1" in recorder
        and 'aojit_ci.py" core "$R" | tee "$LOGS/core-before.txt"' in recorder
        and 'aojit_ci.py" core "$R" | tee "$LOGS/core-after.txt"' in recorder
        and "apk add --no-progress $APK_PACKAGES" in recorder
        and "apk add -u" not in recorder and "apk upgrade" not in recorder
        and " openssl " not in f" {recorder.split('APK_PACKAGES=', 1)[1].split(chr(34), 2)[1]} "),
    "recorder matches the app engine build and runs guests with a fixed environment": (
        "EXPECTED_ISH_COMMIT=8a61cd5d3a6e226d6a56cfd556123b8658225f69" in recorder
        and 'git -C "$ISH" status --porcelain --untracked-files=all' in recorder
        and '"?? build-ios/"*|"?? build-native/"*) ;;' in recorder
        and "recorder engine has source changes or unexpected untracked files" in recorder
        and "-Db_ndebug=true" in recorder and "-Djit_emit=true" in recorder
        and 'run() { env -i PATH="$HOST_PATH"' in recorder
        and "run ISH_JIT_PIC=1" in recorder),
    "recorder requires AOT-only acceptance, 25 images and iOS 15.5 objects": (
        "-Djit_emit=false" in recorder
        and '"^images: 1 in use, 0 rejected (abi $ABI)"' in recorder
        and "EXPECTED_IMAGES=25" in recorder
        and "status=failed" in recorder and "exited [1-9]" in recorder
        and "AOJIT_EXPECTED_IMAGES=$EXPECTED_IMAGES" in recorder
        and "python3 \"$ROOT/scripts/aojit_ci.py\" manifest \"$OUT\" \"$R\" \"$ABI\" -" in recorder
        and recorder.index('aojit_ci.py\" manifest') < recorder.index('build-aot.txt')
        and "rg -P PCRE2 smoke" in recorder
        and "grep -q 'minos 15.5'" in recorder),
    "recorder pins all catalog APKs it links images for": all(x in recorder for x in (
        "python3=3.12.16-r0", "nodejs=22.23.5-r0", "pcre2=10.43-r1",
        "zlib=1.3.1-r2", "sqlite-libs=3.48.0-r4", "openssh-client-default=9.9_p2-r1")),
    "recorder failure preserves the matching workload stdout/stderr": (
        'while read -r name status _; do' in recorder
        and 'tail -150 "$log"' in recorder
        and 'workload-$name.log' in recorder
        and 'full failed-workload tails above' in recorder),
    "failed AOJIT workload logs are retained in build evidence": all(x in app_wf for x in (
        '${{ runner.temp }}/aojit/logs/record-summary.txt',
        '${{ runner.temp }}/aojit/logs/record-*.txt',
        '${{ runner.temp }}/aojit/logs/workload-*.log')),
    "recording workflow is isolated: no app build, no secrets, read-only": (
        "permissions:\n  contents: read\n" in record_wf
        and "persist-credentials: false" in record_wf
        and "${{ secrets" not in record_wf and "secrets:" not in record_wf
        and "environment:" not in record_wf
        and all(x not in record_wf for x in (
            "xcodebuild", "CODE_SIGNING_ALLOWED", "app_release.py", "single_repo_release.py", "GH_TOKEN"))
        and "- 'aojit-images-*'" in record_wf
        and "runs-on: macos-15" in record_wf
        and "startsWith(github.ref_name, 'aojit-images-')" in record_wf),
    "exact release receipt staged before artifact upload": (
        "Stage exact release evidence at artifact root" in app_wf
        and 'install -m 0644 ipa-verification.json "$RUNNER_TEMP/single-release-evidence/ipa-verification.json"' in app_wf
        and 'install -m 0644 SHA256SUMS "$RUNNER_TEMP/single-release-evidence/SHA256SUMS"' in app_wf
        and app_wf.index("Stage exact release evidence at artifact root") < app_wf.index("Upload build evidence")
        and "${{ runner.temp }}/single-release-evidence/ipa-verification.json" in app_wf
        and "${{ runner.temp }}/single-release-evidence/SHA256SUMS" in app_wf
        and 'name: Minis-v64r-build-diagnostics-${{ github.run_id }}-${{ github.run_attempt }}' in app_wf
        and app_wf.index("Upload build diagnostics") < app_wf.index("  publish:")),
    "iSH host name copy is bounded and patch is exact to pinned source": (
        'snprintf(uts->hostname, sizeof(uts->hostname), "%s", hostname);' in uname_patch
        and 'BASE = "8a61cd5d3a6e226d6a56cfd556123b8658225f69"' in uname_patch
        and "original.count(OLD) != 1" in uname_patch
        and "current != want" in uname_patch
        and 'strcpy(uts->hostname, hostname);' in uname_patch
    ),
    "app and recorder share exact uname patch, with runtime JIT cache separated": (
        "Apply bounded iSH hostname copy fix and runtime JIT gate" in app_wf
        and "patch_ish_uname.py --apply deps/ish" in app_wf
        and "native-v64r-ios15.5-runtimejit-aojit-" in app_wf
        and "patch_ish_runtime_jit.py --apply deps/ish" in app_wf
        and 'patch_ish_uname.py" --apply "$ISH"' in recorder
        and 'patch_ish_uname.py" --verify "$ISH"' in recorder
        and '" M kernel/uname.c"' in recorder
    ),
    "default app build records and links AOJIT": (
        'inputs.aojit_run_id == \'\'' in app_wf
        and 'bash scripts/record_aojit_macos.sh "$RUNNER_TEMP/aojit"' in app_wf
        and 'tqdm==4.67.1' in app_wf
        and 'openssl@3' in app_wf
        and 'Keep the empty AOT stub' not in app_wf),
    "build-only dispatch cannot publish by default": (
        "default: false" in app_wf.split('publish_release:', 1)[1].split('release_request:', 1)[0]
        and 'inputs.publish_release == true' in app_wf),
    "release workflow optionally consumes only a verified AOJIT artifact": (
        "aojit_run_id:" in app_wf
        and "inputs.aojit_run_id != ''" in app_wf
        and "scripts/verify_aojit_artifact.py fetch" in app_wf
        and 'install -m 0644 "$RUNNER_TEMP/aojit-input/payload/libish_aot.a" deps/libs/libish_aot.a' in app_wf
        and 'cmp "$RUNNER_TEMP/aojit-input/payload/libish_aot.a" deps/libs/libish_aot.a' in app_wf
        and app_wf.index("Fetch and verify optional AOJIT image archive") > app_wf.index("Build native libraries")
        and app_wf.index("Fetch and verify optional AOJIT image archive") < app_wf.index("Build fixed v64 repair source")),
}

failed = [name for name, ok in checks.items() if not ok]
for name, ok in checks.items():
    print(("PASS " if ok else "FAIL ") + name)
print(f"RESULT {len(checks)-len(failed)}/{len(checks)} pass")
raise SystemExit(1 if failed else 0)
