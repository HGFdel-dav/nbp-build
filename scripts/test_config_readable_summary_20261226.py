#!/usr/bin/env python3
"""Source contract + native test for speed-tier readable confirmation summaries."""
from pathlib import Path
import os, shutil, subprocess, tempfile

R = Path(__file__).resolve().parents[1]
IOS = R / "src/ios"
field = (IOS / "Shared/Config/ConfigField.swift").read_text()
closure = (IOS / "Shared/Config/Fields/ClosureField.swift").read_text()
registry = (IOS / "Shared/Config/ConfigRegistry+Builtins.swift").read_text()
bridge = (IOS / "NativeOffloads/ConfigOffloadBridge.swift").read_text()
pending = (IOS / "Shared/Config/Confirm/PendingConfigChange.swift").read_text()
sheet = (IOS / "Shared/Config/Confirm/ConfigConfirmSheet.swift").read_text()
audit = (IOS / "Views/Settings/ConfigAuditView.swift").read_text()
checks = {
    "speed tier has explicit enum labels": 'readable: ConfigReadable.speedTier' in registry and '"standard": "Standard", "fast": "Fast", "ultrafast": "Ultrafast"' in field,
    "all other fields retain nil default": "var readable: ConfigReadable? { nil }" in field,
    "ClosureField accepts readable metadata": "var readable: ConfigReadable? = nil" in closure,
    "only known enum labels render": "let oldText = labels[oldRaw], let newText = labels[newRaw] else { return nil }" in field and "oldText) → \\(newText)" in field,
    "bridge formats only explicit safe fields after redaction": 'field.path == "chat.speedTier"' in bridge and "let readable = field.readable" in bridge and "new: auditNewValue" in bridge and "!ConfigValue.secretObjectKeys.contains(fieldLeaf)" in bridge,
    "pending confirmation carries summary": "var readableSummary: String? = nil" in pending and "readableSummary: readableSummary" in bridge,
    "sheet and VoiceOver present actual summary": "if let summary = item.readableSummary, !summary.isEmpty" in sheet and "accessibilityLabel(Text(summary))" in sheet,
    "historical summary comes only from stored values": 'guard path == "chat.speedTier"' in field and 'ConfigReadable.auditSummary(path: entry.key' in audit and 'oldJSON: entry.oldValueJSON' in audit and 'newJSON: entry.newValueJSON' in audit,
    "audit keeps raw values, status and revert": all(x in audit for x in ['displayJSON(entry.oldValueJSON)', 'displayJSON(entry.newValueJSON)', 'statusBadge(entry.status)', 'revert(entry)']),
    "inline images excluded before formatter": 'oldValue, SoulIconImage.isDataURI(value) { return nil }' in bridge and 'auditNewValue, SoulIconImage.isDataURI(value) { return nil }' in bridge,
    "existing raw old/new values remain present": "oldDisplay: displayOld" in bridge and "newDisplay: displayNew" in bridge,
}
for name, ok in checks.items():
    print(("PASS " if ok else "FAIL ") + name)
if not all(checks.values()):
    raise SystemExit(1)

xcrun = shutil.which("xcrun")
if not xcrun:
    if os.environ.get("V64R_REQUIRE_SWIFT") == "1":
        print("FAIL xcrun/swiftc required by CI is unavailable")
        raise SystemExit(1)
    print("native ConfigReadable enum summary test SKIP (xcrun unavailable)")
    raise SystemExit(0)

harness = r'''import Foundation
func check(_ name: String, _ ok: @autoclosure () -> Bool) {
    if ok() { print("PASS " + name) }
    else { fputs("FAIL " + name + String(UnicodeScalar(10)!), stderr); exit(1) }
}
@main enum ConfigReadableSummaryTests {
    static func main() {
        let field: ConfigField = ClosureField(path: "chat.speedTier", displayName: "Speed", description: "", valueSchema: .stringEnum(["standard", "fast", "ultrafast"]), risk: .normal, revertable: true, readable: ConfigReadable.speedTier, reader: { .string("standard") }, writer: { _ in })
        guard let readable = field.readable else { fatalError("Missing readable metadata") }
        check("known labels render old → new", readable.summary(fieldLabel: "Speed", old: .string("fast"), new: .string("ultrafast")) == "Speed: Fast → Ultrafast")
        check("unknown labels fall back to existing UI", readable.summary(fieldLabel: "Speed", old: .string("legacy"), new: .string("standard")) == nil)
        let a = ConfigValue.string("standard").jsonString(), b = ConfigValue.string("fast").jsonString()
        check("history reads original direction", ConfigReadable.auditSummary(path: field.path, oldJSON: a, newJSON: b) == "Speed: Standard → Fast")
        check("reverse change uses stored values", ConfigReadable.auditSummary(path: field.path, oldJSON: b, newJSON: a) == "Speed: Fast → Standard")
        check("unrelated keys do not format", ConfigReadable.auditSummary(path: "unrelated.setting", oldJSON: a, newJSON: b) == nil)
        check("corrupt records do not format", ConfigReadable.auditSummary(path: field.path, oldJSON: "{", newJSON: b) == nil)
        check("unchanged values are identified", readable.summary(fieldLabel: "Speed", old: .string("fast"), new: .string("fast")) == "Speed: Fast (unchanged)")
        check("non-string values fall back to raw UI", readable.summary(fieldLabel: "Speed", old: .null, new: .string("fast")) == nil)
    }
}
'''
with tempfile.TemporaryDirectory(prefix="config-readable-") as temp:
    d = Path(temp)
    main = d / "main.swift"
    binary = d / "config-readable-tests"
    main.write_text(harness)
    cmd = [xcrun, "swiftc", "-parse-as-library", str(IOS / "Shared/Config/ConfigError.swift"), str(IOS / "Shared/Config/ConfigField.swift"), str(IOS / "Shared/Config/Fields/ClosureField.swift"), str(main), "-o", str(binary)]
    compiled = subprocess.run(cmd, capture_output=True, text=True)
    if compiled.returncode:
        print(compiled.stdout, end=""); print(compiled.stderr, end="")
        raise SystemExit(compiled.returncode)
    run = subprocess.run([str(binary)], capture_output=True, text=True)
    print(run.stdout, end=""); print(run.stderr, end="")
    if run.returncode: raise SystemExit(run.returncode)
    print("native ConfigReadable enum summary checks passed")
