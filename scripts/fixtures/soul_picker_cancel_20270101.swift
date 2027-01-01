// Offline doubles only. The Python runner inserts the three production types below.
import Foundation

// Millisecond deadlines, FIFO on ties. Even async() needs an explicit clock tick.
struct Deadline {
    let ms: Int
    static func now() -> Deadline { Deadline(ms: DispatchQueue.main.time) }
    static func + (lhs: Deadline, rhs: Double) -> Deadline {
        Deadline(ms: lhs.ms + Int((1000 * rhs).rounded()))
    }
}
final class DispatchQueue {
    static var main = DispatchQueue()
    private(set) var time = 0
    private var jobs: [(Int, () -> Void)] = []
    var next: Int? { jobs.first?.0 }
    func async(_ job: @escaping () -> Void) { asyncAfter(deadline: .now(), job) }
    func asyncAfter(deadline: Deadline, _ job: @escaping () -> Void) {
        let i = jobs.firstIndex { $0.0 > deadline.ms } ?? jobs.count
        jobs.insert((deadline.ms, job), at: i)
    }
    func to(_ end: Int) {
        precondition(time <= end)
        var steps = 0
        while let due = next, due <= end {
            steps += 1
            precondition(steps < 200, "unbounded retry")
            time = due
            let job = jobs.removeFirst().1
            job()
        }
        time = end
    }
}

protocol ObservableObject {}
@propertyWrapper struct Published<Value> { var wrappedValue: Value }
class UIViewController {
    enum Style { case pageSheet, coverVertical }
    struct Transition { var isAnimated: Bool }
    final class View { weak var window: UIWindow? }
    let view = View()
    var modalPresentationStyle: Style?, modalTransitionStyle: Style?
    var transitionCoordinator: Transition?
    var isBeingDismissed = false
    var presentedViewController: UIViewController?
    weak var presentingViewController: UIViewController?
    var mounts = true
    var presentations: [Int] = [], dismissals: [Bool] = []
    func present(_ vc: UIViewController, animated: Bool) {
        vc.presentations.append(DispatchQueue.main.time)
        presentedViewController = vc
        vc.presentingViewController = self
        vc.view.window = vc.mounts ? view.window : nil
    }
    func dismiss(animated: Bool) {
        dismissals.append(animated)
        presentingViewController?.presentedViewController = nil
        presentingViewController = nil
        view.window = nil
    }
}
final class UIAlertController: UIViewController {}
final class UIWindow {
    let isKeyWindow = true
    var rootViewController: UIViewController?
}
struct UIWindowScene { let windows: [UIWindow] }
final class UIApplication {
    static let shared = UIApplication()
    var connectedScenes: [Any] = []
}
final class UIImage {}
final class Provider {
    var readable = true
    var complete: ((Any?, Error?) -> Void)?
    func canLoadObject(ofClass: UIImage.Type) -> Bool { readable }
    func loadObject(ofClass: UIImage.Type, _ callback: @escaping (Any?, Error?) -> Void) {
        complete = callback
    }
}
struct PHPickerResult { let itemProvider: Provider }
protocol PHPickerViewControllerDelegate: AnyObject {
    func picker(_ picker: PHPickerViewController, didFinishPicking results: [PHPickerResult])
}
final class PHPickerViewController: UIViewController {
    weak var delegate: PHPickerViewControllerDelegate?
    func finish(_ provider: Provider? = nil) {
        delegate?.picker(self, didFinishPicking: provider.map { [PHPickerResult(itemProvider: $0)] } ?? [])
    }
}

// PRODUCTION_TYPES_HERE

private func request(_ owner: SoulIconPhotoPicker) -> PHPickerViewController {
    let picker = PHPickerViewController()
    picker.delegate = owner
    owner.beginPresenting(picker)
    UIKitPickerPresenter.present(picker) { [weak owner] in owner?.isActive(picker) == true }
    return picker
}

