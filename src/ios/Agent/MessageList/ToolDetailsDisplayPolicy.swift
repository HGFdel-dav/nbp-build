import Foundation

/// Render-only preference. It never changes tool inputs, outputs or execution.
/// Default OFF preserves the published compact capsules and their exact height.
enum ToolDetailsDisplayPolicy {
    static let settingsKey = "appearance.showToolDetails"
    static let defaultValue = false
    static let previewBytes = 512
    static let previewHeight: Double = 72
    static let previewSpacing: Double = 4

    static var isEnabled: Bool {
        (UserDefaults.standard.object(forKey: settingsKey) as? Bool) ?? defaultValue
    }

    static func rowHeight(isHelperCard: Bool = false, enabled: Bool? = nil) -> Double {
        let base: Double = isHelperCard ? 58 : 36
        return (enabled ?? isEnabled) ? base + previewSpacing + previewHeight : base
    }

    static func groupHeight(enabled: Bool? = nil) -> Double {
        (enabled ?? isEnabled) ? 46 + previewSpacing + previewHeight : 46
    }

    static func cacheSuffix(isTool: Bool) -> String {
        guard isTool else { return "" }
        return isEnabled ? ":tool-details-on" : ""
    }

    /// Build only a bounded plain-text preview, not a whole JSON/Markdown tree.
    /// The full text remains available through the existing detail sheet.
    static func preview(_ raw: String?) -> String? {
        guard let raw, !raw.isEmpty else { return nil }
        let head = String(decoding: raw.utf8.prefix(previewBytes), as: UTF8.self)
        let compact = head.replacingOccurrences(of: "\r", with: " ")
            .replacingOccurrences(of: "\n", with: " ")
            .replacingOccurrences(of: "\t", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return compact.isEmpty ? nil : compact
    }
}
