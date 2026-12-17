import Foundation
/* ACTUAL_TOOL_DETAILS_POLICY */

// Keep the test-only settings and counters on the same actor as the entry.
@MainActor @main struct ToolDetails433Fixture {
    static let suiteName = "ToolDetails433." + UUID().uuidString
    static let fixtureDefaults = UserDefaults(suiteName: suiteName)!
    static var failures = 0
    static var checks = 0

    static func expect(_ label: String, _ ok: Bool) {
        checks += 1
        if !ok { print("FAIL \(label)"); failures += 1 }
    }

    static func main() {
        failures = 0
        checks = 0
        fixtureDefaults.removePersistentDomain(forName: suiteName)
        expect("default off", ToolDetailsDisplayPolicy.isEnabled == false)
        expect("legacy capsule heights", ToolDetailsDisplayPolicy.rowHeight() == 36 && ToolDetailsDisplayPolicy.rowHeight(isHelperCard: true) == 58 && ToolDetailsDisplayPolicy.groupHeight() == 46)
        expect("no cache suffix while off", ToolDetailsDisplayPolicy.cacheSuffix(isTool: true).isEmpty && ToolDetailsDisplayPolicy.cacheSuffix(isTool: false).isEmpty)
        expect("explicit enabled geometry", ToolDetailsDisplayPolicy.rowHeight(enabled: true) == 112 && ToolDetailsDisplayPolicy.rowHeight(isHelperCard: true, enabled: true) == 134 && ToolDetailsDisplayPolicy.groupHeight(enabled: true) == 122)
        expect("bounded preview and whitespace cleanup", ToolDetailsDisplayPolicy.preview(String(repeating: "x", count: 800))?.count == 512 && ToolDetailsDisplayPolicy.preview("a\nb\tc\rd") == "a b c d")
        expect("empty and whitespace previews hidden", ToolDetailsDisplayPolicy.preview(nil) == nil && ToolDetailsDisplayPolicy.preview("") == nil && ToolDetailsDisplayPolicy.preview(" \n\t ") == nil)
        fixtureDefaults.set(true, forKey: ToolDetailsDisplayPolicy.settingsKey)
        expect("persisted setting read", ToolDetailsDisplayPolicy.isEnabled && ToolDetailsDisplayPolicy.rowHeight() == 112 && ToolDetailsDisplayPolicy.groupHeight() == 122 && ToolDetailsDisplayPolicy.cacheSuffix(isTool: true) == ":tool-details-on")
        expect("non-tool cache key unchanged", ToolDetailsDisplayPolicy.cacheSuffix(isTool: false).isEmpty)
        fixtureDefaults.removePersistentDomain(forName: suiteName)
        if failures == 0 && checks == 8 { print("TOOL_DETAILS433_NATIVE_PASS checks=8") } else { exit(1) }
    }
}