@main struct PickerTests {
    static func main() throws {
        var checks: [[String: Any]] = []
        func expect(_ name: String, _ ok: Bool) {
            checks.append(["name": name, "passed": ok, "kind": "manual-clock"])
        }
        let window = UIWindow()
        UIApplication.shared.connectedScenes = [UIWindowScene(windows: [window])]
        func start() -> (DispatchQueue, UIViewController, SoulIconPhotoPicker, PHPickerViewController) {
            precondition(DispatchQueue.main.next == nil, "unexamined pending job")
            DispatchQueue.main = DispatchQueue()
            let root = UIViewController(), owner = SoulIconPhotoPicker()
            window.rootViewController = root
            root.view.window = window
            return (DispatchQueue.main, root, owner, request(owner))
        }

        for ms in [-1, 279] {
            let (q, _, owner, p) = start()
            if ms >= 0 { q.to(ms) }
            expect("pending_at_\(ms)", q.next == (ms < 0 ? 0 : 280) && owner.isActive(p))
            owner.cancelIfNotPresented()
            q.to(max(0, ms))
            if ms < 0 { expect("no_settle_after_exit", q.next == nil) }
            q.to(5000)
            expect("exit_at_\(ms)", p.presentations.isEmpty && p.delegate == nil && !owner.isLoading)
        }
        for mode in ["busy", "occupied", "late_collision"] {
            let (q, root, owner, p) = start()
            let blocker = UIViewController()
            blocker.isBeingDismissed = true
            if mode == "late_collision" { q.to(279) }
            if mode == "busy" { root.isBeingDismissed = true }
            else { root.presentedViewController = blocker }
            let retry = mode == "late_collision" ? 400 : 120
            q.to(retry - 1)
            expect(mode + "_waiting", q.next == retry && p.presentations.isEmpty)
            owner.cancelIfNotPresented()
            root.isBeingDismissed = false
            root.presentedViewController = nil
            q.to(5000)
            expect(mode + "_cancel", p.presentations.isEmpty && !owner.isLoading)
        }
        for mode in ["invalidate", "leave", "recover", "limit"] {
            let (q, _, owner, p) = start()
            p.mounts = false
            q.to(729)
            expect(mode + "_precheck", p.presentations == [280] && p.dismissals.isEmpty && q.next == 730)
            if mode == "invalidate" {
                owner.cancelPending()
                q.to(5000)
                expect("stale_mount_check", p.dismissals.isEmpty && p.presentations == [280])
                continue
            }
            q.to(730)
            expect(mode + "_retry_due", p.dismissals == [false] && q.next == 930)
            if mode == "leave" { owner.cancelIfNotPresented() }
            p.mounts = mode != "limit"
            q.to(5000)
            switch mode {
            case "leave": expect("cancel_remount", p.presentations == [280] && p.delegate == nil)
            case "recover": expect("remounted", p.presentations == [280, 1210] && p.view.window === window)
            default: expect("three_retries", p.presentations == [280, 1210, 2140, 3070] && p.dismissals.count == 3)
            }
        }
        do {
            let (q, root, owner, old) = start()
            q.to(100)
            let p = request(owner)
            owner.picker(old, didFinishPicking: [])
            q.to(380)
            expect("superseded_picker", old.delegate == nil && old.presentations.isEmpty && owner.isActive(p))
            owner.cancelIfNotPresented()
            expect("covered_not_departed", p.presentingViewController === root && owner.isLoading && p.delegate === owner)
            let provider = Provider(), image = UIImage()
            var picked: [UIImage] = [], failures = 0
            owner.onPicked = { picked.append($0) }
            owner.onFailure = { failures += 1 }
            p.finish(provider)
            provider.complete?(image, nil)
            provider.complete?(nil, nil)
            expect("provider_queued", picked.isEmpty && owner.isLoading && !owner.isActive(p) && p.dismissals == [true])
            q.to(2000)
            expect("picked_once", picked.count == 1 && picked.first === image && failures == 0 && !owner.isLoading)
        }
        for mode in ["leave", "replace", "failure", "empty", "unsupported"] {
            let (q, _, owner, p) = start()
            var picks = 0, errors = 0
            owner.onPicked = { _ in picks += 1 }
            owner.onFailure = { errors += 1 }
            q.to(730)
            let provider = Provider()
            provider.readable = mode != "unsupported"
            p.finish(mode == "empty" ? nil : provider)
            expect(mode + "_load", p.dismissals == [true] && (provider.complete != nil) == (mode != "empty" && provider.readable))
            if mode == "failure" { provider.complete?(nil, nil) }
            provider.complete?(UIImage(), nil)
            if mode == "leave" { owner.cancelIfNotPresented() }
            let fresh = mode == "replace" ? request(owner) : nil
            provider.complete?(nil, nil)
            q.to(2000)
            expect(mode + "_delivery", picks == 0 && errors == (mode == "failure" ? 1 : 0) && owner.isLoading == (fresh != nil))
            if let fresh {
                expect("old_ticket_cannot_stop_new_load", owner.isActive(fresh) && fresh.presentations == [1010])
                fresh.finish(provider)
                provider.complete?(UIImage(), nil)
                q.to(2000)
                expect("new_ticket_accepted", picks == 1 && !owner.isLoading)
            }
        }
        precondition(DispatchQueue.main.next == nil)
        DispatchQueue.main = DispatchQueue()
        window.rootViewController = UIViewController()
        window.rootViewController?.view.window = window
        var transient: SoulIconPhotoPicker? = SoulIconPhotoPicker()
        let orphan = request(transient!)
        DispatchQueue.main.to(100)
        transient = nil
        DispatchQueue.main.to(280)
        expect("owner_expired", orphan.delegate == nil && orphan.presentations.isEmpty && DispatchQueue.main.next == nil)
        let regular = UIViewController()
        UIKitPickerPresenter.present(regular)
        DispatchQueue.main.to(1200)
        expect("ungated_default", regular.presentations == [560] && DispatchQueue.main.next == nil)
        let passed = checks.filter { $0["passed"] as? Bool == true }.count
        let result: [String: Any] = ["checks": checks, "total": checks.count, "passed": passed, "failed": checks.count - passed]
        let data = try JSONSerialization.data(withJSONObject: result, options: [.prettyPrinted, .sortedKeys])
        print(String(decoding: data, as: UTF8.self))
        if passed != checks.count { exit(1) }
    }
}
