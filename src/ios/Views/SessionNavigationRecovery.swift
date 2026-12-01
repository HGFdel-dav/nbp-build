import SwiftUI
import UIKit

// BEGIN SESSION_NAVIGATION_INTENT
/// One explicit latest request. Neither a callback nor a retry owns a new
/// navigation intent. Old/cancelled callbacks cannot spend a newer ticket.
struct SessionNavigationIntent {
    struct Ticket: Equatable {
        let serial: UInt64
        let target: String
        let expiresAt: TimeInterval
        var recovered = false
    }
    private(set) var serial: UInt64 = 0
    private(set) var pending: Ticket?
    mutating func request(_ target: String, now: TimeInterval) {
        serial &+= 1
        pending = Ticket(serial: serial, target: target, expiresAt: now + 90)
    }
    mutating func cancel() { serial &+= 1; pending = nil }
    func accepts(_ ticket: Ticket, target: String?, now: TimeInterval) -> Bool {
        pending?.serial == ticket.serial && pending?.target == ticket.target &&
            target == ticket.target && now <= ticket.expiresAt
    }
    mutating func finish(_ ticket: Ticket) {
        guard pending?.serial == ticket.serial else { return }
        pending = nil
    }
    mutating func claimRecovery(_ ticket: Ticket) -> Bool {
        guard pending?.serial == ticket.serial, pending?.recovered == false else { return false }
        pending?.recovered = true
        return true
    }
}
// END SESSION_NAVIGATION_INTENT

// BEGIN SESSION_NAVIGATION_DRIVER
/// Used ONLY by ContentView's compact session stack. Never becomes a global
/// UINavigationController delegate and never changes the settings/iPad stacks.
@MainActor final class SessionNavigationDriver: ObservableObject {
    struct Link: Equatable {
        var epoch: UInt64 = 0
        var serial: UInt64 = 0
        var target: String?
        var active = false
    }
    @Published private(set) var link = Link()
    private var intent = SessionNavigationIntent()
    private var path: Binding<NavigationPath>?
    private weak var navigation: UINavigationController?
    private weak var rootController: UIViewController?
    private weak var destinationController: UIViewController?
    private var mountedTarget: String?
    private var hasShownDestination = false
    private var watchingTransition: ObjectIdentifier?
    private var watchdog: Task<Void, Never>?
    private var pumpScheduled = false
    private var resetting = false
    private var requestedRoot = false
    private var systemPop = false
    private var rootReported = false
    private var rootAppearanceReady = false
    private var cancelledPop = false
    private var ownerID: UUID?
    private var blockedTarget: String?
    private var lastObservedTarget: String?
    private var didReachRoot: (@MainActor () -> Void)?
    private let logger = AppLogger(category: "SessionNavigation")

    var isAtRoot: Bool {
        guard let navigation, let root = rootController else { return false }
        return rootAppearanceReady && navigation.topViewController === root && navigation.transitionCoordinator == nil
            && root.viewIfLoaded?.window != nil
    }
    private var presentationBlocksOpening: Bool {
        guard let nav = navigation else { return true }
        if nav.topViewController?.presentedViewController != nil { return true }
        var owner: UIViewController? = nav
        while let value = owner {
            if value.presentedViewController != nil { return true }
            owner = value.parent
        }
        return false
    }
    private func setLinkActive(_ active: Bool) {
        if link.active != active { link.active = active }
    }
    private var boundTarget: String? { path?.wrappedValue.last?.base as? String }

