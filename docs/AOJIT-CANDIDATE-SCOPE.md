# AOJIT iOS 15 candidate scope

Local candidate contract only. No generated images, Apple build, linked archive, IPA or device result is claimed.

## Hard boundaries

- No `dynamic-codesigning` or runtime JIT executable-memory permission.
- App runtime is AOT-only: `-Djit=true -Djit_emit=false`; the host recorder is `jit=true, jit_emit=true` and must use the same approved iSH commit.
- The app force-loads `deps/libs/libish_aot.a`; a UI switch or plain `-l` is not a functioning AOT integration.
- Reject mismatched ABI, catalog module path, module build-id, APK package/version, missing image, malformed descriptor or incompatible platform/minimum OS.
- Do not treat the official iOS 16 final IPA `__ish_aot` section as a reusable object/archive.
- Do not silently replace catalog package builds with newer builds; changed module build-ids require an explicit new catalog/input baseline.

## Frozen target set

The official build16 `AOJITCatalog.swift` has **25** entries: five bundled core modules plus twenty additional images, including PCRE2. The generic engine `images.json` has 27 entries and is not itself the App catalog. `gh`, `rg`, and `pyssl` are excluded. The upstream PCRE2 workload file is not present in the public iSH tree; the candidate uses the public ripgrep training workload's `rg -P` case to load the same `libpcre2-8.so.0` module. This workload substitution has not been run or benchmarked.

The candidate locks each catalog image to the official build-id, package/version and recorded module path. Soname-based shared libraries use the official catalog's real recorded file path (e.g. `libz.so.1.3.1`, `libwebp.so.7.1.9`) when `gen.py` emits the descriptor.

## Current local recipe

- Record on Apple Silicon/macOS, from the pinned iSH `8a61cd5d3a6e226d6a56cfd556123b8658225f69` source, against the SHA256-pinned Alpine 3.21.0 aarch64 minirootfs.
- Check five bundled core build-ids before and after package installation. Install catalog target versions without `apk upgrade`; reject absent versions. Use a second fakefs iSH for sshd; record serially because workloads share files and ports.
- Fail closed for nonzero/diagnostic workload result; generate a per-image manifest with recorded ABI, module path, build-id, package and hashes; validate the Python JSON workload and actual AOT hit in an AOT-only CLI before assembling.
- Assemble an iPhoneOS arm64 archive with minimum iOS 15.5. Build-object cache includes SDK, deployment target, compiler and source hashes.
- A separate read-only AOJIT workflow can record/assemble/upload an artifact; the integrated app workflow can either consume a verified artifact or, when no run ID is supplied, record the current 25-item baseline and assemble the archive in the same build before compiling. Its release publication step requires the separate `publish_release` boolean to be explicitly true; default false is build-and-verify only. Existing release permissions and source gates remain intact.

## Actual blockers and scope of evidence

- 当前包重定基线已经完成静态整理：保留 436 自带的五个核心模块不变；当前 Alpine v3.21 aarch64 APK 实测提供其余目标的真实 package/version、module path、SHA256 与 build-id。当前 APK 中 11 项与旧 catalog build-id 相同，14 项是新 build-id，不能把新旧镜像混装。
- 新基线证据：`checks/AOJIT-CURRENT-BASELINE-LOCAL-20261222.json`。它只是输入基线，不是已录制镜像；仍需在 macOS 上按新基线实际录制 25 项并通过 AOT-only 检查。
- Therefore `record_aojit_macos.sh` is a **prepared recipe that will stop at exact package installation**, not an executed/working recording pipeline. No `.S`, `.o` or `.a` has been generated.
- Current 436 build-input manifest has not yet been updated to include these local changes; the candidate is not ready for commit, push or cloud build.
- Static tests (20 AOJIT data/manifest cases, 22 source/workflow assertions, 6 artifact-consumer mocked/negative cases, existing workflow suites) validate only their named contracts. `actionlint`, shell/Python syntax, `git diff --check`, and the updated source/engine permission gate passed locally.
- No Mac runner, external workflow API/artifact, AOT runtime, Apple clang/link/archive/IPA, installation, or device `/proc/ish/jit` acceptance/hit test has run.

See sibling project report `checks/AOJIT-REBUILD-LOCAL-RESULT.md` for the exact stop state. Next decision is whether to recover the author's original APK/rootfs cache or deliberately establish a new package/rootfs/build-id catalog. The latter is not an equivalent re-record of the current official catalog.
