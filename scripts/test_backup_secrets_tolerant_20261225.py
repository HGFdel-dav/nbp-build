#!/usr/bin/env python3
"""Decode official cross-platform secrets.json shapes from shipping BackupSecrets."""
from pathlib import Path
import os
import shutil
import subprocess
import tempfile

R = Path(__file__).resolve().parents[1]
source = (R / "src/ios/Agent/Backup/BackupSecrets.swift").read_text()
start = source.find("struct BackupSecrets: Codable, Sendable {")
end = source.find("\n/// Shared export/restore ownership check.", start)
if start < 0 or end < 0:
    raise SystemExit("BackupSecrets source block markers not found")
block = source[start:end]
checks = {
    "top-level providers/envVars/mcpOAuth use decodeIfPresent and empty defaults": all(
        f"decodeIfPresent([{kind}].self, forKey: .{key}) ?? []" in block
        for kind, key in [("ProviderSecret", "providers"), ("EnvVarSecret", "envVars"), ("MCPOAuthSecret", "mcpOAuth")]
    ),
    "schema version defaults to v1 when omitted": "decodeIfPresent(Int.self, forKey: .v) ?? 1" in block,
}
for name, ok in checks.items():
    print(("PASS " if ok else "FAIL ") + name)
if not all(checks.values()):
    raise SystemExit(1)

xcrun = shutil.which("xcrun")
if not xcrun:
    if os.environ.get("V64R_REQUIRE_SWIFT") == "1":
        print("FAIL Apple Swift compiler required but xcrun is unavailable")
        raise SystemExit(1)
    print("native decoder test SKIP (xcrun unavailable)")
    raise SystemExit(0)

harness = r'''import Foundation

func check(_ name: String, _ ok: @autoclosure () -> Bool) {
    if ok() { print("PASS " + name) }
    else { fputs("FAIL " + name + "\n", stderr); exit(1) }
}

@main enum BackupSecretsDecodeTests {
    static func main() throws {
        let d = JSONDecoder()
        let missingBoth = try d.decode(BackupSecrets.self, from: Data(#"{"providers":[]}"#.utf8))
        check("missing envVars and mcpOAuth decode as empty", missingBoth.envVars.isEmpty && missingBoth.mcpOAuth.isEmpty && missingBoth.providers.isEmpty)
        let missingOAuth = try d.decode(BackupSecrets.self, from: Data(#"{"v":1,"providers":[],"envVars":[]}"#.utf8))
        check("missing mcpOAuth section decodes as empty", missingOAuth.mcpOAuth.isEmpty && missingOAuth.envVars.isEmpty)
        let minimal = try d.decode(BackupSecrets.self, from: Data("{}".utf8))
        check("fully omitted sections default to v1 and empty collections", minimal.v == 1 && minimal.providers.isEmpty && minimal.envVars.isEmpty && minimal.mcpOAuth.isEmpty)
    }
}
'''
with tempfile.TemporaryDirectory(prefix="minis-backup-secrets-") as temp:
    p = Path(temp)
    swift = p / "main.swift"
    binary = p / "backup-secrets-tests"
    swift.write_text("import Foundation\n" + block + "\n" + harness)
    compiled = subprocess.run([xcrun, "swiftc", "-parse-as-library", str(swift), "-o", str(binary)], text=True, capture_output=True)
    if compiled.returncode:
        print(compiled.stdout, end="")
        print(compiled.stderr, end="")
        raise SystemExit(1)
    result = subprocess.run([str(binary)], text=True, capture_output=True)
    print(result.stdout, end="")
    print(result.stderr, end="")
    if result.returncode:
        raise SystemExit(result.returncode)
    print("native tolerant-decode checks passed")
