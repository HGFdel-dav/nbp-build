// Expanded by test_mount_writability_20261219.py from the CURRENT product file.
// Scheduling, config guards, cancellation and scoped worker are never mirrored.
// Only OS scope / blocking IPC and unrelated app side effects are stubbed.
import Foundation

#if !MOUNT_FOUNDATION_PROBE
// The small URL substitute makes scope ownership observable without requiring
// actual bookmarks, FileProvider domains or access to any external folder.
struct URL: Equatable, Sendable {
    let path: String
    enum BookmarkOptions { case unused }
    init(fileURLWithPath path: String) { self.path = path }
    func startAccessingSecurityScopedResource() -> Bool { ProbeBoundary.shared.startScope(path) }
    func stopAccessingSecurityScopedResource() { ProbeBoundary.shared.stopScope(path) }
    func bookmarkData(options: [String], includingResourceValuesForKeys: [String]?, relativeTo: URL?) throws -> Data {
        Data((path + " refreshed").utf8)
    }
}

// All mutable state is accessed under the same condition lock. @unchecked
// Sendable exists ONLY in this test double, not in the production scheduler.
private final class ProbeBoundary: @unchecked Sendable {
    static let shared = ProbeBoundary()
    private let condition = NSCondition()
    private var calls: [String] = []
    private var active = 0
    private var peak = 0
    private var onMain = false
    private var missingScope = false
    private var balances: [String: Int] = [:]
    private var attempts = 0
    private var denied: Set<String> = []
    private var answers: [Int: Bool] = [:]
    private var releaseAll = false
    private var defaultAnswer = true

    struct State: Sendable {
        let calls: [String]
        let active: Int
        let peak: Int
        let onMain: Bool
        let missingScope: Bool
        let balances: [String: Int]
        let attempts: Int
    }
    func state() -> State {
        condition.lock(); defer { condition.unlock() }
        return State(calls: calls, active: active, peak: peak, onMain: onMain,
                     missingScope: missingScope, balances: balances, attempts: attempts)
    }
    func reset() {
        condition.lock(); defer { condition.unlock() }
        precondition(active == 0)
        calls = []; peak = 0; onMain = false; missingScope = false
        balances = [:]; attempts = 0; denied = []; answers = [:]
        releaseAll = false; defaultAnswer = true
    }
    func startScope(_ path: String) -> Bool {
        condition.lock(); defer { condition.unlock() }
        attempts += 1
        guard !denied.contains(path) else { return false }
        balances[path, default: 0] += 1
        return true
    }
    func stopScope(_ path: String) {
        condition.lock(); defer { condition.unlock() }
        balances[path, default: 0] -= 1
        precondition(balances[path, default: 0] >= 0, "scope stopped without a matching start")
    }
    func denyScope(_ path: String) {
        condition.lock(); defer { condition.unlock() }
        denied.insert(path)
    }
    func run(_ url: URL) -> Bool {
        condition.lock(); defer { condition.unlock() }
        let index = calls.count
        calls.append(url.path); active += 1; peak = max(peak, active)
        onMain = onMain || Thread.isMainThread
        missingScope = missingScope || balances[url.path, default: 0] < 1
        condition.broadcast()
        // Intentionally uninterruptible, just like synchronous provider IPC.
        while !releaseAll && answers[index] == nil { condition.wait() }
        let answer = answers.removeValue(forKey: index) ?? defaultAnswer
        active -= 1
        return answer
    }
    func release(_ index: Int, result: Bool) {
        condition.lock(); defer { condition.unlock() }
        answers[index] = result; condition.broadcast()
    }
    func releaseEverything(result: Bool = true) {
        condition.lock(); defer { condition.unlock() }
        defaultAnswer = result; releaseAll = true; condition.broadcast()
    }
}