    func bind(_ path: Binding<NavigationPath>, owner: UUID, didReachRoot: @escaping @MainActor () -> Void) {
        if ownerID != owner {
            deactivate()
            ownerID = owner
            link = Link(epoch: link.epoch &+ 1)
        }
        self.path = path; self.didReachRoot = didReachRoot
        mirror(path.wrappedValue)
    }
    func deactivate() {
        intent.cancel(); watchdog?.cancel(); watchdog = nil
        watchingTransition = nil; ownerID = nil; path = nil; didReachRoot = nil
        navigation = nil; rootController = nil; destinationController = nil
        mountedTarget = nil; hasShownDestination = false
        rootReported = false; rootAppearanceReady = false
        requestedRoot = false; systemPop = false; cancelledPop = false
        resetting = false; lastObservedTarget = nil; blockedTarget = nil
        setLinkActive(false)
    }
    func mirror(_ value: NavigationPath) {
        guard path?.wrappedValue == value else { return } // delayed SwiftUI onChange
        let target = value.last?.base as? String
        guard target != lastObservedTarget else { schedulePump(); return }
        lastObservedTarget = target
        if value.isEmpty, systemPop { schedulePump(); return }
        request(value, userInitiated: false)
    }
    func request(_ value: NavigationPath, userInitiated: Bool = true) {
        if let path, path.wrappedValue != value { return }
        guard let target = value.last?.base as? String, !target.isEmpty else {
            requestHome()
            return
        }
        lastObservedTarget = target
        if userInitiated { blockedTarget = nil }
        guard blockedTarget != target else { return }
        if userInitiated || intent.pending?.target != target {
            intent.request(target, now: Date().timeIntervalSince1970)
            if let ticket = intent.pending { armWatchdog(ticket) }
            logger.info("request ticket=\(intent.serial) id=\(target.prefix(8))")
        }
        requestedRoot = false
        schedulePump()
    }
    func requestHome() {
        intent.cancel(); watchdog?.cancel(); watchdog = nil
        requestedRoot = true; systemPop = false; cancelledPop = false
        blockedTarget = nil; lastObservedTarget = nil
        schedulePump()
    }
    func resume() {
        // A foreground return can expose a missing page even without a new tap.
        if intent.pending == nil, let target = boundTarget, blockedTarget != target,
           !(mountedTarget == target && navigation?.topViewController === destinationController) {
            intent.request(target, now: Date().timeIntervalSince1970)
            if let ticket = intent.pending { armWatchdog(ticket) }
        }
        schedulePump()
    }
    func linkDidDeactivate(epoch: UInt64) {
        guard link.epoch == epoch else { return } // old hidden-link callback
        let newerIntent = (intent.pending?.serial ?? 0) > link.serial
        setLinkActive(false)
        if resetting || newerIntent { schedulePump(); return }
        intent.cancel(); watchdog?.cancel(); watchdog = nil
        systemPop = true; requestedRoot = false; cancelledPop = false
        blockedTarget = link.target
        // A user pop clears only the request represented by THIS link.
        if boundTarget == link.target {
            lastObservedTarget = nil
            writePath(NavigationPath())
        }
        schedulePump()
    }
    private func writePath(_ value: NavigationPath) {
        guard let path, path.wrappedValue != value else { return }
        var tx = Transaction(); tx.disablesAnimations = true
        withTransaction(tx) { path.wrappedValue = value }
    }
    private func schedulePump() {
        guard !pumpScheduled else { return }
        pumpScheduled = true
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.pumpScheduled = false
            self.pump()
        }
    }
    private func watch(_ coordinator: UIViewControllerTransitionCoordinator) {
        let key = ObjectIdentifier(coordinator as AnyObject)
        guard watchingTransition != key else { return }
        watchingTransition = key
        let watchedSerial = intent.pending?.serial
        let watchedOwner = ownerID
        let watchedNavigationID = navigation.map { ObjectIdentifier($0) }
        let accepted = coordinator.animate(alongsideTransition: nil) { [weak self] context in
            // Never publish SwiftUI state inside UIKit's transition callback.
            let cancelled = context.isCancelled
            DispatchQueue.main.async { [weak self] in
                guard let self, self.watchingTransition == key,
                      self.ownerID == watchedOwner, let watchedNavigation = self.navigation,
                      ObjectIdentifier(watchedNavigation) == watchedNavigationID else { return }
                self.watchingTransition = nil
                self.rootAppearanceReady = watchedNavigation.topViewController === self.rootController
                self.logger.info("transition_end cancelled=\(cancelled)")
                if cancelled, self.intent.pending?.serial == watchedSerial {
                    self.blockedTarget = self.intent.pending?.target ?? self.blockedTarget
                    self.intent.cancel(); self.watchdog?.cancel(); self.watchdog = nil
                    self.resetting = false
                }
                self.cancelledPop = cancelled
                self.reconcileCancelledPop()
                if let pending = self.intent.pending { self.armWatchdog(pending) }
                self.schedulePump()
            }
        }
        if !accepted {
            watchingTransition = nil
            // No timed push: root/destination lifecycle or the single watchdog
            // may re-inspect this controller. Never spin on a finishing transition.
        }
    }
    private func reconcileCancelledPop() {
        guard cancelledPop, intent.pending == nil, !requestedRoot,
              let nav = navigation, let destination = destinationController,
              nav.topViewController === destination, let target = mountedTarget,
              nav.transitionCoordinator == nil else { return }
        systemPop = false; cancelledPop = false; setLinkActive(true)
        lastObservedTarget = target
        writePath(NavigationPath([target]))
    }
    private func armWatchdog(_ ticket: SessionNavigationIntent.Ticket) {
        watchdog?.cancel()
        watchdog = Task { @MainActor [weak self] in
            do { try await Task.sleep(nanoseconds: 1_200_000_000) }
            catch { return }
            guard !Task.isCancelled else { return }
            self?.checkMount(ticket)
        }
    }
    private func checkMount(_ ticket: SessionNavigationIntent.Ticket) {
        guard intent.accepts(ticket, target: boundTarget, now: Date().timeIntervalSince1970) else { return }
        guard UIApplication.shared.applicationState != .background else { return }
        if let nav = navigation, let transition = nav.transitionCoordinator { watch(transition); return }
        // UIKit may clear transitionCoordinator before our deferred completion
        // has applied cancellation. The callback owns that interval too.
        guard watchingTransition == nil else { return }
        if mountedTarget == ticket.target, navigation?.topViewController === destinationController {
            intent.finish(ticket); return
        }
        guard !presentationBlocksOpening else { return }
        guard intent.claimRecovery(ticket) else {
            logger.warning("mount_failed ticket=\(ticket.serial) retry_budget=0")
            blockedTarget = ticket.target
            intent.finish(ticket)
            resetting = true; setLinkActive(false)
            return
        }
        logger.warning("recover ticket=\(ticket.serial) id=\(ticket.target.prefix(8))")
        resetting = true
        setLinkActive(false) // destination value remains captured while popping
        schedulePump()
    }
    private func pump() {
        guard let nav = navigation, let root = rootController,
              nav.viewControllers.contains(where: { $0 === root }) else { return }
        if let transition = nav.transitionCoordinator { watch(transition); return }
        // A queued completion is still part of the watched transition even if
        // UIKit has already set its coordinator property to nil. Never pop or
        // push before the cancellation/owner/serial receipt is consumed.
        guard watchingTransition == nil else { return }
        guard !presentationBlocksOpening else { return }
        if intent.pending == nil {
            if requestedRoot {
                resetting = true; setLinkActive(false)
                if nav.topViewController !== root {
                    rootAppearanceReady = false
                    nav.popToViewController(root, animated: false)
                }
                if isAtRoot { reachedRoot() }
            } else {
                reconcileCancelledPop()
                if isAtRoot { reachedRoot() }
            }
            return
        }
        guard let ticket = intent.pending else { return }
        guard intent.accepts(ticket, target: boundTarget, now: Date().timeIntervalSince1970) else {
            logger.info("discard_expired_or_changed ticket=\(ticket.serial)")
            blockedTarget = ticket.target
            intent.finish(ticket); return
        }
        guard UIApplication.shared.applicationState != .background,
              nav.viewIfLoaded?.window != nil else { return }
        if !resetting, mountedTarget == ticket.target,
           nav.topViewController === destinationController, link.active {
            intent.finish(ticket); watchdog?.cancel(); watchdog = nil
            return
        }
        if nav.topViewController !== root {
            // A newly pushed controller may be top before its didAppear probe
            // runs, especially with animations disabled. Do not pop it back off.
            // Only a newer explicit request or the bounded recovery may replace it.
            if !resetting, link.active, link.serial == ticket.serial { return }
            // Explicit session replacement, or a verified idle failed mount.
            // Pop only this owned stack, never an active interactive transition.
            resetting = true; setLinkActive(false); rootReported = false
            rootAppearanceReady = false
            nav.popToViewController(root, animated: false)
            // viewDidAppear supplies the authoritative root signal.
            return
        }
        guard isAtRoot else { return }
        reachedRoot()
        guard let current = intent.pending,
              intent.accepts(current, target: boundTarget, now: Date().timeIntervalSince1970) else { return }
        if link.active, !resetting {
            // An initial push may not yet have rendered. Do not reset it on
            // every body update: only the ticket-bound watchdog can spend a retry.
            return
        }
        // A NEW hidden link identity, not a nonempty -> nonempty path assignment.
        // The List/NavigationView and their search/scroll state keep their identity.
        let epoch = link.epoch &+ 1
        link = Link(epoch: epoch, serial: current.serial, target: current.target, active: true)
        resetting = false; requestedRoot = false; systemPop = false; rootReported = false
        mountedTarget = nil; destinationController = nil; hasShownDestination = false
        logger.info("push ticket=\(current.serial) epoch=\(epoch) id=\(current.target.prefix(8))")
        armWatchdog(current)
    }
    private func reachedRoot() {
        guard isAtRoot else { return }
        if hasShownDestination {
            // UIKit really returned home, even if SwiftUI's old link still
            // reports active. This is the 16:57/17:03 stale-link failure shape.
            setLinkActive(false)
            resetting = true
        }
        mountedTarget = nil; destinationController = nil
        requestedRoot = false; systemPop = false; cancelledPop = false
        if !rootReported {
            rootReported = true
            logger.info("root_ready epoch=\(link.epoch)")
            if boundTarget == nil { didReachRoot?() }
        }
    }
    func observeRoot(_ controller: UIViewController, in nav: UINavigationController,
                     owner: UUID, appeared: Bool, leaving: Bool) {
        guard ownerID == owner, nav.viewControllers.contains(where: { $0 === controller }) else { return }
        if navigation !== nav || rootController !== controller {
            navigation = nav; rootController = controller
            destinationController = nil; mountedTarget = nil
            watchingTransition = nil; rootReported = false; rootAppearanceReady = false
            setLinkActive(false)
            resetting = true
        }
        if leaving { rootAppearanceReady = false; rootReported = false }
        if appeared, nav.topViewController === controller {
            rootAppearanceReady = true
            if isAtRoot { reachedRoot() }
        }
        schedulePump()
    }
    func observeDestination(_ controller: UIViewController, in nav: UINavigationController,
                            owner: UUID, target: String, epoch: UInt64, appeared: Bool, disappeared: Bool,
                            appearanceEvent: Bool = false) {
        guard ownerID == owner, navigation === nav, link.epoch == epoch,
              link.target == target else { return }
        destinationController = controller
        if appeared, nav.topViewController === controller {
            rootAppearanceReady = false; rootReported = false
            mountedTarget = target; hasShownDestination = true
            logger.info("mounted epoch=\(epoch) id=\(target.prefix(8))")
            // didAppear of the outgoing page after an interactive pop is a
            // second authoritative cancellation signal (not a guessed delay).
            if systemPop, appearanceEvent { cancelledPop = true; reconcileCancelledPop() }
        } else if disappeared, mountedTarget == target {
            mountedTarget = nil
        }
        schedulePump()
    }
    func detachedRoot(_ controller: UIViewController?, owner: UUID) {
        guard ownerID == owner, let controller, rootController === controller else { return }
        // Dismantling this owned probe means its container is gone; do not let
        // old transition blocks retain a live route into a replacement stack.
        deactivate()
    }
}
// END SESSION_NAVIGATION_DRIVER

