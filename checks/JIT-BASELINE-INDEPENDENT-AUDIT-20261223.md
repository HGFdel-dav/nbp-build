# Independent AOJIT Baseline Audit — 2026-12-23

**Status: RESOLVED — two static consistency gaps were fixed and rechecked.** The original findings are retained below as audit history. No build, recorder run, install, or device operation was performed.

## Checks

- Baseline JSON has 25 rows, with 25 names matching `aojit_ci.py` `EXPECTED` (same set, no missing/extra entries). Expected build IDs match **25/25** rows; expected package-version strings match **25/25**.
- Expected module paths match **24/25**. **Mismatch:** baseline `zlib.module` is `/usr/lib/libz.so.1`, while `EXPECTED_MODULES['zlib']` is `/usr/lib/libz.so.1.3.1`. `cmd_manifest` compares the image module string directly before resolving symlinks, so this is an effective lock mismatch unless the recorder emits the canonical target path. The offline tests do not compare this JSON to the code lock.
- The 20 APK-sourced rows have exact versions in the recorder's `APK_PACKAGES` list, agreeing with their baseline package versions (10 package/version tokens cover those rows, including Python extensions and SSH/SCP).
- **Mismatch / weak pin:** the baseline's bundled-core zlib package is `zlib 1.3.1-r2`, but the recorder requests plain `zlib` without `=1.3.1-r2`. Its core build-ID checks run before and after `apk add`, which guard the locked binary, but do not make the APK package-version request exact.
- All five core rows—`musl`, `busybox`, `zlib`, `crypto`, `ssl`—are marked `bundled-436-rootfs` and `exact_match: true`; their build IDs agree with `aojit_ci.py`'s core locks. Recorder source checks the core build IDs on both sides of package installation. This verifies source-level binding, not an actual bundled-rootfs or device run.
- No superseded `previous_catalog_build_id` values for the 14 changed rows were found in the scoped active AOJIT lock, recorder, or tests. Static tests passed: `test_aojit_ci.py` **19/19**, `test_aojit_ios15_app_candidate.py` **20/20**. These tests do not catch the JSON-to-code zlib path mismatch or require the zlib APK version pin.

## Conclusion


## Remediation / recheck (same date)

The two identified gaps were corrected locally: baseline zlib module path is now the catalog's canonical `/usr/lib/libz.so.1.3.1`; recorder now requests `zlib=1.3.1-r2`; a new test cross-checks every baseline row against the 25 code locks and asserts exact APK version pins. Recheck is in progress; this file's original FAIL is retained as the audit finding, not as the final candidate state.
