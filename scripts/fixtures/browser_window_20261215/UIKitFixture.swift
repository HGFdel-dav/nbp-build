import UIKit
import WebKit

// Real UIKit/WebKit source fixture, typechecked in Swift 5/6 only with Apple SDK.
// exercise(in:) must run on an explicit foreground iOS test host. NOT run by this task.
enum BrowserWindowUIKitFixture {
    @MainActor
    static func exercise(in scene: UIWindowScene) {
        let window = UIWindow(windowScene: scene)
        let controller = UIViewController()
        window.rootViewController = controller
        window.isHidden = false
        defer { window.isHidden = true }
        let size = CGSize(width: 390, height: 844)
        let web = BrowserAgentWebView(frame: CGRect(origin: .zero, size: size))
        let savedText = web.configuration.preferences.isTextInteractionEnabled
        let owner = BrowserWindowPlacement(webView: web, viewport: size)
        defer { owner.release() }
        owner.ensureWindow()
        precondition(web.window != nil && owner.isHeadless)
        precondition(web.frame.size == size && !web.canBecomeFirstResponder)
        let first = BrowserWindowSlotView(frame: CGRect(x: 0, y: 0, width: 720, height: 400))
        controller.view.addSubview(first)
        first.bind(owner)
        precondition(web.superview === first && !owner.isHeadless)
        precondition(web.configuration.preferences.isTextInteractionEnabled == savedText)
        let second = BrowserWindowSlotView(frame: first.frame)
        controller.view.addSubview(second)
        second.bind(owner)
        first.bind(owner)
        precondition(web.superview === second) // Old SwiftUI update cannot steal.
        second.dismantle()
        precondition(web.superview === first)
        first.removeFromSuperview() // Native window-loss path, before dismantle.
        precondition(web.window != nil && owner.isHeadless && web.frame.size == size)
        first.dismantle()
        owner.release()
        first.bind(owner) // Closed/retired owner cannot reattach.
        precondition(web.superview == nil && web.window == nil)
        precondition(!web.becomeFirstResponder())

        let replacement = BrowserAgentWebView(frame: CGRect(x: 0, y: 0, width: 1024, height: 768))
        let next = BrowserWindowPlacement(webView: replacement, viewport: replacement.frame.size)
        next.ensureWindow()
        precondition(replacement.window != nil && replacement !== web)
        precondition(web.window == nil)
        next.release()

        let manual = WKWebView(frame: .zero)
        let preview = BrowserWindowPlacement.preview(for: manual)
        let a = BrowserWindowSlotView(frame: first.frame)
        let b = BrowserWindowSlotView(frame: first.frame)
        controller.view.addSubview(a); controller.view.addSubview(b)
        a.bind(preview); b.bind(preview); a.bind(preview)
        precondition(manual.superview === b)
        b.dismantle()
        precondition(manual.superview === a)
        a.dismantle()
        precondition(manual.window == nil) // Manual preview never anchors.
    }

    #if MINIS_BROWSER_WINDOW_APP_TESTS
    // Enable only in the real application test target, not stand-in manager code.
    @MainActor
    static func exerciseManagerRebuildAndClose() {
        let manager = BrowserUseManager()
        let old = manager.webView
        manager.setViewport(width: 1024, height: 768, profile: .desktopSafari, customUA: nil)
        precondition(manager.webView !== old && old.window == nil)
        precondition(manager.webView.configuration.processPool === BrowserUseManager.sharedProcessPool)
        manager.closeBrowser()
        manager.ensureBrowserWindow()
        precondition(manager.browserWindowPlacement == nil && manager.webView.window == nil)
    }
    #endif
}
