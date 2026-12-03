import Foundation
import Dispatch

func check(_ value: Bool, _ message: String) {
    if !value { FileHandle.standardError.write(Data(("FAIL: " + message + "\n").utf8)); exit(1) }
}
final class Locked<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Value
    init(_ value: Value) { self.value = value }
    func with<T>(_ body: (inout Value) -> T) -> T {
        lock.lock(); defer { lock.unlock() }; return body(&value)
    }
}
final class ManualQueue: @unchecked Sendable {
    private let work = Locked<[@Sendable () -> Void]>([])
    var count: Int { work.with { $0.count } }
    func enqueue(_ block: @escaping @Sendable () -> Void) { work.with { $0.append(block) } }
    func one() {
        let block = work.with { $0.isEmpty ? nil : $0.removeFirst() }
        check(block != nil, "expected scheduled work")
        block?()
    }
    func drain() {
        for _ in 0..<8 { if count == 0 { return }; one() }
        check(count == 0, "unbounded notification/retry loop")
    }
}
struct AttemptState {
    var calls = 0
    var generated = 0
    var complete = false
    var fail = false
    var selected = "maid"
    var received = [String]()
    var diagnostics = [Int]()
}
let fixture = Locked(AttemptState())
// Explicit Foundation fixtures: these are NOT the real renderer or transaction.
// The full production coordinator, including shared's attempt body, is included
// between this file and main.swift by the test runner without rewriting it.
enum MiniSightAssetCatalog {
    static let io = DispatchQueue(label: "fixture.asset-io")
    static let didChange = Notification.Name("fixture.resources.changed")
    static let metadataURL = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
        .appendingPathComponent("action-startup-test-" + UUID().uuidString + ".json")
}
final class MiniSightAssetOperation {}
enum FixtureError: Error { case failed }
enum MSWebsiteModel {
    static func upgradeCurrentActionsIfNeeded(operation: MiniSightAssetOperation) throws -> Bool {
        let result = fixture.with { s -> Int in
            s.calls += 1; s.received.append(s.selected)
            if s.fail { return -1 }
            if s.complete { return 0 }
            s.complete = true; s.generated += 1; return 1
        }
        if result < 0 { throw FixtureError.failed }
        if result == 1 {
            NotificationCenter.default.post(name: MiniSightAssetCatalog.didChange, object: nil)
        }
        return result == 1
    }
}
func MSDiagEvent(_ feature: String, _ stage: String, _ result: String, _ fields: [String: Any]) {
    if let code = fields["code"] as? Int { fixture.with { $0.diagnostics.append(code) } }
}