// A one-shot test barrier suspends the task, never its executor thread. It
// deliberately stays parked after cancellation until the test releases it:
// the production scoped probe, not this barrier, must reject pre-cancellation.
private actor PrecancelProbeGate {
    private var entered = false
    private var released = false
    private var entryWaiter: CheckedContinuation<Void, Never>?
    private var releaseWaiter: CheckedContinuation<Void, Never>?

    func arriveAndWait() async {
        precondition(!entered, "pre-cancel gate entered twice")
        entered = true
        let observer = entryWaiter
        entryWaiter = nil
        observer?.resume()
        if released { return }
        await withCheckedContinuation { continuation in
            releaseWaiter = continuation
        }
    }

    func waitUntilEntered() async {
        if entered { return }
        precondition(entryWaiter == nil, "pre-cancel gate observed twice")
        await withCheckedContinuation { continuation in
            entryWaiter = continuation
        }
    }

    func release() {
        precondition(entered && !released, "pre-cancel gate released out of order")
        released = true
        let suspended = releaseWaiter
        releaseWaiter = nil
        suspended?.resume()
    }
}

#endif

private struct TestLog: Sendable {
    func info(_ message: String) {}
    func warning(_ message: String) {}
}
private let mountLog = TestLog()
private func AppLocalized(_ value: String) -> String { value }
@MainActor private enum AIChatViewModel {
    static func refreshMountedFolderSymlinks() {}
}
/* ACTUAL_ENTRY */
/* ACTUAL_ACTIVATION_STATE */
/* ACTUAL_TARGET */

#if !MOUNT_FOUNDATION_PROBE
@MainActor private final class MountedFoldersManager {
    private(set) var entries: [MountedFolderEntry]
    private var activeURLs: [UUID: URL] = [:]
    private var canonicalMountPaths: [UUID: String] = [:]
    private var activationStates: [UUID: MountActivationState] = [:]
    static let maxMountCount = 10
    private(set) var saves = 0
    private(set) var snapshots: [[UUID: Bool]] = []

    init(_ entries: [MountedFolderEntry]) {
        self.entries = entries
        for entry in entries {
            let url = URL(fileURLWithPath: "/synthetic/\(entry.name)")
            precondition(url.startAccessingSecurityScopedResource())
            activeURLs[entry.id] = url
        }
    }
    private func save() { saves += 1 }
    private func pushExternalMountSnapshot() {
        snapshots.append(Dictionary(uniqueKeysWithValues: entries.compactMap { entry in
            activeURLs[entry.id] == nil ? nil : (entry.id, !entry.effectiveWritable)
        }))
    }
    private func removeMountSymlink(name: String) {}
    private func cacheCanonicalPath(for id: UUID, url: URL) { canonicalMountPaths[id] = url.path }
    private func ensureContentsMaterialized(entry: MountedFolderEntry, url: URL, idPrefix: String) {}
    #if MOUNT_FOUNDATION_PROBE
/* ACTUAL_PROBE */
    #else
    nonisolated static func probeWritable(at url: URL) -> Bool { ProbeBoundary.shared.run(url) }
    #endif

/* ACTUAL_ADD_ERROR */
/* ACTUAL_NAME_AVAILABLE */
/* ACTUAL_SET_ALLOW_WRITE */
/* ACTUAL_REFRESH */
/* ACTUAL_RENAME */
/* ACTUAL_REMOVE */
/* ACTUAL_COMMIT_RESOLVED */

    var idle: Bool { writabilityRefreshTask == nil && pendingWritabilityRefreshes.isEmpty }
    var occupied: Bool { writabilityRefreshTask != nil }
    var pendingCount: Int { pendingWritabilityRefreshes.count }
    func changeURLForTest(id: UUID, path: String, stale: Bool = false) {
        let entry = entries.first { $0.id == id }!
        activeURLs[id]?.stopAccessingSecurityScopedResource()
        // Real activation commit includes the version invalidation hook.
        commitResolved(entry: entry, url: URL(fileURLWithPath: path), stale: stale)
    }
    func rawChangeForTest(id: UUID, field: String) {
        let index = entries.firstIndex { $0.id == id }!
        // Deliberately bypass invalidation to exercise the independent final
        // immutable-target comparison against future/new mutation paths.
        switch field {
        case "name": entries[index].name += "-changed"
        case "bookmark": entries[index].bookmark.append(1)
        case "intent": entries[index].userAllowWrite.toggle()
        case "url":
            activeURLs[id]?.stopAccessingSecurityScopedResource()
            let url = URL(fileURLWithPath: "/synthetic/raw-change")
            precondition(url.startAccessingSecurityScopedResource())
            activeURLs[id] = url
        default: preconditionFailure(field)
        }
    }
    nonisolated static func scopedProbeForTest(_ url: URL) -> Bool? {
        probeWritabilityWithScope(at: url)
    }
}

