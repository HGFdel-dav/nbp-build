import Foundation

// BEGIN BrowserWindowPlan
/// Pure ownership policy. Repeated updates never outrank a newer presentation.
struct BrowserWindowPlan {
    enum Target: Equatable { case none, anchor, slot(Int) }
    struct Claim {
        let id: Int
        var inWindow: Bool
        let sequence: Int
    }
    let keepsWindow: Bool
    private(set) var closed = false
    private(set) var claims: [Claim] = []
    private var sequence = 0

    init(keepsWindow: Bool) { self.keepsWindow = keepsWindow }

    mutating func claim(_ id: Int, inWindow: Bool) {
        guard !closed else { return }
        if let index = claims.firstIndex(where: { $0.id == id }) {
            claims[index].inWindow = inWindow
        } else {
            sequence += 1
            claims.append(Claim(id: id, inWindow: inWindow, sequence: sequence))
        }
    }
    mutating func releaseSlot(_ id: Int) { claims.removeAll { $0.id == id } }
    mutating func close() { closed = true; claims.removeAll() }
    var target: Target {
        guard !closed else { return .none }
        if let shown = claims.filter({ $0.inWindow }).max(by: { $0.sequence < $1.sequence }) {
            return .slot(shown.id)
        }
        if keepsWindow { return .anchor }
        if let last = claims.max(by: { $0.sequence < $1.sequence }) { return .slot(last.id) }
        return .none
    }
}
// END BrowserWindowPlan

#if canImport(UIKit) && canImport(WebKit)
import UIKit
import WebKit
import ObjectiveC

/// Same responder gate as the fixed upstream agent web view; DOM focus and
/// value-setting remain available to automation, but hidden tabs cannot take UI focus.
@MainActor
final class BrowserAgentWebView: WKWebView {
    weak var browserPlacement: BrowserWindowPlacement?
    override var canBecomeFirstResponder: Bool {
        browserPlacement?.isHeadless != false ? false : super.canBecomeFirstResponder
    }
    override func becomeFirstResponder() -> Bool {
        guard browserPlacement?.isHeadless == false else { return false }
        return super.becomeFirstResponder()
    }
}

@MainActor
final class BrowserWindowAnchorView: UIView {
    init(side: CGFloat = 1) {
        super.init(frame: CGRect(x: 0, y: 0, width: side, height: side))
        clipsToBounds = true
        alpha = 0.01 // Clipped, not hidden: WebKit still sees a window.
        isUserInteractionEnabled = false
        isAccessibilityElement = false
        accessibilityElementsHidden = true
        backgroundColor = .clear
        isOpaque = false
    }
    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }
}

/// Detects real window changes, not SwiftUI onAppear timing.
@MainActor
final class BrowserWindowSlotView: UIView {
    private static var nextID = 0
    let slotID: Int
    private(set) weak var placement: BrowserWindowPlacement?
    private weak var legacySurface: UIView?
    var onWindowAttached: (() -> Void)?

    override init(frame: CGRect = .zero) {
        Self.nextID += 1
        slotID = Self.nextID
        super.init(frame: frame)
        clipsToBounds = true
    }
    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    func bind(_ owner: BrowserWindowPlacement) {
        if placement !== owner {
            dismantle()
            placement = owner
        }
        owner.claim(self)
    }
    /// Preserve the compile-time Gecko surface path without starting that engine.
    func bindLegacySurface(_ surface: UIView) {
        if legacySurface !== surface {
            dismantle()
            legacySurface = surface
            surface.translatesAutoresizingMaskIntoConstraints = true
            surface.autoresizingMask = [.flexibleWidth, .flexibleHeight]
            addSubview(surface)
        }
        surface.frame = bounds
    }
    func dismantle() {
        let owner = placement
        placement = nil
        owner?.releaseSlot(self)
        if let surface = legacySurface, surface.superview === self { surface.removeFromSuperview() }
        legacySurface = nil
    }
    override func didMoveToWindow() {
        super.didMoveToWindow()
        placement?.claim(self)
        if window != nil { onWindowAttached?() }
    }
    override func layoutSubviews() {
        super.layoutSubviews()
        placement?.layout(self)
        if let surface = legacySurface, surface.superview === self { surface.frame = bounds }
    }
}

/// One owner per WKWebView; only this owner moves it. No new UIWindow, activation,
/// key-window changes, navigation, data-store changes or UI focus requests.
@MainActor
final class BrowserWindowPlacement {
    private struct WeakSlot { weak var view: BrowserWindowSlotView? }
    private static var previewKey: UInt8 = 0
    private weak var webView: WKWebView?
    private weak var preferredScene: UIWindowScene?
    private let viewport: CGSize
    private var plan: BrowserWindowPlan
    private var slots: [Int: WeakSlot] = [:]
    private var anchor: BrowserWindowAnchorView?
    private var observers: [NSObjectProtocol] = []
    private var savedInset: UIScrollView.ContentInsetAdjustmentBehavior?
    private var savedLinkPreview: Bool?
    private var savedTextInteraction: Bool?
    private var applying = false
    private(set) var isHeadless = true
    var restoreViewport: (() -> Void)?

