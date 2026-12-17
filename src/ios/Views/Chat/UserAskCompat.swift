//
//  UserAskCompat.swift
//  Minis
//
//  iOS 15.5 compatibility shims for the official 1.16 user_ask card:
//  - `UserAskViewThatFits`: a 3-candidate backport of SwiftUI's iOS 16
//    `ViewThatFits(in: .horizontal)` (the official card uses it once, for the
//    confirm action bar). Picks the first candidate whose ideal width fits
//    the offered width; falls back to the last (stacked) candidate.
//  - `UserAskMultilineTextField`: the official input sheet's
//    `TextField("", text: $text, axis: .vertical)` + `.lineLimit(3...8)` is
//    iOS 16 only. This is a UITextView-backed field that grows between 3 and
//    8 lines and then scrolls, keeps @FocusState focus behaviour and mirrors
//    text (so the existing VoiceInputViewModel / InlineVoiceInputView panel
//    writing into `$text` shows up in the box, exactly as the official sheet
//    relies on).

import SwiftUI
import UIKit

// MARK: - ViewThatFits (iOS 16) backport for the confirm action bar

private struct UserAskAvailableWidthKey: PreferenceKey {
    static var defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) { value = max(value, nextValue()) }
}

private struct UserAskMeasuredWidthKey: PreferenceKey {
    static var defaultValue: [Int: CGFloat] = [:]
    static func reduce(value: inout [Int: CGFloat], nextValue: () -> [Int: CGFloat]) {
        value.merge(nextValue(), uniquingKeysWith: max)
    }
}

/// Minimal 3-child horizontal ViewThatFits for iOS 15.5.
struct UserAskViewThatFits<A: View, B: View, C: View>: View {
    let a: A
    let b: B
    let c: C
    let axes: Axis.Set
    @State private var availableWidth: CGFloat = .greatestFiniteMagnitude
    @State private var widths: [Int: CGFloat] = [:]

    init(in axes: Axis.Set = [.horizontal, .vertical],
         @ViewBuilder content: () -> TupleView<(A, B, C)>) {
        self.axes = axes
        let v = content().value
        self.a = v.0
        self.b = v.1
        self.c = v.2
    }

    private var chosen: Int {
        guard axes.contains(.horizontal) else { return 0 }
        if (widths[0] ?? 0) <= availableWidth { return 0 }
        if (widths[1] ?? 0) <= availableWidth { return 1 }
        return 2
    }

    var body: some View {
        Group {
            if chosen == 0 { a } else if chosen == 1 { b } else { c }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(GeometryReader { proxy in
            Color.clear.preference(key: UserAskAvailableWidthKey.self, value: proxy.size.width)
        })
        .onPreferenceChange(UserAskAvailableWidthKey.self) { w in
            if abs(w - availableWidth) > 0.5 { availableWidth = w }
        }
        .background(alignment: .topLeading) { measurer }
    }

    private var measurer: some View {
        ZStack(alignment: .topLeading) {
            a.fixedSize(horizontal: true, vertical: false)
                .background(GeometryReader { g in
                    Color.clear.preference(key: UserAskMeasuredWidthKey.self, value: [0: g.size.width])
                })
            b.fixedSize(horizontal: true, vertical: false)
                .background(GeometryReader { g in
                    Color.clear.preference(key: UserAskMeasuredWidthKey.self, value: [1: g.size.width])
                })
            c.fixedSize(horizontal: true, vertical: false)
                .background(GeometryReader { g in
                    Color.clear.preference(key: UserAskMeasuredWidthKey.self, value: [2: g.size.width])
                })
        }
        .hidden()
        .allowsHitTesting(false)
        .accessibilityHidden(true)
        .onPreferenceChange(UserAskMeasuredWidthKey.self) { w in
            if w != widths { widths = w }
        }
    }
}

// MARK: - Growing multiline text field (TextField axis: .vertical is iOS 16)

final class UserAskGrowingTextView: UITextView {
    var minHeight: CGFloat = 88
    var maxHeight: CGFloat = 196
    private var lastLayoutWidth: CGFloat = 0

    override var intrinsicContentSize: CGSize {
        let w = max(bounds.width, 1)
        let fit = sizeThatFits(CGSize(width: w, height: CGFloat.greatestFiniteMagnitude))
        return CGSize(width: UIView.noIntrinsicMetric, height: min(max(fit.height, minHeight), maxHeight))
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        if abs(bounds.width - lastLayoutWidth) > 0.5 {
            lastLayoutWidth = bounds.width
            invalidateIntrinsicContentSize()
        }
    }
}

struct UserAskMultilineTextField: UIViewRepresentable {
    @Binding var text: String
    var isFocused: FocusState<Bool>.Binding
    var fontSize: CGFloat = 16.5

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeUIView(context: Context) -> UserAskGrowingTextView {
        let tv = UserAskGrowingTextView(frame: .zero)
        tv.delegate = context.coordinator
        tv.backgroundColor = .clear
        tv.textContainerInset = UIEdgeInsets(top: 10, left: 8, bottom: 10, right: 8)
        tv.textContainer.lineFragmentPadding = 0
        tv.isScrollEnabled = true
        tv.alwaysBounceVertical = false
        tv.autocorrectionType = .default
        tv.accessibilityIdentifier = "userAskInputField"
        tv.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        applyMetrics(tv)
        tv.text = text
        return tv
    }

    func updateUIView(_ uiView: UserAskGrowingTextView, context: Context) {
        context.coordinator.parent = self
        applyMetrics(uiView)
        if uiView.text != text {
            uiView.text = text
            uiView.invalidateIntrinsicContentSize()
        }
        if isFocused.wrappedValue && !uiView.isFirstResponder {
            DispatchQueue.main.async {
                if isFocused.wrappedValue, !uiView.isFirstResponder { uiView.becomeFirstResponder() }
            }
        } else if !isFocused.wrappedValue && uiView.isFirstResponder {
            uiView.resignFirstResponder()
        }
    }

    private func applyMetrics(_ tv: UserAskGrowingTextView) {
        let font = UIFont.systemFont(ofSize: fontSize)
        if tv.font != font { tv.font = font }
        let line = font.lineHeight + 2
        tv.minHeight = ceil(line * 3 + 20)
        tv.maxHeight = ceil(line * 8 + 20)
    }

    final class Coordinator: NSObject, UITextViewDelegate {
        var parent: UserAskMultilineTextField
        init(_ parent: UserAskMultilineTextField) { self.parent = parent }

        func textViewDidChange(_ textView: UITextView) {
            parent.text = textView.text
            textView.invalidateIntrinsicContentSize()
        }

        func textViewDidBeginEditing(_ textView: UITextView) {
            if !parent.isFocused.wrappedValue { parent.isFocused.wrappedValue = true }
        }

        func textViewDidEndEditing(_ textView: UITextView) {
            if parent.isFocused.wrappedValue { parent.isFocused.wrappedValue = false }
        }
    }
}
