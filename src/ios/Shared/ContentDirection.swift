// Adapted from iOS 1.16 Shared/BundleLanguageOverride.swift and ChatInputBar.swift.
// Text direction is independent of the positions of bubbles, buttons and gestures.
import Foundation

enum ContentDirection: Equatable {
    case leftToRight, rightToLeft

    static func firstStrong<S: StringProtocol>(in text: S) -> ContentDirection? {
        for scalar in text.unicodeScalars {
            if let direction = strongDirection(of: scalar) { return direction }
        }
        return nil
    }

    static func strongDirection(of scalar: Unicode.Scalar) -> ContentDirection? {
        switch scalar.value {
        case 0x200E: return .leftToRight       // LRM
        case 0x200F, 0x061C: return .rightToLeft  // RLM, ALM
        default: break
        }
        // Exclude marks, punctuation and digits even inside Arabic blocks.
        switch scalar.properties.generalCategory {
        case .uppercaseLetter, .lowercaseLetter, .titlecaseLetter, .modifierLetter,
             .otherLetter, .letterNumber: break
        default: return nil
        }
        switch scalar.value {
        case 0x0590...0x08FF, 0xFB1D...0xFDFF, 0xFE70...0xFEFC,
             0x10800...0x10FFF, 0x1E800...0x1EFFF: return .rightToLeft
        default: return .leftToRight
        }
    }

    // A boundary avoids rescanning a long pasted word from every offset.
    private static let tokenRegex = try! NSRegularExpression(
        pattern: #"(?<![A-Za-z0-9_~.:-])(?:[A-Za-z][A-Za-z0-9+.-]*://[^\s]+|[A-Za-z0-9_~.:-]*(?:[/\\][A-Za-z0-9_~.@%+=:-]*)+)"#
    )

    static func leftToRightTokenRanges(in text: String) -> [NSRange] {
        guard text.utf8.contains(47) || text.utf8.contains(92) else { return [] }
        let ns = text as NSString
        let full = NSRange(location: 0, length: ns.length)
        return tokenRegex.matches(in: text, range: full).compactMap { match in
            var range = match.range
            let trailing: [unichar] = [44, 46, 58, 59, 0x060C, 0x061B, 0x061F]
            while range.length > 0, trailing.contains(ns.character(at: NSMaxRange(range) - 1)) {
                range.length -= 1
            }
            return range.length > 1 ? range : nil
        }
    }
}

#if os(iOS)
import UIKit
import SwiftUI

// One instance per composer. Never rewrite the text, caret or marked text.
@MainActor
final class ComposerContentDirection {
    private var rtl = false
    private var embedded = false
    private var updating = false
    private static let ltrEmbedding = [NSNumber(value: NSWritingDirection.leftToRight.rawValue
        | NSWritingDirectionFormatType.embedding.rawValue)]

    func update(_ view: UITextView, replaced: Bool = false) {
        guard view.markedTextRange == nil, !updating else { return }
        let text = view.text ?? ""
        let wantsRTL: Bool
        if let first = ContentDirection.firstStrong(in: text) {
            wantsRTL = first == .rightToLeft
        } else {
            wantsRTL = text.isEmpty ? AppLayoutDirection.appTextIsRightToLeft : rtl
        }
        guard wantsRTL || rtl || embedded else { return }
        updating = true
        defer { updating = false }

        let storage = view.textStorage
        let full = NSRange(location: 0, length: storage.length)
        var typing = view.typingAttributes
        // Replacing .text can discard paragraph attributes even if RTL didn't change.
        let restyle = rtl != wantsRTL || replaced || text.isEmpty
        rtl = wantsRTL
        if restyle {
            let style = (typing[.paragraphStyle] as? NSParagraphStyle)?.mutableCopy() as? NSMutableParagraphStyle
                ?? NSMutableParagraphStyle()
            style.baseWritingDirection = rtl ? .rightToLeft : .natural
            style.alignment = rtl ? .right : .natural
            typing[.paragraphStyle] = style
            if full.length > 0 { storage.addAttribute(.paragraphStyle, value: style, range: full) }
        }
        // A slash, path or URL must not insert any bidi controls into user text.
        if embedded && full.length > 0 { storage.removeAttribute(.writingDirection, range: full) }
        if restyle || typing[.writingDirection] != nil {
            typing[.writingDirection] = nil
            view.typingAttributes = typing
        }
        embedded = false
        guard rtl else { return }
        for range in ContentDirection.leftToRightTokenRanges(in: text) where NSMaxRange(range) <= full.length {
            storage.addAttribute(.writingDirection, value: Self.ltrEmbedding, range: range)
            embedded = true
        }
    }
}

// Opt-in only. Apply at a settings root or to text, not to the chat shell.
extension AppLayoutDirection {
    static func settingsDirection(appLanguage: String) -> LayoutDirection? {
        isRightToLeft(language: effectiveLanguage(appLanguage: appLanguage)) ? .rightToLeft : nil
    }
}

private struct SettingsLayoutDirectionModifier: ViewModifier {
    @AppStorage("appLanguage") private var appLanguage = ""

    func body(content: Content) -> some View {
        if let direction = AppLayoutDirection.settingsDirection(appLanguage: appLanguage) {
            content.environment(\.layoutDirection, direction)
        } else {
            content
        }
    }
}

extension View {
    func settingsLayoutDirection() -> some View {
        modifier(SettingsLayoutDirectionModifier())
    }

    func keepsLeftToRight() -> some View {
        environment(\.layoutDirection, .leftToRight)
    }

    func monospacedInput(_ text: String, style: Font.TextStyle = .body) -> some View {
        let joinedPlaceholder = text.isEmpty && AppLayoutDirection.appTextIsRightToLeft
        return font(joinedPlaceholder ? .system(style) : .system(style, design: .monospaced))
            .keepsLeftToRight()
    }

    @ViewBuilder
    func contentTextDirection(_ text: String) -> some View {
        if ContentDirection.firstStrong(in: text) == .rightToLeft {
            multilineTextAlignment(.leading).environment(\.layoutDirection, .rightToLeft)
        } else {
            self
        }
    }
}
#endif