    init(webView: WKWebView, viewport: CGSize, keepsWindow: Bool = true) {
        self.webView = webView
        self.viewport = viewport
        self.plan = BrowserWindowPlan(keepsWindow: keepsWindow)
        if keepsWindow {
            (webView as? BrowserAgentWebView)?.browserPlacement = self
            let names: [Notification.Name] = [UIApplication.didBecomeActiveNotification,
                UIWindow.didBecomeKeyNotification, UIWindow.didBecomeVisibleNotification,
                UIWindow.didBecomeHiddenNotification, UIScene.didActivateNotification]
            for name in names {
                observers.append(NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) {
                    [weak self] _ in
                    Task { @MainActor [weak self] in self?.ensureWindow() }
                })
            }
        }
    }

    /// Previews share ownership between presentations but are never anchored or headless-gated.
    static func preview(for webView: WKWebView) -> BrowserWindowPlacement {
        if let owner = objc_getAssociatedObject(webView, &previewKey) as? BrowserWindowPlacement { return owner }
        let owner = BrowserWindowPlacement(webView: webView, viewport: webView.bounds.size, keepsWindow: false)
        objc_setAssociatedObject(webView, &previewKey, owner, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
        return owner
    }

    func ensureWindow() { apply() }
    func claim(_ slot: BrowserWindowSlotView) {
        guard !plan.closed else { return }
        slots[slot.slotID] = WeakSlot(view: slot)
        if let scene = slot.window?.windowScene { preferredScene = scene }
        plan.claim(slot.slotID, inWindow: slot.window != nil)
        apply()
    }
    func releaseSlot(_ slot: BrowserWindowSlotView) {
        plan.releaseSlot(slot.slotID)
        slots.removeValue(forKey: slot.slotID)
        apply()
    }
    func layout(_ slot: BrowserWindowSlotView) {
        guard !applying, plan.target == .slot(slot.slotID), let webView,
              webView.superview === slot else { return }
        if webView.frame != slot.bounds { webView.frame = slot.bounds }
    }

    /// Terminal: a stale SwiftUI update/dismantle may not resurrect a closed/rebuilt tab.
    func release() {
        guard !plan.closed else { return }
        plan.close()
        for token in observers { NotificationCenter.default.removeObserver(token) }
        observers.removeAll()
        apply()
        slots.removeAll()
        anchor?.removeFromSuperview()
        anchor = nil
        restoreViewport = nil
        (webView as? BrowserAgentWebView)?.browserPlacement = nil
        webView = nil
    }

    private weak var mountedContainer: UIView?
    private var appliedHeadless: Bool?

    func documentChanged() {
        guard plan.keepsWindow, !plan.closed else { return }
        applyMedia(isHeadless, force: true)
    }

    private func liveWindow() -> UIWindow? {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
            .filter { $0.activationState == .foregroundActive || $0.activationState == .foregroundInactive }
        let preferred = preferredScene ?? webView?.window?.windowScene
        let ordered = scenes.filter { $0 === preferred } + scenes.filter { $0 !== preferred }
        for scene in ordered {
            let windows = scene.windows.filter { !$0.isHidden && $0.alpha > 0 && $0.windowLevel == .normal }
            if let window = windows.first(where: { $0.isKeyWindow }) ?? windows.first { return window }
        }
        return nil // No activation, synthetic window or off-window load fallback.
    }

    private func apply() {
        guard !applying, let webView else { return }
        applying = true
        defer { applying = false }
        for (id, ref) in slots where ref.view == nil {
            plan.releaseSlot(id)
            slots.removeValue(forKey: id)
        }
        let target = plan.target
        let current = webView.superview
        switch target {
        case .none:
            if plan.keepsWindow { applyMedia(true) }
            if current === mountedContainer { webView.removeFromSuperview() }
            restoreInsets(webView)
            mountedContainer = nil
        case .anchor:
            applyMedia(true)
            guard let window = liveWindow() else { return }
            let host = anchor ?? BrowserWindowAnchorView()
            anchor = host
            if host.superview !== window { window.insertSubview(host, at: 0) }
            if current !== host {
                restoreViewport?()
                if savedInset == nil { savedInset = webView.scrollView.contentInsetAdjustmentBehavior }
                webView.scrollView.contentInsetAdjustmentBehavior = .never
                webView.translatesAutoresizingMaskIntoConstraints = true
                webView.autoresizingMask = []
                host.addSubview(webView) // Reparent directly; no detached interval or reload.
            }
            mountedContainer = host
            let frame = CGRect(origin: .zero, size: viewport)
            if webView.frame != frame { webView.frame = frame }
            webView.setNeedsLayout()
            webView.layoutIfNeeded()
        case .slot(let id):
            guard let slot = slots[id]?.view else { return }
            if plan.keepsWindow { applyMedia(slot.window == nil) }
            restoreInsets(webView)
            if current !== slot {
                webView.translatesAutoresizingMaskIntoConstraints = true
                webView.autoresizingMask = [.flexibleWidth, .flexibleHeight]
                slot.addSubview(webView)
            }
            mountedContainer = slot
            if webView.frame != slot.bounds { webView.frame = slot.bounds }
        }
    }

    private func restoreInsets(_ webView: WKWebView) {
        if let savedInset {
            webView.scrollView.contentInsetAdjustmentBehavior = savedInset
            self.savedInset = nil
        }
    }

    private func applyMedia(_ headless: Bool, force: Bool = false) {
        guard let webView else { return }
        isHeadless = headless
        guard force || appliedHeadless != headless else { return }
        appliedHeadless = headless
        if headless {
            if savedLinkPreview == nil { savedLinkPreview = webView.allowsLinkPreview }
            if savedTextInteraction == nil { savedTextInteraction = webView.configuration.preferences.isTextInteractionEnabled }
            webView.allowsLinkPreview = false
            webView.configuration.preferences.isTextInteractionEnabled = false
            webView.endEditing(true)
        } else {
            if let savedLinkPreview { webView.allowsLinkPreview = savedLinkPreview; self.savedLinkPreview = nil }
            if let savedTextInteraction {
                webView.configuration.preferences.isTextInteractionEnabled = savedTextInteraction
                self.savedTextInteraction = nil
            }
        }
        // iOS 15.0 public API; the script also prevents hidden fullscreen/PiP requests.
        webView.setAllMediaPlaybackSuspended(headless, completionHandler: nil)
        webView.evaluateJavaScript(BrowserWindowMediaScript.call(headless), completionHandler: nil)
    }
}

