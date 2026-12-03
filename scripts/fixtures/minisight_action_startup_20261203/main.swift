import Foundation
import Dispatch

let changes = MiniSightAssetCatalog.didChange
// Start with no notification: even an invisible plugin-mode host must schedule.
do {
    let queue = ManualQueue(), center = NotificationCenter(), calls = Locked(0)
    let coordinator = MiniSightActionUpgradeCoordinator(center: center,
        schedule: { queue.enqueue($0) }, attempt: { calls.with { $0 += 1 } })
    coordinator.start()
    check(queue.count == 1 && calls.with { $0 } == 0, "startup queues; never synchronous I/O")
    for _ in 0..<40 { coordinator.start(); center.post(name: MiniSightAssetCatalog.didChange, object: nil) }
    check(queue.count == 1, "duplicate startup/notifications coalesce before execution")
    queue.one()
    check(calls.with { $0 } == 1 && queue.count == 0, "one initial attempt")
    center.post(name: Notification.Name("unrelated.settings"), object: nil)
    check(queue.count == 0, "settings must not trigger generation")
    center.post(name: MiniSightAssetCatalog.didChange, object: nil); queue.drain()
    check(calls.with { $0 } == 2, "new resource event after idle triggers fresh attempt")
}
// A synchronous resource event during work must not deadlock or recurse.
do {
    let queue = ManualQueue(), center = NotificationCenter(), calls = Locked(0)
    let coordinator = MiniSightActionUpgradeCoordinator(center: center,
        schedule: { queue.enqueue($0) }, attempt: {
            let n = calls.with { $0 += 1; return $0 }
            if n == 1 { for _ in 0..<40 { center.post(name: MiniSightAssetCatalog.didChange, object: nil) } }
        })
    coordinator.start(); queue.one()
    check(calls.with { $0 } == 1 && queue.count == 1, "during-run events defer and coalesce")
    queue.one()
    check(calls.with { $0 } == 2 && queue.count == 0, "no recursive or unconditional retry")
}
// Request after a user catalog edit must read the new selection, not capture old ID.
do {
    let queue = ManualQueue(), center = NotificationCenter()
    let selection = Locked("maid"), seen = Locked<[String]>([])
    let coordinator = MiniSightActionUpgradeCoordinator(center: center,
        schedule: { queue.enqueue($0) }, attempt: { seen.with { $0.append(selection.with { $0 }) } })
    coordinator.start()
    selection.with { $0 = "cape" }; center.post(name: MiniSightAssetCatalog.didChange, object: nil)
    queue.drain()
    check(seen.with { $0 } == ["cape"], "current selection resolved at execution")
}
// A later pass must yield to an already queued user catalog edit.
do {
    let queue = ManualQueue(), center = NotificationCenter()
    let selection = Locked("maid"), seen = Locked<[String]>([])
    let coordinator = MiniSightActionUpgradeCoordinator(center: center,
        schedule: { queue.enqueue($0) }, attempt: {
            let count = seen.with { $0.append(selection.with { $0 }); return $0.count }
            if count == 1 {
                queue.enqueue {
                    selection.with { $0 = "sailor" }
                    center.post(name: MiniSightAssetCatalog.didChange, object: nil)
                }
                center.post(name: MiniSightAssetCatalog.didChange, object: nil)
            }
        })
    coordinator.start(); queue.one()
    check(queue.count == 2, "user edit stays ahead of deferred retry")
    queue.one(); queue.one()
    check(seen.with { $0 } == ["maid", "sailor"] && queue.count == 0,
          "follow-up never jumps ahead of the pending selection edit")
}
// Cross-thread notification burst still has one scheduled pass, no lost wake-up.
do {
    let queue = ManualQueue(), center = NotificationCenter(), calls = Locked(0)
    let coordinator = MiniSightActionUpgradeCoordinator(center: center,
        schedule: { queue.enqueue($0) }, attempt: { calls.with { $0 += 1 } })
    DispatchQueue.concurrentPerform(iterations: 64) { _ in coordinator.start(); center.post(name: MiniSightAssetCatalog.didChange, object: nil) }
    check(queue.count == 1, "concurrent start burst is single flight")
    queue.drain(); check(calls.with { $0 } == 1, "concurrent burst one attempt")
}
// Whole shared production attempt: missing metadata never creates defaults;
// failure stays idle; a later genuine change can recover; own success note is
// only a no-op completion check, not a second generation.
let metadata = MiniSightAssetCatalog.metadataURL
defer { try? FileManager.default.removeItem(at: metadata) }
func flush() { for _ in 0..<4 { MiniSightAssetCatalog.io.sync {} } }
MiniSightActionUpgradeCoordinator.shared.start(); flush()
check(!FileManager.default.fileExists(atPath: metadata.path), "no default metadata created")
check(fixture.with { $0.calls } == 0, "absent selection bypasses generator")
check(fixture.with { $0.diagnostics } == [8600, 8602], "absent selection diagnostic")
try Data("{}".utf8).write(to: metadata)
fixture.with { $0.fail = true }
NotificationCenter.default.post(name: changes, object: nil); flush()
check(fixture.with { $0.calls } == 1, "one failed attempt; no retry loop")
check(fixture.with { $0.diagnostics.last } == 8603, "failed attempt reported")
MiniSightActionUpgradeCoordinator.shared.start(); flush()
check(fixture.with { $0.calls } == 1, "repeat start does not retry failure")
fixture.with { $0.fail = false; $0.selected = "cape" }
NotificationCenter.default.post(name: changes, object: nil); flush()
check(fixture.with { $0.generated } == 1, "recovery one successful generation")
check(fixture.with { $0.calls } == 3, "self notification checks completion exactly once")
check(fixture.with { $0.received } == ["maid", "cape", "cape"], "recovery reads current identity")
check(fixture.with { $0.diagnostics.suffix(4) } == [8600, 8601, 8600, 8602], "success followed only by verified skip")
NotificationCenter.default.post(name: changes, object: nil); flush()
check(fixture.with { $0.generated } == 1, "complete pack cannot regenerate")
print("PASS real production coordinator: startup/coalescing/reentry/concurrency/selection/failure/recovery/self-notification; generator and file transaction are declared stubs")