// BEGIN SESSION_NAVIGATION_BRIDGE
/// Intentionally separate from the global NavigationStack shim. Settings,
/// provider pages, iPad and all non-session navigation keep their old code.
@MainActor struct CompactSessionNavigationStack<Root: View>: View {
    @Binding private var path: NavigationPath
    @ObservedObject private var driver: SessionNavigationDriver
    @State private var ownerID = UUID()
    private let root: Root
    private let didReachRoot: @MainActor () -> Void
    init(path: Binding<NavigationPath>, driver: SessionNavigationDriver,
         didReachRoot: @escaping @MainActor () -> Void, @ViewBuilder root: () -> Root) {
        self._path = path; self.driver = driver
        self.didReachRoot = didReachRoot; self.root = root()
    }
    var body: some View {
        let captured = driver.link
        NavigationView {
            root
                .background(
                    NavigationLink(isActive: Binding(
                        get: { driver.link.epoch == captured.epoch && driver.link.active },
                        set: { active in if !active { driver.linkDidDeactivate(epoch: captured.epoch) } }
                    ), destination: {
                        // As in SwipeEditLink, content is a captured value and
                        // cannot disappear merely because the external path cleared.
                        if let target = captured.target {
                            NavigationPathDestinationView(AnyHashable(target))
                                .id(target)
                                .background(SessionNavigationProbe(driver: driver, ownerID: ownerID, target: target, epoch: captured.epoch))
                        }
                    }, label: { EmptyView() })
                    .id(captured.epoch)
                    .opacity(0).frame(width: 0, height: 0)
                    .allowsHitTesting(false).accessibilityHidden(true)
                )
                .background(SessionNavigationProbe(driver: driver, ownerID: ownerID, target: nil, epoch: 0))
        }
        .navigationViewStyle(StackNavigationViewStyle())
        .onAppear { driver.bind($path, owner: ownerID, didReachRoot: didReachRoot) }
        .onChange(of: path) { value in driver.mirror(value) }
    }
}