/// Navigation starts headless. Cross-origin child frames inherit the parent's
/// state through a source-checked message; late frames ask again. No page data/logs.
enum BrowserWindowMediaScript {
    static func call(_ hidden: Bool) -> String {
        let flag = hidden ? "true" : "false"
        return "window.__minisBrowserWindow && window.__minisBrowserWindow.setHidden(\(flag));"
    }
    static func userScript() -> WKUserScript {
        WKUserScript(source: source, injectionTime: .atDocumentStart, forMainFrameOnly: false)
    }
    static let source = #"""
(function () {
    if (window.__minisBrowserWindow) return;
    var hidden = true;
    var setKind = 'minis-browser-window-set-v1';
    var askKind = 'minis-browser-window-ask-v1';
    function setHidden(value) {
        hidden = value === true;
        if (hidden) document.querySelectorAll('audio,video').forEach(function (m) { m.pause(); });
        for (var i = 0; i < window.frames.length; i++) {
            try { window.frames[i].postMessage({ kind: setKind, hidden: hidden }, '*'); } catch (_) {}
        }
    }
    window.__minisBrowserWindow = { setHidden: setHidden };
    addEventListener('message', function (event) {
        var data = event.data;
        if (!data || typeof data !== 'object') return;
        if (data.kind === setKind && window !== window.top && event.source === window.parent) {
            setHidden(data.hidden);
        } else if (data.kind === askKind && event.source) {
            // Only answer direct children, never an unrelated window or the opener.
            for (var i = 0; i < window.frames.length; i++) {
                if (event.source === window.frames[i]) {
                    event.source.postMessage({ kind: setKind, hidden: hidden }, '*'); break;
                }
            }
        }
    });
    if (window !== window.top) window.parent.postMessage({ kind: askKind }, '*');
    function gate(proto, key) {
        var original = proto && proto[key];
        if (typeof original !== 'function') return;
        proto[key] = function () {
            if (hidden) return Promise.reject(new DOMException('Hidden browser media is suspended', 'AbortError'));
            return original.apply(this, arguments);
        };
    }
    gate(HTMLMediaElement.prototype, 'play');
    gate(Element.prototype, 'requestFullscreen');
    gate(Element.prototype, 'webkitRequestFullscreen');
    gate(HTMLVideoElement.prototype, 'requestPictureInPicture');
    var presentation = HTMLVideoElement.prototype.webkitSetPresentationMode;
    if (presentation) HTMLVideoElement.prototype.webkitSetPresentationMode = function (mode) {
        if (hidden && mode !== 'inline') return;
        return presentation.apply(this, arguments);
    };
    addEventListener('play', function (event) {
        if (hidden && event.target && event.target.pause) event.target.pause();
    }, true);
})();
"""#
}
#endif
