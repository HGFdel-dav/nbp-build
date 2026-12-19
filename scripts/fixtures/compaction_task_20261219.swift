import Foundation
struct FixtureLogger: Sendable { func info(_ text: String) {} }
let logger = FixtureLogger()
/* RESERVATION_TYPE */
@MainActor final class CompactionTaskProbe {
    enum CompactOrigin { case slashCommand }
    enum Outcome { case success, skipped, cancelled }
    var compactTask: Task<Void, Never>?
    var compactReservationToken: UUID?
    var compactOperationToken: UUID?
    var compactOrigin: CompactOrigin?
    var sessionId: String? = "session"
    var isCompacting = false, isProcessing = false
    var entered = 0, retries = 0
    func recordOutcome(_ outcome: Outcome) -> Outcome { outcome }
    func retry() {
/* RETRY_GUARD */
        retries += 1
    }
/* START_TASK */
    func operationProbe(validity: (() -> Bool)? = nil) async -> Outcome {
/* OPERATION_OWNERSHIP */
        entered += 1
        await Task.yield()
        guard !Task.isCancelled else { return .cancelled }
        return .success
    }
    func cancelPending() {
        compactTask?.cancel()
        if compactOperationToken == nil {
            compactTask = nil; compactReservationToken = nil; compactOrigin = nil; isCompacting = false
        }
    }
}
@main struct CompactionTaskTests {
    @MainActor static func main() async {
        do {
            let h = CompactionTaskProbe()
            let task = h.startCompactTask(origin: .slashCommand) { _ = await h.operationProbe() }
            precondition(h.isCompacting && h.compactTask != nil && h.entered == 0)
            h.retry(); precondition(h.retries == 0)
            let duplicate = h.startCompactTask(origin: .slashCommand) { preconditionFailure("duplicate body") }
            await duplicate.value; await task.value
            precondition(h.entered == 1 && !h.isCompacting && h.compactTask == nil && h.compactOperationToken == nil)
            h.retry(); precondition(h.retries == 1)
        }
        do {
            let h = CompactionTaskProbe()
            let task = h.startCompactTask(origin: .slashCommand) { _ = await h.operationProbe() }
            h.cancelPending(); await task.value
            precondition(h.entered == 0 && !h.isCompacting && h.compactTask == nil)
        }
        do {
            let h = CompactionTaskProbe()
            let task = h.startCompactTask(origin: .slashCommand) { }
            await task.value
            precondition(!h.isCompacting && h.compactTask == nil, "early no-op body cannot wedge")
        }
        do {
            let h = CompactionTaskProbe()
            let task = h.startCompactTask(origin: .slashCommand) { _ = await h.operationProbe() }
            h.sessionId = "replacement"; await task.value
            precondition(h.entered == 0 && !h.isCompacting, "changed session cancels scheduled start")
        }
        do {
            let h = CompactionTaskProbe()
            let old = h.startCompactTask(origin: .slashCommand) { _ = await h.operationProbe() }
            h.cancelPending()
            let fresh = h.startCompactTask(origin: .slashCommand) { _ = await h.operationProbe() }
            await old.value; await fresh.value
            precondition(h.entered == 1 && !h.isCompacting, "old cleanup cannot steal new slot")
        }
        do {
            let h = CompactionTaskProbe(); h.sessionId = nil
            let task = h.startCompactTask(origin: .slashCommand) { _ = await h.operationProbe() }
            await task.value
            precondition(h.entered == 0 && !h.isCompacting && h.compactTask == nil, "nil session unwinds every owner")
        }
        print("COMPACTION_TASK_20261219_PASS cases=6")
    }
}
