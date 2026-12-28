#!/usr/bin/env python3
"""Small source-contract checks for the scheduled preset data/CLI half."""
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]

def source(rel: str) -> str:
    return (ROOT / rel).read_text(encoding="utf-8")

def require(text: str, fragment: str, label: str) -> None:
    if fragment not in text:
        raise AssertionError(f"missing {label}: {fragment!r}")
    print(f"PASS {label}")

preset = source("src/ios/Agent/Jobs/ScheduledPresetToolCall.swift")
registry = source("src/ios/Agent/Jobs/AgentJobRegistry.swift")
runner = source("src/ios/Agent/Jobs/ScheduledJobRunner.swift")
bridge = source("src/ios/NativeOffloads/ScheduledOffloadBridge.swift")
native = source("src/ios/NativeOffloads/ScheduledOffload.m")

require(preset, "static let shellToolName = \"shell_execute\"", "supported shell tool is explicit")
require(preset, "static let maxCommandLength = 16_000", "command length cap")
require(preset, "seconds.isFinite", "finite timeout validation")
require(preset, "seconds >= Double(timeoutRange.lowerBound)", "timeout lower bound")
require(preset, "seconds <= Double(timeoutRange.upperBound)", "timeout upper bound")
require(preset, "command.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty", "empty command rejection")
require(preset, "static func fromCLI(command: String?, timeoutSeconds: Double?, tool: String? = nil", "generic shell_execute tool args are supported")
require(preset, "JSONSerialization.jsonObject(with: data)", "tool args must decode as JSON object")
require(preset, "CFGetTypeID(number) != CFBooleanGetTypeID()", "boolean timeout is rejected")
require(registry, "var presetToolCall: ScheduledPresetToolCall?", "job stores optional preset")
require(registry, "job.presetToolCall = r.presetToolCall", "job restore loads preset")
require(registry, "d[\"prefillTool\"] = preset.summary", "CLI list exposes preset summary")
require(runner, "var presetToolCall: ScheduledPresetToolCall?", "record stores optional preset")
require(runner, "presetToolCall: job.presetToolCall", "save copies preset into record")
require(runner, "r.presetToolCall?.isValid ?? true", "restore validates preset when present")
require(bridge, "fromCLI(command: args[\"command\"] as? String", "CLI command reaches validator")
require(bridge, "tool: toolName", "generic tool name reaches validator")
require(bridge, "toolArgs: toolArgs", "generic arguments reach validator")
require(bridge, "job.presetToolCall = presetToolCall", "create assigns preset to job")
require(native, "raw_arg(argc, argv, \"--command\")", "CLI preserves explicitly empty command")
require(native, "raw_arg(argc, argv, \"--command-timeout\")", "CLI forwards timeout flag")
require(native, "raw_arg(argc, argv, \"--tool-args\")", "CLI preserves tool JSON")
require(native, "preset_api_present", "CLI preserves explicit empty tool flags")
require(native, "--tool shell_execute --tool-args", "CLI help explains generic shell tool" )
print("All scheduled preset static contract checks passed.")
