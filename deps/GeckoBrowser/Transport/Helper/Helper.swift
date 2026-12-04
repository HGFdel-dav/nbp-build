import Foundation
import GeckoView
import Darwin

@objc(MGBGeckoHelperMain)
final class MGBGeckoHelperMain: NSObject, NSExtensionRequestHandling, GeckoProcessExtension, MGBContentIsolationPolicyProviding {
    private var context: MGBChildContext?
    func beginRequest(with context: NSExtensionContext) {
        guard let bound = context as? MGBChildContext, self.context == nil else {
            context.cancelRequest(withError: NSError(domain: "Minis.Gecko", code: 3,
                userInfo: [NSLocalizedDescriptionKey: "Unexpected or duplicate web process context"]))
            return
        }
        // 1 = explicitly selected legacy extension policy; not restricted-v1 success.
        guard MGBSelectedContentIsolationPolicy() == 1 else {
            context.cancelRequest(withError: NSError(domain: "Minis.Gecko", code: 4,
                userInfo: [NSLocalizedDescriptionKey: "Helper isolation configuration or signature differs from the reviewed policy"]))
            return
        }
        self.context = bound
        bound.startReceiver { data, installed, ended in
            // This is the REAL Gecko/XUL receiver, not the Foundation test receiver.
            GeckoRuntime.minisInstallChildReceiver(dataConnection: data, process: self,
                installed: installed, ended: ended)
        }
    }
    func contentIsolationPolicy(version: Int) -> Int {
        // Return the exact selected model. This does not claim a new sandbox was
        // applied, or that runtime access boundaries have already been verified.
        guard version == 1, context != nil else { return 0 }
        return MGBSelectedContentIsolationPolicy()
    }
    func lockdownSandbox(_ revision: String) {
        // New ContentChild uses the result-bearing method. A stale engine still
        // using the original void ABI must not silently continue after no-op.
        preconditionFailure("Incompatible Gecko sandbox contract: legacy void callback")
    }
}
