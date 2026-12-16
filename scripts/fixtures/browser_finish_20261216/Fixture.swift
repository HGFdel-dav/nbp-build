// Offline fixture: only app/UI/registry/persistence boundaries below are synthetic.
// ACTUAL markers are replaced with byte-identical production declarations.
import Foundation

struct SilentLogger: Sendable { func info(_ text: String) {} }
let logger = SilentLogger()
/* ACTUAL_POLICY */

struct BrowserActionResult {
    let text: String
    var tabId: Int? = nil
    static func error(_ text: String) -> Self { Self(text: text) }
}

@MainActor final class BrowserUseManager {
    var currentURL = ""
    var loads: [String] = []
    var closes = 0
    var stops = 0
    func loadURL(_ text: String) { loads.append(Self.manualAddress(text)); currentURL = loads.last! }
    func closeBrowser() { closes += 1 }
    func stopLoading() { stops += 1 }
    /* ACTUAL_MANUAL */
    static func address(_ text: String) -> String { manualAddress(text) }
}

@MainActor final class BrowserTabPoolRegistry {
    static let shared = BrowserTabPoolRegistry()
    static let globalTabCap = 8
    var allow = true
    var requests = 0
    func requestSlot(for pool: BrowserTabPool) -> Bool { requests += 1; return allow }
}

@MainActor final class BrowserTabPool {
    static let maxTabs = 3
    static let agentTabQuota = 2
    static let idleTimeout: TimeInterval = 900
    /* ACTUAL_TAB */
    var tabs: [Tab] = []
    var selectedTabId = 0
    var windowNotice: String?
    var humanPresentations: Set<UUID> = []
    var savedURLs: [Int: String] = [:]
    var tabOwner: [Int: String] = [:]
    var lastTabByOwner: [String: Int] = [:]
    var preemptedTabIds: Set<Int> = []
    var restores = 0
    var persists = 0
    var touches = 0
    var activeManager: BrowserUseManager? { tabs.first { $0.id == selectedTabId }?.manager }
    func makeManager() -> BrowserUseManager { BrowserUseManager() }
    func isPrivileged(_ owner: String?) -> Bool { owner == nil }
    func tabIds(ownedBy owner: String) -> [Int] { tabOwner.filter { $0.value == owner }.map(\.key) }
    func effectiveMaxTabs(requestingOwner owner: String?) -> Int { Self.maxTabs }
    func restoreSavedURL(for id: Int, manager: BrowserUseManager) {
        restores += 1
        if let url = savedURLs[id] { manager.loadURL(url) }
    }
    func persistURLs() { persists += 1 }
    func touchActivity() { touches += 1 }
    func sweepIdle() { evictIdleTabs() }
    /* ACTUAL_READING */
    /* ACTUAL_NEW_HUMAN */
    /* ACTUAL_CREATE */
    /* ACTUAL_CLOSE */
    /* ACTUAL_IDLE */
    /* ACTUAL_REGISTRY_IDLE */
    /* ACTUAL_REGISTRY_BUSY */
    /* ACTUAL_MEMORY */
}

@MainActor struct SubmitField {
    var action: (() -> Void)?
    init(action: (() -> Void)? = nil) { self.action = action }
    func onSubmit(_ action: @escaping () -> Void) -> Self { Self(action: action) }
    func fire() { action?() }
}
@MainActor struct SheetBoundary {
    let pool: BrowserTabPool
    var addressText = ""
    init(_ pool: BrowserTabPool) { self.pool = pool }
    var manager: BrowserUseManager? { pool.activeManager }
    func submit() {
        SubmitField()
            /* ACTUAL_SUBMIT */
            .fire()
    }
    // Cancelling/dismissing intentionally never invokes submit (source guarded).
    func cancel() {}
}