@main @MainActor private struct MountWritabilityTests {
    static let boundary = ProbeBoundary.shared
    static func entry(_ name: String, writable: Bool = true) -> MountedFolderEntry {
        MountedFolderEntry(id: UUID(), name: name, sourceDisplayName: name,
                           bookmark: Data(name.utf8), createdAt: Date(),
                           isWritable: writable, userAllowWrite: true)
    }
    static func pause(_ nanos: UInt64 = 30_000_000) async {
        try? await Task.sleep(nanoseconds: nanos)
    }
    static func wait(_ label: String, until predicate: @MainActor () -> Bool) async {
        let deadline = Date().addingTimeInterval(4)
        while Date() < deadline {
            if predicate() { return }
            await pause(2_000_000)
        }
        preconditionFailure("timed out: \(label)")
    }
    static func clean(_ manager: MountedFoldersManager) async {
        boundary.releaseEverything()
        await wait("cleanup", until: { manager.idle })
        for item in manager.entries { manager.remove(id: item.id) }
        precondition(boundary.state().balances.values.allSatisfy { $0 == 0 })
    }
    static func coalescingAndHeartbeat() async {
        boundary.reset()
        let a = entry("a"), b = entry("b"), c = entry("c")
        let manager = MountedFoldersManager([a, b, c])
        let before = Date()
        manager.refreshAllWritability()
        precondition(Date().timeIntervalSince(before) < 0.25, "foreground call blocked")
        await wait("first blocking IPC", until: { boundary.state().calls.count == 1 })
        var beats = 0
        for _ in 0..<8 {
            await pause(3_000_000); beats += 1
            manager.refreshAllWritability()
            manager.refreshWritability(id: a.id)
            precondition(manager.pendingCount <= 2)
        }
        precondition(beats == 8 && manager.occupied)
        precondition(boundary.state().calls.count == 1, "reentry started an overlapping IPC")
        precondition(manager.entries.allSatisfy { $0.isWritable }, "pending IPC changed permission")
        precondition(!boundary.state().onMain && !boundary.state().missingScope)
        boundary.release(0, result: false)
        await wait("second blocking IPC", until: { boundary.state().calls.count == 2 })
        // Reentry AFTER one mount finished must still join the same pass.
        for _ in 0..<50 { manager.refreshAllWritability() }
        precondition(manager.pendingCount == 1, "finished mount re-queued during the same pass")
        boundary.releaseEverything(result: false)
        await wait("all mounts refreshed", until: { manager.idle })
        let state = boundary.state()
        precondition(state.calls.count == 3 && Set(state.calls).count == 3)
        precondition(state.peak == 1 && state.active == 0)
        precondition(manager.entries.allSatisfy { !$0.isWritable })
        precondition(manager.snapshots.last?.values.allSatisfy { $0 } == true)
        let saves = manager.saves
        manager.refreshAllWritability()
        await wait("unchanged refresh", until: { manager.idle })
        precondition(manager.saves == saves, "unchanged results should not persist or rebind")
        await clean(manager)
        print("PASS MainActor heartbeat, reentry coalescing, one global IPC, unchanged result")
    }
    static func renameAndCancellationABA() async throws {
        boundary.reset()
        let a = entry("rename")
        let manager = MountedFoldersManager([a])
        manager.refreshWritability(id: a.id)
        await wait("rename probe", until: { boundary.state().calls.count == 1 })
        try manager.rename(id: a.id, to: "renamed")
        try manager.rename(id: a.id, to: "rename")
        for _ in 0..<50 { manager.refreshAllWritability() }
        await pause()
        precondition(manager.occupied && manager.pendingCount == 1)
        precondition(boundary.state().calls.count == 1, "cancel released slot before IPC returned")
        boundary.release(0, result: false)
        await wait("new revision probe", until: { boundary.state().calls.count == 2 })
        precondition(manager.entries[0].isWritable, "cancelled ABA result was applied")
        precondition(boundary.state().peak == 1)
        boundary.release(1, result: false)
        await wait("new result", until: { manager.idle })
        precondition(!manager.entries[0].isWritable && manager.entries[0].name == "rename")
        precondition(manager.saves == 3, "two renames plus only the current probe should save")
        await clean(manager)
        print("PASS cancel keeps slot occupied, rename ABA rejects late result, queue recovers")
    }
    static func deletionOwnsScope() async {
        boundary.reset()
        let a = entry("delete"), b = entry("next")
        let manager = MountedFoldersManager([a, b])
        manager.refreshWritability(id: a.id)
        await wait("delete probe", until: { boundary.state().calls.count == 1 })
        let path = "/synthetic/delete"
        precondition(boundary.state().balances[path] == 2, "manager + worker scopes expected")
        manager.remove(id: a.id)
        manager.refreshAllWritability()
        await pause()
        precondition(boundary.state().balances[path] == 1, "delete revoked the worker's own scope")
        precondition(boundary.state().calls.count == 1 && manager.occupied)
        boundary.release(0, result: false)
        await wait("remaining mount", until: { boundary.state().calls.count == 2 })
        precondition(boundary.state().balances[path] == 0)
        precondition(manager.entries.count == 1 && manager.entries[0].id == b.id)
        precondition(manager.saves == 1, "late deleted result should not save")
        boundary.release(1, result: false)
        await wait("after deletion", until: { manager.idle })
        precondition(!manager.entries[0].isWritable && boundary.state().peak == 1)
        await clean(manager)
        print("PASS deletion ignores late result, retains worker scope, drains next mount")
    }
    static func addressAndBookmarkChanges() async {
        for field in ["url", "bookmark"] {
            boundary.reset()
            let a = entry("address")
            let manager = MountedFoldersManager([a])
            manager.refreshAllWritability()
            await wait("address probe", until: { boundary.state().calls.count == 1 })
            if field == "url" {
                manager.changeURLForTest(id: a.id, path: "/synthetic/new-address")
            } else {
                // Same URL, refreshed bookmark: old config is still obsolete.
                manager.changeURLForTest(id: a.id, path: "/synthetic/address", stale: true)
            }
            let saves = manager.saves
            manager.refreshAllWritability()
            boundary.release(0, result: false)
            await wait("updated address probe", until: { boundary.state().calls.count == 2 })
            precondition(manager.entries[0].isWritable && manager.saves == saves)
            boundary.release(1, result: false)
            await wait("updated address result", until: { manager.idle })
            precondition(!manager.entries[0].isWritable && boundary.state().peak == 1)
            await clean(manager)
        }
        print("PASS real activation commit: address and bookmark changes reject obsolete result")
    }
    static func finalSnapshotGuards() async {
        for field in ["name", "bookmark", "intent", "url"] {
            boundary.reset()
            let a = entry("snapshot")
            let manager = MountedFoldersManager([a])
            manager.refreshAllWritability()
            await wait("snapshot probe", until: { boundary.state().calls.count == 1 })
            manager.rawChangeForTest(id: a.id, field: field)
            boundary.releaseEverything(result: false)
            await wait("stale snapshot rejected", until: { manager.idle })
            precondition(manager.entries[0].isWritable && manager.saves == 0, field)
            await clean(manager)
        }
        print("PASS final name/bookmark/intent/address comparison independently rejects stale snapshots")
    }
    static func permissionsAndEmptyMounts() async {
        boundary.reset()
        let empty = MountedFoldersManager([])
        empty.refreshAllWritability(); empty.refreshWritability(id: UUID())
        precondition(empty.idle && boundary.state().attempts == 0)
        let a = entry("intent", writable: false)
        let manager = MountedFoldersManager([a])
        manager.refreshAllWritability()
        await wait("intent probe", until: { boundary.state().calls.count == 1 })
        manager.setUserAllowWrite(id: a.id, to: false)
        boundary.release(0, result: true)
        await wait("cancelled intent result", until: { manager.idle })
        precondition(!manager.entries[0].isWritable && !manager.entries[0].userAllowWrite)
        manager.refreshAllWritability()
        await wait("new intent probe", until: { boundary.state().calls.count == 2 })
        boundary.release(1, result: true)
        await wait("source writable but user locked", until: { manager.idle })
        precondition(manager.entries[0].isWritable && !manager.entries[0].effectiveWritable)
        precondition(manager.snapshots.last?[a.id] == true, "OS probe bypassed user's soft lock")
        manager.setUserAllowWrite(id: a.id, to: true)
        precondition(manager.entries[0].effectiveWritable && manager.snapshots.last?[a.id] == false)
        await clean(manager)
        print("PASS empty/inactive mount, source permissions, user lock and snapshot mode")
    }
    static func queuedChangesAndCapacity() async throws {
        boundary.reset()
        let all = (0..<MountedFoldersManager.maxMountCount).map { entry("capacity-\($0)") }
        let manager = MountedFoldersManager(all)
        manager.refreshAllWritability()
        await wait("capacity first probe", until: { boundary.state().calls.count == 1 })
        // The first entry starts synchronously; all others are still queued.
        let changed = all[1], deleted = all[2]
        try manager.rename(id: changed.id, to: "queued-renamed")
        manager.remove(id: deleted.id)
        for _ in 0..<200 { manager.refreshAllWritability() }
        precondition(manager.pendingCount == all.count - 2)
        await pause()
        precondition(boundary.state().calls.count == 1)
        boundary.releaseEverything(result: false)
        await wait("capacity drain", until: { manager.idle })
        precondition(boundary.state().calls.count == all.count - 1)
        precondition(!boundary.state().calls.contains("/synthetic/\(deleted.name)"))
        precondition(manager.entries.first { $0.id == changed.id }?.name == "queued-renamed")
        precondition(manager.entries.allSatisfy { !$0.isWritable })
        precondition(boundary.state().peak == 1)
        await clean(manager)
        print("PASS ten-mount queue bound, 200 foreground reentries, queued rename/delete")
    }
    static func scopeFailureAndPrecancel() async {
        boundary.reset()
        let a = entry("scope-denied")
        let manager = MountedFoldersManager([a])
        boundary.denyScope("/synthetic/scope-denied")
        manager.refreshAllWritability()
        await wait("scope-denied pass", until: { manager.idle })
        precondition(boundary.state().calls.isEmpty)
        precondition(manager.entries[0].isWritable && manager.saves == 0,
                     "scope failure should be inconclusive, not force read-only")
        await clean(manager)
        boundary.reset()
        let gate = PrecancelProbeGate()
        let task = Task.detached { () -> Bool? in
            await gate.arriveAndWait()
            return MountedFoldersManager.scopedProbeForTest(URL(fileURLWithPath: "/pre-cancel"))
        }
        await gate.waitUntilEntered()
        task.cancel()
        await gate.release()
        let value = await task.value
        precondition(value == nil && boundary.state().attempts == 0 && boundary.state().calls.isEmpty)
        print("PASS failed scope preserves permission; pre-cancel never enters scope or IPC")
    }
    static func main() async throws {
        // A main-queue watchdog makes accidental MainActor blocking a bounded
        // test failure even before the Python runner's outer process timeout.
        DispatchQueue.global().asyncAfter(deadline: .now() + 25) {
            fatalError("native mount fixture exceeded watchdog budget")
        }
        await coalescingAndHeartbeat()
        try await renameAndCancellationABA()
        await deletionOwnsScope()
        await addressAndBookmarkChanges()
        await finalSnapshotGuards()
        await permissionsAndEmptyMounts()
        try await queuedChangesAndCapacity()
        await scopeFailureAndPrecancel()
        print("PASS native product mount scheduler + scoped worker")
    }
}
#endif

#if MOUNT_FOUNDATION_PROBE
@MainActor private enum FoundationProbe {
/* ACTUAL_FOUNDATION_PROBE */
}
@main private struct FoundationWritabilityTests {
    static func main() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("minis-probe-test-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let writable = await Task.detached { FoundationProbe.probeWritable(at: dir) }.value
        precondition(writable, "fresh temporary directory must be writable")
        let remaining = try FileManager.default.contentsOfDirectory(atPath: dir.path)
        precondition(remaining.isEmpty, "probe must clean up its own file")
        print("PASS native Foundation NSFileCoordinator probe + cleanup")
    }
}
#endif
