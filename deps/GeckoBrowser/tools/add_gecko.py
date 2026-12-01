#!/usr/bin/env python3
"""Stage the locked Gecko distribution into the built app bundle.

This is deliberately a build-phase helper, not a downloader or signer.  It
only copies files from GECKO_DIST and GECKO_DEFAULT_THEME into the current
Xcode product.  It never deletes an output directory and never imports any
profile, cookie, or credential data.
"""
from __future__ import annotations

import json
import os
from pathlib import Path
import shutil
import sys


EXCLUDED_NAMES = {"XUL"}
EXCLUDED_GLOBS = ("*.dylib", "Test*", "test_*", "*_unittest")


def fail(message: str) -> "NoReturn":
    raise SystemExit("add_gecko: " + message)


def env_dir(name: str) -> Path:
    value = os.environ.get(name)
    if not value:
        fail(f"{name} is required")
    path = Path(value).expanduser()
    if not path.is_absolute() or not path.is_dir():
        fail(f"{name} must be an existing absolute directory")
    return path.resolve()


def output_dir(name: str) -> Path:
    value = os.environ.get(name)
    if not value:
        fail(f"{name} is required")
    path = Path(value).expanduser()
    if not path.is_absolute():
        fail(f"{name} must be absolute")
    return path.resolve()


def safe_source(path: Path, root: Path) -> Path:
    """Resolve a source file without allowing an escaping symlink."""
    resolved = path.resolve(strict=True)
    if resolved != root and root not in resolved.parents:
        fail(f"source symlink escapes GECKO_DIST: {path}")
    if not resolved.is_file():
        fail(f"source is not a regular file: {path}")
    return resolved


def copy_one(source: Path, destination: Path, source_root: Path) -> None:
    source = safe_source(source, source_root)
    destination.parent.mkdir(parents=True, exist_ok=True)
    shutil.copy2(source, destination)


def ignored(relative: Path) -> bool:
    name = relative.name
    if name in EXCLUDED_NAMES:
        return True
    return any(relative.match(pattern) or name.startswith(pattern[:-1])
               for pattern in EXCLUDED_GLOBS)


def copy_bin_payload(bin_dir: Path, nested_frameworks: Path) -> list[str]:
    copied: list[str] = []
    for path in sorted(bin_dir.rglob("*")):
        if not path.is_file() and not path.is_symlink():
            continue
        relative = path.relative_to(bin_dir)
        if ignored(relative):
            continue
        destination = nested_frameworks / relative
        copy_one(path, destination, bin_dir)
        copied.append(relative.as_posix())
    if not copied:
        fail("GECKO_DIST/bin has no non-runtime payload")
    return copied


def copy_runtime(bin_dir: Path, app_frameworks: Path) -> list[str]:
    copied: list[str] = []
    for path in sorted(bin_dir.iterdir()):
        if not path.is_file() and not path.is_symlink():
            continue
        if path.name != "XUL" and path.suffix != ".dylib":
            continue
        destination = app_frameworks / path.name
        copy_one(path, destination, bin_dir)
        copied.append(path.name)
    if "XUL" not in copied:
        fail("GECKO_DIST/bin/XUL is missing")
    if not any(name.endswith(".dylib") for name in copied):
        fail("GECKO_DIST/bin contains no runtime dylib")
    return copied


def copy_tree_contents(source: Path, destination: Path) -> list[str]:
    source = source.resolve()
    if not source.is_dir():
        fail(f"default theme is not a directory: {source}")
    copied: list[str] = []
    for path in sorted(source.rglob("*")):
        if not path.is_file() and not path.is_symlink():
            continue
        relative = path.relative_to(source)
        resolved = path.resolve(strict=True)
        if resolved != source and source not in resolved.parents:
            fail(f"default theme symlink escapes source: {path}")
        destination_file = destination / relative
        destination_file.parent.mkdir(parents=True, exist_ok=True)
        shutil.copy2(resolved, destination_file)
        copied.append(relative.as_posix())
    if not copied:
        fail("default theme is empty")
    return copied


def append_theme_manifest(path: Path) -> None:
    marker = "resource default-theme file:default-theme/"
    if path.exists():
        text = path.read_text(encoding="utf-8")
    else:
        text = ""
    lines = text.splitlines()
    if marker not in lines:
        if text and not text.endswith("\n"):
            text += "\n"
        text += marker + "\n"
        path.write_text(text, encoding="utf-8")


def main() -> int:
    dist = env_dir("GECKO_DIST")
    theme = env_dir("GECKO_DEFAULT_THEME")
    target = output_dir("TARGET_BUILD_DIR")
    wrapper = os.environ.get("WRAPPER_NAME") or os.environ.get("FULL_PRODUCT_NAME")
    if not wrapper:
        fail("WRAPPER_NAME or FULL_PRODUCT_NAME is required")
    app_bundle = target / wrapper
    app_frameworks = app_bundle / "Frameworks"
    geckoview = app_frameworks / "GeckoView.framework"
    nested_frameworks = geckoview / "Frameworks"
    if not geckoview.is_dir():
        fail(f"embedded GeckoView.framework is missing: {geckoview}")
    app_frameworks.mkdir(parents=True, exist_ok=True)
    nested_frameworks.mkdir(parents=True, exist_ok=True)

    runtime = copy_runtime(dist / "bin", app_frameworks)
    payload = copy_bin_payload(dist / "bin", nested_frameworks)
    theme_files = copy_tree_contents(theme, nested_frameworks / "default-theme")
    append_theme_manifest(nested_frameworks / "chrome.manifest")
    result = {
        "result": "GECKO_STAGED_NO_SIGNING",
        "app_bundle": str(app_bundle),
        "runtime_files": runtime,
        "payload_files": len(payload),
        "theme_files": len(theme_files),
        "signing": "delegated-to-xcode",
        "deleted_output": False,
    }
    print(json.dumps(result, indent=2, sort_keys=True))
    return 0


if __name__ == "__main__":
    try:
        raise SystemExit(main())
    except (OSError, ValueError) as exc:
        fail(str(exc))