@main struct BrowserFinishFixture {
    @MainActor static func check(_ ok: @autoclosure () -> Bool, _ name: String) {
        precondition(ok(), name)
    }
    @MainActor static func addressCases() {
        let cases: [(String, String)] = [
            ("https://portal.example/path?a=1", "https://portal.example/path?a=1"),
            ("HTTP://portal.example:8080/A?x=1#z", "HTTP://portal.example:8080/A?x=1#z"),
            ("file:///tmp/offline%20fixture.html?x=1#f", "file:///tmp/offline%20fixture.html?x=1#f"),
            ("file:/tmp/offline.html", "file:/tmp/offline.html"),
            ("minis://workspace/offline.html?x=1#f", "minis://workspace/offline.html?x=1#f"),
            ("MINIS:workspace/offline.html", "MINIS:workspace/offline.html"),
            ("about:blank", "about:blank"),
            ("custom+test://offline/path", "custom+test://offline/path"),
            ("portal.example", "https://portal.example"),
            ("intranet", "https://intranet"),
            ("xn--fsqu00a.xn--0zwm56d./", "https://xn--fsqu00a.xn--0zwm56d./"),
            ("[::1]", "https://[::1]"),
            ("[2001:db8::1]:443", "https://[2001:db8::1]:443"),
            ("[2001:db8::1]:8443/?return=https://external.example/", "https://[2001:db8::1]:8443/?return=https://external.example/"),
            ("localhost:8080", "https://localhost:8080"),
            ("portal.example:8443/path", "https://portal.example:8443/path"),
            ("portal.example/?return=https://external.example/a?x=1", "https://portal.example/?return=https://external.example/a?x=1"),
            ("portal.example/path/https://external.example/", "https://portal.example/path/https://external.example/"),
            ("portal.example/#https://external.example/", "https://portal.example/#https://external.example/"),
            ("portal.example/?sso=YStiL2M9PQ==&sig=%2B%2f%3D%25", "https://portal.example/?sso=YStiL2M9PQ==&sig=%2B%2f%3D%25"),
            ("https://portal.example/?sso=a+b/c==&return=https%3a%2f%2fexternal.example%2f#f%25", "https://portal.example/?sso=a+b/c==&return=https%3a%2f%2fexternal.example%2f#f%25"),
            ("portal.example/path%252F?a=%25&sso=YWJjLys=&x=1+2&x=3#part%2F", "https://portal.example/path%252F?a=%25&sso=YWJjLys=&x=1+2&x=3#part%2F"),
            ("例子.测试/?return=https://external.example/", "https://例子.测试/?return=https://external.example/"),
            ("例子.测试:8443/?return=https://external.example/", "https://例子.测试:8443/?return=https://external.example/"),
            ("[2001:db8::1]:8443/?sso=a+b/c==", "https://[2001:db8::1]:8443/?sso=a+b/c=="),
            ("[fe80::1%25en0]/?return=https://external.example/", "https://[fe80::1%25en0]/?return=https://external.example/"),
            ("127.0.0.1:8080/?return=https://external.example/", "https://127.0.0.1:8080/?return=https://external.example/"),
            ("portal.example:8443?return=https://external.example/", "https://portal.example:8443?return=https://external.example/")
        ]
        for (input, expected) in cases {
            check(BrowserUseManager.address(input) == expected, "manualAddress exact bytes: " + input)
        }
        print("ADDRESS_CASES=\(cases.count)")
    }
    @MainActor static func policyCases() {
        let a = UUID(), b = UUID(), c = UUID(), d = UUID(), other = UUID(), missing = UUID()
        let nodes: [BrowserHumanWindowPolicy.Node] = [(7,a,nil),(8,b,a),(9,c,a),(10,d,b),(11,other,nil)]
        for id in [7,8,9,10] {
            check(BrowserHumanWindowPolicy.visibleFamily(selected: id, nodes: nodes, presented: true) == [a,b,c,d], "family both directions")
        }
        check(BrowserHumanWindowPolicy.visibleFamily(selected: 7, nodes: nodes, presented: false).isEmpty, "hidden releases family")
        check(BrowserHumanWindowPolicy.visibleFamily(selected: 99, nodes: nodes, presented: true).isEmpty, "no selected life")
        let orphans: [BrowserHumanWindowPolicy.Node] = [(8,b,missing),(9,c,missing)]
        check(BrowserHumanWindowPolicy.visibleFamily(selected: 8, nodes: orphans, presented: true) == [b], "missing parent cannot bridge siblings")
        let newA = UUID()
        let reused: [BrowserHumanWindowPolicy.Node] = [(7,newA,nil),(8,b,a)]
        check(BrowserHumanWindowPolicy.visibleFamily(selected: 7, nodes: reused, presented: true) == [newA], "numeric opener reuse isolated")
        check(BrowserHumanWindowPolicy.visibleFamily(selected: 8, nodes: reused, presented: true) == [b], "orphan cannot adopt replacement")
        let cycle: [BrowserHumanWindowPolicy.Node] = [(7,a,b),(8,b,a)]
        check(BrowserHumanWindowPolicy.visibleFamily(selected: 7, nodes: cycle, presented: true) == [a,b], "cycle terminates")
        check(BrowserHumanWindowPolicy.selection(afterClosing: nodes[1], selected: 8, remaining: [nodes[4],nodes[0]]) == 7, "close selected child returns live opener")
        check(BrowserHumanWindowPolicy.selection(afterClosing: nodes[1], selected: 11, remaining: [nodes[0],nodes[4]]) == 11, "close background leaves selection")
        check(BrowserHumanWindowPolicy.selection(afterClosing: nodes[1], selected: 8, remaining: [nodes[4],reused[0]]) == 11, "missing opener uses first remaining only")
        check(BrowserHumanWindowPolicy.selection(afterClosing: nodes[0], selected: 7, remaining: []) == 0, "close last selection")
    }

