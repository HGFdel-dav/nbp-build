import Foundation

// Compiled in GeckoView itself, where the real runtime delegate is available.
// Does not create another runtime or another UIKit main loop.
extension GeckoRuntime {
    public static func minisInstallChildReceiver(dataConnection: NSXPCConnection,
                                                  process: GeckoProcessExtension,
                                                  installed: @escaping (Bool) -> Void,
                                                  ended: @escaping (MGBStatus) -> Void) {
        MGBInstallGeckoChildReceiver(dataConnection, process, runtime, installed, ended)
    }
}
