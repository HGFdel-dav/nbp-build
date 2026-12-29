#!/usr/bin/env python3
"""Compile and exercise the exact Foundation-only scheduled preset model."""
from pathlib import Path
import os
import shutil
import subprocess
import tempfile

R = Path(__file__).resolve().parents[1]
source = (R / "src/ios/Agent/Jobs/ScheduledPresetToolCall.swift").read_text()
checks = {
    "fixed shell tool and explicit input limits": 'static let shellToolName = "shell_execute"' in source and "maxCommandLength = 16_000" in source and "timeoutRange: ClosedRange<Int> = 1...3_600" in source,
    "envelope note and job-id matcher exist": "var envelopeNote: String" in source and "static func jobIdsToRun(" in source,
    "provider-compatible tool id exists": "toolu_sched_" in source,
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
    print("native scheduled preset test SKIP (xcrun unavailable)")
    raise SystemExit(0)

harness = r'''import Foundation

func check(_ name: String, _ ok: @autoclosure () -> Bool) {
    if ok() { print("PASS " + name) } else { fputs("FAIL " + name + String(UnicodeScalar(10)!), stderr); exit(1) }
}

@main enum ScheduledPresetNativeTests {
    static func main() {
        let noPreset = ScheduledPresetToolCall.fromCLI(command: nil, timeoutSeconds: nil)
        if case .success(nil) = noPreset { print("PASS no preset flags stay nil") }
        else { check("no preset flags stay nil", false) }

        let command = ScheduledPresetToolCall.fromCLI(command: "date", timeoutSeconds: 90, tool: "shell", toolArgs: nil)
        if case .success(let value?) = command, case .shell(let c, let t) = value.kind {
            check("command alias and finite timeout build shell preset", c == "date" && t == 90)
            let args = value.toolArguments(title: "Daily")
            check("tool arguments name the dispatcher and timeout", args["tool_title"] as? String == "Daily" && args["command"] as? String == "date" && args["timeout"] as? Int == 90)
            check("list summary describes the first step", value.summary["tool"] as? String == "shell_execute" && value.summary["command"] as? String == "date")
            check("envelope explains that the result follows", value.envelopeNote.contains("its call and output follow") && value.envelopeNote.contains("re-run only if it failed"))
        } else { check("command alias and timeout build shell preset", false) }

        let generic = ScheduledPresetToolCall.fromCLI(command: nil, timeoutSeconds: nil, tool: "bash", toolArgs: #"{"command":"printf ok","timeout":60}"#)
        if case .success(let value?) = generic, case .shell(let c, let t) = value.kind {
            check("generic JSON shell args normalize alias", c == "printf ok" && t == 60)
        } else { check("generic JSON shell args normalize alias", false) }

        let unsupported = ScheduledPresetToolCall.fromCLI(command: nil, timeoutSeconds: nil, tool: "computer_ssh", toolArgs: #"{"command":"id"}"#)
        if case .failure = unsupported { print("PASS unsupported remote tool rejected") }
        else { check("unsupported remote tool rejected", false) }
        let booleanTimeout = ScheduledPresetToolCall.fromCLI(command: nil, timeoutSeconds: nil, tool: "shell_execute", toolArgs: #"{"command":"date","timeout":true}"#)
        if case .failure = booleanTimeout { print("PASS bool timeout rejected") }
        else { check("bool timeout rejected", false) }
        if case .failure = ScheduledPresetToolCall.fromCLI(command: " ", timeoutSeconds: nil) { print("PASS empty command rejected") }
        else { check("empty command rejected", false) }
        if case .failure = ScheduledPresetToolCall.fromCLI(command: "date", timeoutSeconds: Double.nan) { print("PASS NaN timeout rejected") }
        else { check("NaN timeout rejected", false) }
        if case .failure = ScheduledPresetToolCall.fromCLI(command: "date", timeoutSeconds: 3601) { print("PASS timeout above one hour rejected") }
        else { check("timeout above one hour rejected", false) }

        let quote = String(UnicodeScalar(34)!)
        let a = "<agent_callback kind=" + quote + "scheduled" + quote + " job=" + quote + "A" + quote + ">x</agent_callback>"
        let a2 = "<agent_callback kind=" + quote + "scheduled" + quote + " job=" + quote + "A" + quote + ">y</agent_callback>"
        let c = "<agent_callback kind=" + quote + "scheduled" + quote + " job=" + quote + "C" + quote + ">z</agent_callback>"
        let jobs = ScheduledPresetToolCall.jobIdsToRun(trailingUserTexts: [a, a2, c], pending: ["A", "B"]) { text in
            guard text.hasPrefix("<agent_callback "),
                  let marker = text.range(of: "job=" + quote),
                  let end = text[marker.upperBound...].firstIndex(of: Character(UnicodeScalar(34)!)) else { return nil }
            return String(text[marker.upperBound..<end])
        }
        check("only matching pending scheduled job ids are selected once", jobs == ["A"])
        check("tool id uses constrained provider-compatible form", ScheduledPresetToolCall.makeToolUseId().hasPrefix("toolu_sched_"))
    }
}
'''
with tempfile.TemporaryDirectory(prefix="scheduled-preset-") as temp:
    directory = Path(temp)
    model_file = directory / "preset.swift"
    main_file = directory / "main.swift"
    binary = directory / "preset-tests"
    model_file.write_text(source)
    main_file.write_text(harness)
    compiled = subprocess.run([xcrun, "swiftc", "-parse-as-library", str(model_file), str(main_file), "-o", str(binary)], capture_output=True, text=True)
    if compiled.returncode:
        print(compiled.stdout, end="")
        print(compiled.stderr, end="")
        raise SystemExit(compiled.returncode)
    run = subprocess.run([str(binary)], capture_output=True, text=True)
    print(run.stdout, end="")
    print(run.stderr, end="")
    if run.returncode:
        raise SystemExit(run.returncode)
    print("native ScheduledPresetToolCall checks passed")