    @MainActor static func tab(_ id: Int, parent: BrowserTabPool.Tab? = nil, gecko: Bool = false) -> BrowserTabPool.Tab {
        var t = BrowserTabPool.Tab(id: id, manager: BrowserUseManager())
        t.manager.currentURL = "https://offline.example/tab\(id)"
        t.lastActivityDate = .distantPast
        #if MINIS_GECKO_BROWSER
        if gecko { t.geckoOpenerLife = parent?.windowLife }
        else { t.openerLife = parent?.windowLife }
        #else
        t.openerLife = parent?.windowLife
        #endif
        return t
    }
    @MainActor static func lifetimeCases(gecko: Bool) {
        let p = BrowserTabPool()
        let root = tab(0), child = tab(1, parent: root, gecko: gecko)
        let grand = tab(2, parent: child, gecko: gecko), other = tab(3)
        p.tabs = [root,child,grand,other]; p.selectedTabId = 0
        let token = UUID(); p.humanPresentations.insert(token)
        check(p.humanReadingWindows == [root.windowLife,child.windowLife,grand.windowLife], "production reading nodes protect descendants from parent")
        p.sweepIdle()
        check(p.tabs.map(\.id) == [0,1,2] && other.manager.closes == 1, "timer keeps family only")
        check(p.evictAllIdleForMemoryWarning() == 0, "memory keeps visible family")
        p.selectedTabId = 2
        check(p.humanReadingWindows == [root.windowLife,child.windowLife,grand.windowLife], "child selection protects opener chain")
        p.humanPresentations.remove(token)
        check(p.evictAllIdleForMemoryWarning() == 3 && p.tabs.isEmpty, "hidden family reclaimable")
        check(root.manager.closes == 1 && child.manager.closes == 1 && grand.manager.closes == 1, "all reclaimed managers closed once")
        if !gecko { check(p.savedURLs[1] == nil && p.savedURLs[2] == nil, "WebKit popups never persisted") }
        // Gecko reading edges do NOT introduce WebKit close/restore semantics.
        if gecko { check(child.windowNode.parent == nil && child.readingNode.parent == root.windowLife, "Gecko retention only") }

        let c = BrowserTabPool(); let r = tab(0), ch = tab(1, parent: r, gecko: gecko)
        c.tabs = [r,ch]; c.selectedTabId = 1
        _ = c.closeTab(id: 1)
        check(c.selectedTabId == 0 && ch.manager.closes == 1 && c.savedURLs[1] == nil, "explicit close frees child and keeps opener")
        _ = c.closeTab(id: 0)
        check(c.tabs.isEmpty && r.manager.closes == 1, "explicit close last does not recreate")
        let orphan = tab(1, parent: r, gecko: gecko), replacement = tab(0)
        c.tabs = [replacement,orphan]; c.selectedTabId = 1; c.humanPresentations.insert(UUID())
        check(c.humanReadingWindows == [orphan.windowLife], "orphan ignores numeric-ID reuse")
        _ = c.closeTab(id: 1)
        check(replacement.manager.closes == 0, "closing orphan does not close replacement")

        let hidden = BrowserTabPool(); var busy = tab(2); busy.inUse = true
        let idle = tab(1); hidden.tabs = [idle,busy]; hidden.selectedTabId = 1
        hidden.sweepIdle()
        check(hidden.tabs.map(\.id) == [2] && busy.manager.closes == 0, "hidden timer reclaims idle only")
        hidden.preemptTabForRegistry(id: 2)
        check(hidden.tabs.isEmpty && busy.manager.stops == 1 && busy.manager.closes == 1 && hidden.preemptedTabIds == [2], "actual registry busy eviction")
        let registry = BrowserTabPool(); let ri = tab(0); registry.tabs = [ri]
        registry.evictTabForRegistry(id: 0)
        check(registry.tabs.isEmpty && ri.manager.closes == 1 && registry.savedURLs[0] != nil, "actual registry idle eviction")
    }
    @MainActor static func manualAfterLastTabCases() {
        let p = BrowserTabPool(); let root = tab(0); p.tabs = [root]
        _ = p.closeTab(id: 0)
        p.savedURLs[0] = "https://must-not-restore.example/old"
        var sheet = SheetBoundary(p)
        sheet.addressText = "portal.example/?sso=a+b/c==&return=https://external.example/#f%25"
        sheet.cancel()
        check(p.tabs.isEmpty && p.restores == 0 && p.touches == 0, "cancel after last tab creates nothing")
        let intended = sheet.addressText
        sheet.addressText = " \n\t "; sheet.submit()
        check(p.tabs.isEmpty && p.restores == 0, "empty submit creates nothing")
        sheet.addressText = " \n" + intended + "\t "; sheet.submit()
        check(p.tabs.count == 1 && !p.tabs[0].inUse, "submit creates human not agent tab")
        check(p.restores == 0 && p.savedURLs[0] == nil, "no old URL restored first")
        check(p.activeManager?.loads == ["https://" + intended] && p.touches == 1, "exact intended URL loaded once")
        let manager = p.activeManager!
        sheet.addressText = "HTTP://portal.example/final?sso=abc%2B%2F==#f"; sheet.submit()
        check(p.tabs.count == 1 && manager.loads.last == sheet.addressText && manager.loads.count == 2, "existing tab reused preserving URL")
        sheet.addressText = "portal.example/cancelled"; sheet.cancel()
        check(manager.loads.count == 2, "cancel existing edit does not load")
        _ = p.closeTab(id: 0)
        BrowserTabPoolRegistry.shared.allow = false
        sheet.addressText = "portal.example/denied"; sheet.submit()
        check(p.tabs.isEmpty && p.windowNotice != nil && p.restores == 0, "capacity denial no fallback or stale load")
        BrowserTabPoolRegistry.shared.allow = true
    }
    @MainActor static func main() {
        addressCases()
        policyCases()
        lifetimeCases(gecko: false)
        #if MINIS_GECKO_BROWSER
        lifetimeCases(gecko: true)
        #endif
        manualAfterLastTabCases()
        print("BROWSER_FINISH_EXTRACT_PASS")
    }
}
