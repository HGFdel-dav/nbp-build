#!/usr/bin/env python3
"""List AppLocalized keys used by the user_ask additions that are not yet in Localizable.xcstrings.

Usage: python3 scripts/userask_localization_keys.py [out.json]
Writes a JSON report (default: ../LOCALIZATION_KEYS.json relative to source/).
Does not edit Localizable.xcstrings (parent owns localization integration).
"""
import json
import os
import re
import subprocess
import sys

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
IOS = os.path.join(ROOT, "src", "ios")
CATALOG = os.path.join(IOS, "Localizable.xcstrings")

# Files added or edited by the user_ask port that can add new user-facing strings.
FILES = [
    "Agent/Chat/UserAskCore.swift",
    "Agent/Chat/UserAskSettings.swift",
    "Agent/Chat/UserAskStores.swift",
    "Agent/Chat/UserAskCenter.swift",
    "Agent/Chat/AIChatViewModel+UserAsk.swift",
    "Views/Chat/UserAskCardView.swift",
    "Views/Chat/UserAskCompat.swift",
    "Views/Chat/UserAskBlockCardView.swift",
    "Views/Settings/ToolsSettingsView.swift",
]

LITERAL = re.compile(r'AppLocalized(?:Format)?\("((?:[^"\\]|\\.)*)"')


def unescape(s):
    return s.replace('\\"', '"').replace('\\\\', '\\').replace('\\n', '\n')


def keys_in_text(text):
    code_lines = []
    for line in text.splitlines():
        idx = line.find("//")
        code_lines.append(line if idx < 0 else line[:idx])
    out = set()
    for m in LITERAL.finditer("\n".join(code_lines)):
        out.add(unescape(m.group(1)))
    return out


def original_keys(rel):
    """Keys already referenced by the pre-port version of a modified file (HEAD)."""
    try:
        head = subprocess.check_output(
            ["git", "-C", ROOT, "show", "HEAD:src/ios/" + rel],
            stderr=subprocess.DEVNULL).decode("utf-8")
        return keys_in_text(head)
    except Exception:
        return set()


def main():
    out_path = sys.argv[1] if len(sys.argv) > 1 else os.path.join(ROOT, "..", "LOCALIZATION_KEYS.json")
    catalog_keys = set()
    if os.path.exists(CATALOG):
        try:
            catalog_keys = set(json.load(open(CATALOG, encoding="utf-8")).get("strings", {}).keys())
        except Exception as e:  # noqa: BLE001
            print("warning: could not parse catalog:", e, file=sys.stderr)
    used = {}
    for rel in FILES:
        p = os.path.join(IOS, rel)
        if not os.path.exists(p):
            continue
        text = open(p, encoding="utf-8").read()
        preexisting = original_keys(rel)
        for key in sorted(keys_in_text(text)):
            if key in catalog_keys or key in preexisting:
                continue
            interp = "\\(" in key
            used.setdefault(key, {"key": key, "interpolated": interp, "files": []})
            if rel not in used[key]["files"]:
                used[key]["files"].append(rel)
    keys = sorted(used.values(), key=lambda x: (x["interpolated"], x["key"]))
    report = {
        "generated_by": "scripts/userask_localization_keys.py",
        "catalog": "src/ios/Localizable.xcstrings",
        "catalog_key_count": len(catalog_keys),
        "note": "Keys referenced via AppLocalized(...) in the user_ask port that are missing from Localizable.xcstrings. Interpolated entries are raw Swift string literals and need the catalog's format equivalent (e.g. %lld min). Parent owns catalog integration; this file does not edit the catalog.",
        "missing_count": len(keys),
        "missing": keys,
    }
    with open(out_path, "w", encoding="utf-8") as f:
        json.dump(report, f, ensure_ascii=False, indent=2)
        f.write("\n")
    print(f"wrote {os.path.abspath(out_path)} missing={len(keys)}")
    for k in keys:
        print(" ", "(interp)" if k["interpolated"] else "        ", repr(k["key"]))


if __name__ == "__main__":
    main()
