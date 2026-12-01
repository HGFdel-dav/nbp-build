// Synthetic UIKit shell only. Production intent/driver are extracted unchanged;
// probes/NavigationView get a separate real UIKit typecheck, not host execution.
import Foundation
import Combine

@propertyWrapper struct Binding<Value> {
    let get: () -> Value
    let set: (Value) -> Void
    init(get: @escaping () -> Value, set: @escaping (Value) -> Void) { self.get=get; self.set=set }
    var wrappedValue: Value { get { get() } nonmutating set { set(newValue) } }
}
struct Transaction { var disablesAnimations=false }
func withTransaction(_ tx: Transaction, _ body: () -> Void) { body() }
struct AppLogger {
    let category: String
    func info(_ text: String) {}
    func warning(_ text: String) {}
}
@MainActor final class UIApplication {
    enum State { case active, inactive, background }
    static let shared=UIApplication()
    var applicationState=State.active
}
@MainActor final class UIView { var window: NSObject?=NSObject() }
@MainActor class UIViewController {
    var viewIfLoaded: UIView?=UIView()
    weak var parent: UIViewController?
    var presentedViewController: UIViewController?
    var transitionCoordinator: UIViewControllerTransitionCoordinator?
}
@MainActor class UINavigationController: UIViewController {
    var viewControllers: [UIViewController]=[]
    var topViewController: UIViewController? { viewControllers.last }
    var pops=0
    @discardableResult func popToViewController(_ root: UIViewController, animated: Bool) -> [UIViewController]? {
        precondition(transitionCoordinator == nil, "must not pop during a transition")
        precondition(!animated, "replacement pop is synchronous")
        guard let index=viewControllers.firstIndex(where:{$0 === root}) else { preconditionFailure("wrong navigation owner") }
        pops+=1; let removed=Array(viewControllers.dropFirst(index+1))
        viewControllers=Array(viewControllers.prefix(index+1));return removed
    }
}
@MainActor protocol UIViewControllerTransitionCoordinatorContext: AnyObject { var isCancelled: Bool { get } }
@MainActor protocol UIViewControllerTransitionCoordinator: AnyObject {
    func animate(alongsideTransition: ((UIViewControllerTransitionCoordinatorContext) -> Void)?,
                 completion: ((UIViewControllerTransitionCoordinatorContext) -> Void)?) -> Bool
}
@MainActor final class FixtureTransition: UIViewControllerTransitionCoordinator, UIViewControllerTransitionCoordinatorContext {
    var isCancelled=false
    var completions: [(UIViewControllerTransitionCoordinatorContext)->Void]=[]
    var accept=true
    func animate(alongsideTransition: ((UIViewControllerTransitionCoordinatorContext) -> Void)?,
                 completion: ((UIViewControllerTransitionCoordinatorContext) -> Void)?) -> Bool {
        guard accept else { return false }
        if let completion { completions.append(completion) };return true
    }
    func complete(cancelled: Bool) {
        isCancelled=cancelled;let pending=completions;completions=[]
        for complete in pending { complete(self) }
    }
}
