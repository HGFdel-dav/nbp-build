#if MINIS_GECKO_BROWSER
import Foundation
import UIKit
import SwiftUI
import GeckoView
import Darwin

/// Gecko initializes XPCOM first. Its patched parent nsAppShell invokes the
/// exported callback below instead of a second UIApplicationMain. The existing
/// SwiftUI App remains the sole owner of Minis' windows, scenes, iSH and data.
@main
@MainActor
enum MinisGeckoProcess {
    static func main() {
        do {
            let profile = try MinisGeckoBootstrap.prepare()
            let arguments = [CommandLine.arguments.first ?? "Minis", "-profile", profile.path, "-no-remote"]
            var argv = arguments.map { strdup($0) }
            guard argv.allSatisfy({ $0 != nil }) else { throw MinisGeckoBootstrap.Failure.arguments }
            argv.append(nil)
            defer { for p in argv { free(p) } }
            argv.withUnsafeMutableBufferPointer { buffer in
                GeckoRuntime.main(argc: Int32(arguments.count), argv: buffer.baseAddress!)
            }
            // A successful UIApplicationMain does not return. Never start a
            // second UI lifecycle or silently replace this engine with WK.
            fputs("Minis Gecko entry returned before the application loop.\n", stderr)
        } catch {
            fputs("Minis Gecko startup failed: isolated profile or engine embedding contract.\n", stderr)
        }
        exit(EXIT_FAILURE)
    }
}

@_cdecl("MinisGeckoUIKitMain")
@MainActor
public func MinisGeckoUIKitMain() -> Int32 {
    guard Thread.isMainThread, MinisGeckoPrepareLifecycle() else { return EXIT_FAILURE }
    MinisApp.main()
    return EXIT_FAILURE // UIKit's application loop should never return.
}

@MainActor
enum MinisGeckoBootstrap {
    enum Failure: Error { case home, path, environment, arguments }
    private static var childObserver: NSObjectProtocol?
    static let preferences: [String: Any] = [
        "javascript.options.baselinejit": false,
        "javascript.options.blinterp": false,
        "javascript.options.ion": false,
        "javascript.options.native_regexp": false,
        "javascript.options.wasm": false,
        "devtools.debugger.remote-enabled": false,
        "devtools.chrome.enabled": false,
    ]
    static func prepare() throws -> URL {
        let home = URL(fileURLWithPath: NSHomeDirectory(), isDirectory: true).resolvingSymlinksInPath()
        guard Bundle.main.bundleIdentifier == "com.openminis.app",
              UUID(uuidString: home.lastPathComponent) != nil,
              Array(home.pathComponents.dropLast().suffix(3)) == ["Containers", "Data", "Application"] else {
            throw Failure.home
        }
        let root = home.appendingPathComponent("Library/Application Support/MinisGecko", isDirectory: true)
        let cache = home.appendingPathComponent("Library/Caches/MinisGecko", isDirectory: true)
        let profile = root.appendingPathComponent("Profile", isDirectory: true)
        let fm = FileManager.default
        for p in [root, cache, profile] {
            guard p.resolvingSymlinksInPath().path.hasPrefix(home.path + "/") else { throw Failure.path }
            try fm.createDirectory(at: p, withIntermediateDirectories: true)
            try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: p.path)
        }
        let prefs = preferences.keys.sorted().map { "user_pref(\"\($0)\", false);" }.joined(separator: "\n") + "\n"
        let userJS = profile.appendingPathComponent("user.js")
        guard userJS.resolvingSymlinksInPath().path.hasPrefix(profile.path + "/") else { throw Failure.path }
        try prefs.write(to: userJS, atomically: true, encoding: .utf8)
        try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: userJS.path)
        for (name, value) in ["MOZ_APP_DATA": root.path, "MOZ_LOCAL_APP_DATA": cache.path,
                              "MOZ_NO_REMOTE": "1", "MINIS_GECKO_SWIFTUI_MAIN_V1": "1"] {
            guard setenv(name, value, 1) == 0 else { throw Failure.environment }
        }
        childObserver = NotificationCenter.default.addObserver(forName: Notification.Name("GeckoRuntime.ChildProcessDidStart"), object: nil, queue: .main) { notification in
            guard let pid = notification.userInfo?["pid"] as? NSNumber, pid.int32Value > 0,
                  notification.userInfo?["processType"] as? String == "tab" else { return }
            let version = ProcessInfo.processInfo.operatingSystemVersion
            let info = JITRuntimeInfo(hasTXMSupport: 0, deviceOSVersion: DeviceOSVersion(
                majorVersion: Int32(version.majorVersion), minorVersion: Int32(version.minorVersion),
                patchVersion: Int32(version.patchVersion)))
            ReportJITStatusForChild(pid.int32Value, false, info)
        }
        GeckoRuntime.setDefaultPrefs(preferences)
        return profile
    }
}
#endif