@MainActor private struct SessionNavigationProbe: UIViewControllerRepresentable {
    let driver: SessionNavigationDriver
    let ownerID: UUID
    let target: String?
    let epoch: UInt64
    func makeUIViewController(context: Context) -> Probe {
        Probe(driver: driver, ownerID: ownerID, target: target, epoch: epoch)
    }
    func updateUIViewController(_ vc: Probe, context: Context) { vc.schedule() }
    static func dismantleUIViewController(_ vc: Probe, coordinator: ()) { vc.detach() }

    final class Probe: UIViewController {
        private weak var driver: SessionNavigationDriver?
        private let ownerID: UUID
        private let target: String?
        private let epoch: UInt64
        private weak var owner: UIViewController?
        private weak var ownerNavigation: UINavigationController?
        private var scheduled = false
        private var didAppear = false
        private var retired = false
        init(driver: SessionNavigationDriver, ownerID: UUID, target: String?, epoch: UInt64) {
            self.driver = driver; self.ownerID = ownerID; self.target = target; self.epoch = epoch
            super.init(nibName: nil, bundle: nil)
        }
        required init?(coder: NSCoder) { fatalError("init(coder:) unavailable") }
        override func loadView() {
            let v = UIView(); v.backgroundColor = .clear
            v.isUserInteractionEnabled = false; v.isAccessibilityElement = false
            view = v
        }
        override func viewWillAppear(_ animated: Bool) { super.viewWillAppear(animated); schedule() }
        override func viewDidAppear(_ animated: Bool) {
            super.viewDidAppear(animated); didAppear = true; report(appeared: true, appearanceEvent: true)
        }
        override func viewWillDisappear(_ animated: Bool) {
            super.viewWillDisappear(animated); didAppear = false; report(leaving: true)
        }
        override func viewDidDisappear(_ animated: Bool) {
            super.viewDidDisappear(animated); didAppear = false; report(leaving: true, disappeared: true)
        }
        func schedule() {
            guard !scheduled, !retired else { return }; scheduled = true
            DispatchQueue.main.async { [weak self] in
                guard let self, !self.retired else { return }; self.scheduled = false
                self.report(appeared: self.didAppear)
            }
        }
        private func report(appeared: Bool = false, leaving: Bool = false, disappeared: Bool = false,
                            appearanceEvent: Bool = false) {
            guard !retired else { return }
            // Resolve our OWN navigation ancestry, never the app's key window.
            var candidate: UIViewController? = self
            while let vc = candidate {
                if let nav = vc.navigationController, nav.viewControllers.contains(where: { $0 === vc }) {
                    owner = vc; ownerNavigation = nav
                    deliver(vc, nav: nav, appeared: appeared, leaving: leaving, disappeared: disappeared,
                            appearanceEvent: appearanceEvent)
                    return
                }
                candidate = vc.parent
            }
            // didDisappear may arrive after UIKit removes the owner from its stack.
            if disappeared, let vc = owner, let nav = ownerNavigation {
                deliver(vc, nav: nav, appeared: false, leaving: true, disappeared: true)
            }
        }
        private func deliver(_ vc: UIViewController, nav: UINavigationController,
                             appeared: Bool, leaving: Bool, disappeared: Bool, appearanceEvent: Bool = false) {
            let target = self.target, epoch = self.epoch, ownerID = self.ownerID
            DispatchQueue.main.async { [weak self, weak nav, weak vc] in
                guard let self, !self.retired, let driver = self.driver, let nav, let vc else { return }
                if let target {
                    driver.observeDestination(vc, in: nav, owner: ownerID, target: target, epoch: epoch,
                                              appeared: appeared, disappeared: disappeared, appearanceEvent: appearanceEvent)
                } else {
                    driver.observeRoot(vc, in: nav, owner: ownerID, appeared: appeared, leaving: leaving)
                }
            }
        }
        func detach() {
            retired = true
            guard target == nil else { return }
            let owner = self.owner, ownerID = self.ownerID
            DispatchQueue.main.async { [weak driver, weak owner] in driver?.detachedRoot(owner, owner: ownerID) }
        }
    }
}
// END SESSION_NAVIGATION_BRIDGE
