#!/usr/bin/env swift
// Official selective 1.16 fixture. Original assertions below remain intact.
// Direct invocation delegates to the ONE Python runner with real production
// file paths, Swift 5/6, strict receipt/count/process checks; no copied logic.
// Apple: swift EnvVarExportTests.swift
import Foundation

let tests = #"""
var failures = 0
var passed = 0
@MainActor func check(_ label: String, _ ok: Bool, _ detail: @autoclosure () -> String = "") {
    if ok { passed += 1 } else { failures += 1; print("  ❌ \(label) \(detail())") }
}
func shown(_ s: String) -> String { s.replacingOccurrences(of: "\n", with: "⏎") }

let data = FileManager.default.contents(atPath: CommandLine.arguments[1])!
let root = try! JSONSerialization.jsonObject(with: data) as! [String: Any]
let cases = root["cases"] as! [[String: Any]]
check("exact shared vector count", cases.count == 12)
print("▶️  shared vectors (\(cases.count) cases)")
for c in cases {
    let name = c["name"] as! String
    let mode = EnvVarExport.ExportMode(rawValue: c["mode"] as! String)!
    let entries = (c["entries"] as! [[String: Any]]).map {
        EnvVarExport.Entry(key: $0["key"] as! String, value: $0["value"] as! String, note: $0["note"] as? String ?? "")
    }
    let expect = c["expect"] as! String
    let got = EnvVarExport.render(entries, mode: mode)
    check("\(name): file text", got == expect, "\n     got    \(shown(got))\n     expect \(shown(expect))")

    // Round trip (import-spec §2-§6).
    var roundTrip = true
    do {
        let parsed = try EnvVarImport.parse(got, format: .env)
        let want = entries.map { (key: $0.key, value: mode == .template ? "" : $0.value) }
        roundTrip = parsed.count == want.count
            && zip(parsed, want).allSatisfy { $0.key == $1.key && $0.value == $1.value }
            && !parsed.contains { $0.status == .invalidValue || $0.status == .invalidKey }
        check("\(name): round trip", roundTrip,
              "parsed \(parsed.map { "\($0.key)=\(shown($0.value)) [\($0.status.rawValue)]" })")
    } catch {
        roundTrip = false
        check("\(name): round trip", false, "parse threw \(error)")
    }
    if got == expect && roundTrip { print("  ✅ \(name)") }
}

print("▶️  iOS-only")
check("base64 is the default mode", EnvVarExport.ExportMode.default == .base64)
check("only template carries no values",
      !EnvVarExport.ExportMode.template.carriesValues && EnvVarExport.ExportMode.base64.carriesValues
      && EnvVarExport.ExportMode.plain.carriesValues)
check("bare-safe: the allowed punctuation", EnvVarExport.isBareSafe("a_b.c/d:e@f+g=h,i-j"))
check("bare-safe: no tab, no unicode, no base64: prefix",
      !EnvVarExport.isBareSafe("a\tb") && !EnvVarExport.isBareSafe("é") && !EnvVarExport.isBareSafe("base64:x"))
check("note: CRLF and blank lines fold to single spaces", EnvVarExport.singleLineNote("a\r\n\r\nb \n c") == "a b c")
// §8: an empty value is written bare (`KEY=`) in every mode, never `KEY=base64:`.
for mode in EnvVarExport.ExportMode.allCases {
    let text = EnvVarExport.render([.init(key: "EMPTY", value: ""), .init(key: "A", value: "1")], mode: mode)
    check("\(mode.rawValue): empty value is a bare KEY=",
          text.contains("\nEMPTY=\n") && !text.contains("EMPTY=base64:"), shown(text))
    let back = try! EnvVarImport.parse(text, format: .env)
    check("\(mode.rawValue): empty value reads back empty", back.first?.key == "EMPTY" && back.first?.value == "")
}
check("base64: exact text with an empty value",
      EnvVarExport.render([.init(key: "EMPTY", value: "")], mode: .base64) == "# minis-env-export v1 values=base64\nEMPTY=\n")
check("plain: exact text with an empty value",
      EnvVarExport.render([.init(key: "EMPTY", value: "")], mode: .plain) == "# minis-env-export v1 values=plain\nEMPTY=\n")
check("one entry per key", EnvVarExport.dedupedByKey([.init(key: "A", value: "1"), .init(key: "A", value: "2"),
                                                       .init(key: "B", value: "3")]).map(\.key) == ["A", "B"])
let pem = "-----BEGIN KEY-----\nabc\n-----END KEY-----\n"
let mixed: [EnvVarExport.Entry] = [.init(key: "PEM", value: pem), .init(key: "SPACE", value: " lead"),
                                   .init(key: "CJK", value: "密钥"), .init(key: "URL", value: "https://x.y/z")]
for mode in [EnvVarExport.ExportMode.base64, .plain] {
    let back = try! EnvVarImport.parse(EnvVarExport.render(mixed, mode: mode), format: .env)
    check("\(mode.rawValue): PEM, edge space and CJK survive the round trip",
          back.map(\.value) == mixed.map(\.value), "\(back.map { shown($0.value) })")
}
check("file name", EnvVarExport.fileName(mode: .template, date: Date(timeIntervalSince1970: 0)).hasSuffix("-template.env"))

print("\n\(passed) passed, \(failures) failed")
print("NATIVE_RECEIPT export \(cases.count) \(passed + failures) \(failures)")
exit(failures == 0 ? 0 : 1)
"""#

let ios = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
    .deletingLastPathComponent().deletingLastPathComponent()
let repo = ios.deletingLastPathComponent().deletingLastPathComponent()
let process = Process()
process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
process.arguments = ["python3", repo.appendingPathComponent("scripts/test_official116_native_20261213.py").path,
                     "--require-native", "--fixtures", "export"]
do { try process.run(); process.waitUntilExit() }
catch { print("NATIVE_NOTRUN: \(error)"); exit(2) }
exit(process.terminationStatus)
