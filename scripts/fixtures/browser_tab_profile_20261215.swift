// Synthetic settings/managers only; METHOD slots are exact production Swift.
// No UIKit/WKWebView, real preferences, network or model request.
import Foundation
struct BrowserActionResult { var text: String; var tabId: Int? = nil; var failed = false
    static func error(_ value: String) -> Self { Self(text: value, failed: true) }
}
enum UserAgentProfile: String { case mobileSafari, desktopSafari, custom
    static func parse(_ raw: String?) -> UserAgentProfile? {
        guard let raw else { return nil }
        let key = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased().replacingOccurrences(of: "-", with: "_")
        switch key { case "desktop": return .desktopSafari; case "mobile": return .mobileSafari; default: return UserAgentProfile(rawValue: key) }
    }
    var userAgentString: String? { self == .custom ? nil : rawValue }
    var viewportSize: (width:Int,height:Int) { self == .desktopSafari ? (1440,900) : (390,844) }
}
final class FakeWebView { var customUserAgent: String? }
@MainActor final class BrowserUseManager {
    var currentProfile: UserAgentProfile = .mobileSafari
    let webView = FakeWebView(); var sizes: [(Int,Int)] = []; var ensures = 0
    func setViewport(width:Int,height:Int,profile:UserAgentProfile,customUA:String?) {
        sizes.append((width,height)); currentProfile=profile; webView.customUserAgent=customUA
    }
    func ensureBrowserWindow() { ensures += 1 }
}
@MainActor final class Pool {
    struct Tab { let manager: BrowserUseManager }
    var tabs: [Tab] = []
    var userAgentProfile: UserAgentProfile = .mobileSafari
    var customUserAgentString = ""
    var customViewportWidth=0,customViewportHeight=0,sessionViewportWidth=0,sessionViewportHeight=0
    static let uaProfileKey="profile",uaCustomStringKey="custom",viewportWidthKey="width",viewportHeightKey="height"
    static let defaults = UserDefaults(suiteName:"BrowserTabFixture."+UUID().uuidString)!
    struct Changes { func send() {} }; let objectWillChange = Changes()
    func persistURLs() {}
    /* METHODS */
}
@main struct Run {
    @MainActor static func main() async {
        let p=Pool(),a=BrowserUseManager(),b=BrowserUseManager();p.tabs=[.init(manager:a),.init(manager:b)]
        let r=p.setUserAgent(.desktopSafari,onTab:1,manager:a)
        precondition(!r.failed && r.tabId==1 && a.currentProfile == .desktopSafari && a.sizes.count==1)
        precondition(a.sizes[0].0==1440 && b.sizes.isEmpty && p.userAgentProfile == .mobileSafari)
        p.setSessionViewport(width:1920,height:1080)
        precondition(a.currentProfile == .desktopSafari && b.currentProfile == .mobileSafari)
        precondition(a.sizes.last!.0==1920 && b.sizes.last!.0==1920)
        p.resetSessionViewport()
        precondition(a.sizes.last!.0==1440 && b.sizes.last!.0==390)
        let n=a.sizes.count;precondition(p.setUserAgent(.custom,onTab:1,manager:a).failed && a.sizes.count==n)
        p.customUserAgentString="fixture-custom";p.setUserAgentProfile(.custom)
        precondition(a.sizes.count==n && b.currentProfile == .mobileSafari)
        precondition(!p.setUserAgent(.custom,onTab:1,manager:a).failed && a.webView.customUserAgent=="fixture-custom")
        let before=a.sizes.count;p.setGlobalViewport(width:1200,height:1000)
        precondition(a.sizes.count==before && p.resolvedViewportSize(for:.mobileSafari).width==1200)
        let cancelled=Task { @MainActor () -> Bool in
            withUnsafeCurrentTask { $0?.cancel() }
            return p.setUserAgent(.mobileSafari,onTab:1,manager:a).failed
        }
        let wasCancelled = await cancelled.value
        precondition(wasCancelled);precondition(a.sizes.count==before)
        print("BROWSER_TAB_PROFILE_NATIVE_PASS single_tab,other_tabs,session,reset,defaults,custom,cancel")
    }
}
