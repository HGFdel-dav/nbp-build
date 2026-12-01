@MainActor final class NavigationHarness {
    var value=NavigationPath()
    var owner=UUID()
    let driver=SessionNavigationDriver()
    let root=UIViewController()
    let nav=UINavigationController()
    var pages:[UIViewController]=[]
    var rootReceipts=0
    init(appeared:Bool=true) {
        nav.viewControllers=[root]
        driver.bind(Binding(get:{[unowned self] in self.value},set:{[unowned self] in self.value=$0}),owner:owner) { [weak self] in self?.rootReceipts+=1 }
        driver.observeRoot(root,in:nav,owner:owner,appeared:appeared,leaving:false)
        driver.pump()
    }
    func choose(_ target:String) {value=NavigationPath([target]);driver.request(value);driver.pump()}
    @discardableResult func mount(_ id:String) -> UIViewController {
        let page=UIViewController();pages.append(page);nav.viewControllers=[root,page]
        driver.observeRoot(root,in:nav,owner:owner,appeared:false,leaving:true)
        driver.observeDestination(page,in:nav,owner:owner,target:id,epoch:driver.link.epoch,appeared:true,disappeared:false)
        driver.pump();return page
    }
    func home() {nav.viewControllers=[root];driver.observeRoot(root,in:nav,owner:owner,appeared:true,leaving:false);driver.pump()}
    func close(){driver.deactivate()}
}
@main struct SessionNavigationFixture {
    @MainActor static func until(_ label:String,_ test:()->Bool) async {
        let end=Date().addingTimeInterval(5)
        while Date()<end {if test(){return};try? await Task.sleep(nanoseconds:1_000_000)}
        fatalError(label)
    }
    @MainActor static func main() async {
        var assertions=0;var cases=0
        func check(_ value:Bool, line:UInt = #line){precondition(value,"navigation recovery failed at fixture line \(line)");assertions+=1}
        func pass(_ text:String){cases+=1;let message="PASS \(text)\n";FileHandle.standardError.write(Data(message.utf8))}
        UIApplication.shared.applicationState = .active
        var policy=SessionNavigationIntent();policy.request("A",now:10);let old=policy.pending!
        check(policy.accepts(old,target:"A",now:99));check(!policy.accepts(old,target:"A",now:101))
        policy.request("B",now:12);check(!policy.accepts(old,target:"A",now:13));policy.finish(old)
        check(policy.pending?.target=="B");let b=policy.pending!
        check(policy.claimRecovery(b));check(!policy.claimRecovery(b));policy.cancel();check(!policy.accepts(b,target:"B",now:14));pass("ticket identity, cancellation, TTL and single recovery")
        do {
            let h=NavigationHarness(appeared:false);h.choose("A");check(!h.driver.link.active)
            h.home();check(h.driver.link.active && h.driver.link.target=="A");h.close();pass("root visibility, not path empty, authorizes first push")
        }
        do {
            let h=NavigationHarness();h.choose("A");let epoch=h.driver.link.epoch;h.mount("A")
            check(h.driver.intent.pending==nil)
            for _ in 0..<30 {h.driver.mirror(h.value);h.driver.pump()}
            check(h.driver.link.epoch==epoch && h.nav.pops==0 && h.driver.link.active)
            h.close();pass("normal open and repeated list redraw keep the mounted page")
        }
        // Reproduce both observed windows: path empty, old page still mounted,
        // new target requested before the old page's disappearance completed.
        for target in ["8D5D952B","58C63DB0"] {
            let h=NavigationHarness();h.choose("D01B8ECC");h.mount("D01B8ECC")
            let epoch=h.driver.link.epoch;let transition=FixtureTransition();h.nav.transitionCoordinator=transition
            h.value=NavigationPath();h.choose(target)
            check(h.driver.link.epoch==epoch && h.nav.pops==0)
            h.nav.viewControllers=[h.root];h.nav.transitionCoordinator=nil;transition.complete(cancelled:false)
            await until("known incident did not recover"){h.driver.link.target==target && h.driver.link.epoch>epoch}
            check(h.nav.pops==0);h.mount(target);check(h.driver.intent.pending==nil)
            h.close();pass("recorded return/open interleaving: \(target)")
        }
        do {
            let h=NavigationHarness();h.choose("A");h.mount("A");let t=FixtureTransition();h.nav.transitionCoordinator=t
            h.driver.linkDidDeactivate(epoch:h.driver.link.epoch);h.value=NavigationPath()
            h.choose("B");h.choose("C");let ticket=h.driver.intent.pending!
            check(t.completions.count==1 && h.nav.pops==0)
            h.nav.viewControllers=[h.root];h.nav.transitionCoordinator=nil;t.complete(cancelled:false)
            await until("latest tap lost"){h.driver.link.target=="C" && h.driver.link.serial==ticket.serial}
            check(h.driver.link.target != "B");h.close();pass("last explicit selection wins during one return")
        }
        do {
            let h=NavigationHarness();h.choose("A");let page=h.mount("A");let epoch=h.driver.link.epoch
            let t=FixtureTransition();h.nav.transitionCoordinator=t;h.driver.linkDidDeactivate(epoch:epoch);h.driver.pump()
            h.nav.transitionCoordinator=nil;t.complete(cancelled:true)
            await until("cancelled back did not restore A"){h.value.last?.base as? String == "A" && h.driver.link.active}
            check(h.nav.topViewController === page && h.nav.pops==0 && h.driver.link.epoch==epoch)
            h.close();pass("cancelled interactive back restores original page without a new push")
        }
        do {
            let h=NavigationHarness();h.choose("A");h.mount("A");let t=FixtureTransition();h.nav.transitionCoordinator=t
            h.choose("B");let before=h.driver.link.epoch
            h.nav.transitionCoordinator=nil;t.complete(cancelled:true)
            h.driver.pump() // coordinator nil, but deferred cancellation is still owned by watch()
            check(h.nav.pops==0 && h.driver.link.epoch==before)
            await until("cancelled opening not consumed"){h.driver.intent.pending==nil}
            h.driver.resume();h.driver.mirror(h.value);h.driver.pump()
            check(h.nav.pops==0 && h.driver.link.epoch==before)
            h.close();pass("cancelled watched request cannot be revived by foreground or redraw")
        }
        do {
            let h=NavigationHarness();h.choose("A");h.mount("A");let t=FixtureTransition();h.nav.transitionCoordinator=t
            h.choose("B");h.choose("C");h.nav.transitionCoordinator=nil;t.complete(cancelled:true)
            await until("newer request was cancelled by older transition"){h.nav.pops==1}
            h.home();check(h.driver.link.target=="C" && h.driver.link.active)
            h.close();pass("cancellation of old transition cannot cancel a newer explicit target")
        }
        do {
            let h=NavigationHarness();h.choose("A");let ticket=h.driver.intent.pending!;let first=h.driver.link.epoch
            h.driver.checkMount(ticket);h.driver.pump()
            check(h.driver.link.epoch>first && h.driver.intent.pending?.recovered==true)
            let recovered=h.driver.link.epoch;h.driver.checkMount(ticket);h.driver.pump()
            check(h.driver.intent.pending==nil && h.driver.blockedTarget=="A" && !h.driver.link.active)
            h.driver.resume();h.driver.mirror(h.value);h.driver.pump();check(h.driver.link.epoch==recovered)
            h.choose("B");check(h.driver.link.target=="B" && h.driver.link.epoch>recovered)
            h.driver.linkDidDeactivate(epoch:first);check(h.value.last?.base as? String == "B")
            h.close();pass("failed mount resets hidden-link identity once; stale callbacks cannot clear new target")
        }
        do {
            let h=NavigationHarness();h.choose("A");h.mount("A");h.choose("B")
            check(h.nav.pops==1 && !h.driver.link.active)
            let epoch=h.driver.link.epoch;h.driver.pump();check(h.driver.link.epoch==epoch)
            h.home();check(h.driver.link.target=="B" && h.driver.link.epoch>epoch)
            h.close();pass("session replacement waits for root didAppear after actual pop")
        }
        do {
            let h=NavigationHarness();h.choose("A");let epoch=h.driver.link.epoch
            h.nav.viewControllers=[h.root,UIViewController()];h.driver.pump()
            check(h.nav.pops==0 && h.driver.link.epoch==epoch)
            h.close();pass("new page top before didAppear is not immediately popped")
        }
        do {
            let h=NavigationHarness();UIApplication.shared.applicationState = .background;h.choose("draft:new")
            let ticket=h.driver.intent.pending!;h.driver.checkMount(ticket);check(!h.driver.link.active)
            UIApplication.shared.applicationState = .inactive;h.driver.resume();h.driver.pump()
            check(h.driver.link.target=="draft:new" && h.driver.link.active)
            h.close();UIApplication.shared.applicationState = .active;pass("background never pushes; inactive foreground transition still allowed")
        }
        do {
            let h=NavigationHarness();h.nav.presentedViewController=UIViewController();h.choose("remote:device:session")
            h.driver.checkMount(h.driver.intent.pending!);check(!h.driver.link.active && h.nav.pops==0)
            h.nav.presentedViewController=nil;h.home();check(h.driver.link.target=="remote:device:session")
            h.close();pass("presented settings/modal not popped over by pending session")
        }
        do {
            let h=NavigationHarness();h.choose("A");let stale=h.driver.intent.pending!;let owner=h.owner
            h.driver.requestHome();h.value=NavigationPath();h.driver.mirror(h.value);h.driver.pump()
            h.driver.checkMount(stale);check(!h.driver.link.active && h.driver.intent.pending==nil)
            h.close();h.driver.observeRoot(h.root,in:h.nav,owner:owner,appeared:true,leaving:false)
            h.driver.pump();check(h.driver.navigation==nil && !h.driver.link.active)
            pass("explicit home cancels old pending intent; detached owner cannot reconnect")
        }
        do {
            let h=NavigationHarness();h.choose("A");let oldOwner=h.owner;h.close();h.owner=UUID()
            h.driver.bind(Binding(get:{h.value},set:{h.value=$0}),owner:h.owner){h.rootReceipts+=1}
            h.driver.observeRoot(h.root,in:h.nav,owner:h.owner,appeared:true,leaving:false);h.choose("B")
            h.driver.detachedRoot(h.root,owner:oldOwner)
            check(h.driver.ownerID==h.owner && h.driver.link.target=="B")
            h.driver.path=nil // avoid retaining the synthetic harness via binding closures
            h.close();pass("old root teardown cannot cancel replacement container")
        }
        do {
            let h=NavigationHarness();UIApplication.shared.applicationState = .background
            h.value=NavigationPath(["expired"])
            h.driver.intent.request("expired",now:Date().timeIntervalSince1970-91)
            UIApplication.shared.applicationState = .active;h.driver.pump();h.driver.resume();h.driver.pump()
            check(!h.driver.link.active && h.driver.intent.pending==nil && h.driver.blockedTarget=="expired")
            h.close();pass("expired pending notification cannot be reopened by foreground")
        }
        do {
            let h=NavigationHarness();h.choose("A");h.mount("A")
            let t=FixtureTransition();t.accept=false;h.nav.transitionCoordinator=t;h.choose("B")
            let epoch=h.driver.link.epoch;h.driver.pump();check(h.nav.pops==0 && h.driver.link.epoch==epoch)
            h.nav.transitionCoordinator=nil;h.home()
            check(h.driver.link.target=="B" && h.driver.link.epoch>epoch)
            h.close();pass("no completion registration: lifecycle signal recovers without timed push")
        }
        do {
            let h=NavigationHarness();h.choose("A");h.mount("A");let initial=h.rootReceipts
            h.value=NavigationPath();h.driver.requestHome();h.driver.pump()
            check(h.rootReceipts==initial && !h.driver.isAtRoot)
            h.home();check(h.rootReceipts==initial+1 && h.driver.isAtRoot)
            h.close();pass("quick-action root receipt follows actual root appearance, not pop intent")
        }
        do {
            let h=NavigationHarness();h.choose("A");let page=h.mount("A")
            let epoch=h.driver.link.epoch;h.driver.linkDidDeactivate(epoch:epoch)
            h.driver.observeDestination(page,in:h.nav,owner:h.owner,target:"A",epoch:epoch,appeared:true,disappeared:false)
            h.driver.pump();check(h.value.isEmpty && !h.driver.link.active)
            h.driver.observeDestination(page,in:h.nav,owner:h.owner,target:"A",epoch:epoch,appeared:true,disappeared:false,appearanceEvent:true)
            h.driver.pump();check(h.value.last?.base as? String == "A" && h.driver.link.active)
            h.close();pass("ordinary redraw is not a cancelled-back signal; real didAppear can restore")
        }
        print("SESSION_NAVIGATION_NATIVE_PASS cases=\(cases) assertions=\(assertions) real_driver=true UIKit=mock device=false")
    }
}
