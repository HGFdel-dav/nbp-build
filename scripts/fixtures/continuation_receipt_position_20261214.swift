// Portable boundary DTOs + exact production methods/store; not UIKit or HTTP.
import Foundation
import CryptoKit
final class FixtureDefaults: UserDefaults, @unchecked Sendable {
    var failReadback = false
    override func data(forKey defaultName: String) -> Data? {
        failReadback ? nil : super.data(forKey: defaultName)
    }
}
@MainActor enum FixtureStorage {
    static let defaults = FixtureDefaults(suiteName: "ReceiptPosition." + UUID().uuidString)!
}
extension Notification.Name {
    static let messageListNeedsResnapshot = Notification.Name("messageListNeedsResnapshot")
}
enum CompactLifecycleTrace { /* PRODUCTION_FINGERPRINT */ }
/* PRODUCTION_TYPES */
enum Role { case user, assistant, compactDivider, systemInfo }
struct AgentMessage { var dbMessageId: String? }
struct RawMessage {
    let id: String; var sessionId: String = "synthetic"; let role: Role
    let sortOrder: Int; var isInternalBridge = false; var isToolResultOnly = false
}
struct CompactMarker {
    let id: String; var sessionId: String = "synthetic"; let summary: String
    var createdAt: Date = Date(timeIntervalSince1970: 1000); var compactedCount: Int = 5
}
final class AssistantBlock {
    enum Kind { case info, text, shellTool }
    let id = UUID(); let kind: Kind; var content: String; var toolUseId: String?
    var sourceSortOrder: Int?; var turnContinuation: TurnContinuationNotice?
    init(kind: Kind, content: String, toolUseId: String? = nil) {
        self.kind = kind; self.content = content; self.toolUseId = toolUseId
    }
}
final class ChatMessage {
    let id = UUID(); let role: Role; var error: String?; var blocks: [AssistantBlock] = []
    var sourceSortOrder: Int?; var lastSourceSortOrder: Int?
    var turnContinuationBlock: AssistantBlock?; var turnContinuationAfterBlockCount = 0
    init(_ role: Role, _ order: Int? = nil) {
        self.role = role; self.sourceSortOrder = order; self.lastSourceSortOrder = order
    }
    /* PRODUCTION_DISPLAY */
}
@MainActor final class AIChatViewModel {
    var sessionId: String? = "synthetic"; var messages: [ChatMessage] = []
    var canResume = true; var isProcessing = false; var isCompacting = false
    var learnedTurnRunToken = UUID(); var cachedLatestMarker: CompactMarker?
    var history: [AgentMessage] = []
    var pendingTurnContinuationAnchor: (session: String, run: UUID, receiptId: UUID, row: ChatMessage)?
    func effectiveAgentHistory() -> [AgentMessage] { history }
    /* PRODUCTION_METHODS */
}
@main struct Tests {
    @MainActor static func main() {
        var assertions = 0, cases = 0
        func check(_ value: Bool, _ label: String) { precondition(value, label); assertions += 1 }
        let scope = String(repeating: "a", count: 64)
        let marker = CompactMarker(id: "real-marker", summary: "Synthetic existing AI summary, read only")
        let goodSession = "summary-good", badSession = "summary-missing"
        func summarySeed(_ sid: String, hash: String) -> ProviderTurnContinuationReceipt {
            ProviderTurnContinuationReceipt(id: UUID(), sessionHash: CompactLifecycleTrace.fingerprint(sid),
                scope: scope, date: Date(timeIntervalSince1970: 1000), before: 10, after: 2,
                anchorMessageHash: CompactLifecycleTrace.fingerprint("anchor"), method: "summary", summaryMarkerHash: hash)
        }
        let seeds = [summarySeed(goodSession, hash: CompactLifecycleTrace.fingerprint(marker.id)),
                     summarySeed(badSession, hash: CompactLifecycleTrace.fingerprint("another-marker"))]
        FixtureStorage.defaults.set(try! JSONEncoder().encode(seeds), forKey: "provider.turn-limit.receipts.v1")
        let store = ProviderTurnContinuationReceipts.shared
        let raw = RawMessage(id: "anchor", role: .assistant, sortOrder: 7)
        let vm = AIChatViewModel(); let a = ChatMessage(.assistant, 7)
        let firstText = AssistantBlock(kind: .text, content: "real reply")
        firstText.sourceSortOrder = 7; a.blocks = [firstText]; vm.messages = [a]
        vm.history = [AgentMessage(dbMessageId: raw.id)]
        vm.recordTurnContinuation(scope: scope, before: 10, after: 2)
        vm.bindTurnContinuationAnchor(raw, snapshot: vm.pendingTurnContinuationAnchor)
        vm.restoreTurnContinuationReceipts(rawMessages: [raw])
        check(vm.messages.count == 1 && vm.messages.last === a, "assistant tail unchanged")
        check(a.blocks.count == 1 && a.turnContinuationBlock != nil, "one auxiliary receipt, no tool-index change")
        check(vm.canResume, "receipt is not task completion"); cases += 1
        let original = a.turnContinuationBlock!
        vm.restoreTurnContinuationReceipts()
        check(a.turnContinuationBlock === original && a.displayBlocks.count == 2, "restore idempotent"); cases += 1
        let u = ChatMessage(.user, 11); vm.messages = [a, u]
        vm.restoreTurnContinuationReceipts(rawMessages: [raw])
        check(vm.messages.last === u && vm.messages.count == 2, "user tail unchanged")
        check(a.turnContinuationBlock === original, "receipt stays at original assistant"); cases += 1
        vm.messages = [u]; vm.restoreTurnContinuationReceipts(rawMessages: [raw])
        check(vm.messages.count == 1 && u.blocks.isEmpty, "no fabricated assistant or system tail"); cases += 1
        u.turnContinuationBlock = nil; vm.messages = [a]
        vm.recordTurnContinuation(scope: scope, before: 11, after: 2)
        check(vm.messages.last === a && a.blocks.count == 1, "live metadata leaves real tail")
        check(a.turnContinuationBlock === original && original.content.contains("最近一次自动整理"), "updates same slot")
        check(store.records(for: "synthetic").count == 1, "one persisted record per chat"); cases += 1
        FixtureStorage.defaults.failReadback = true
        vm.recordTurnContinuation(scope: scope, before: 12, after: 2)
        check(a.turnContinuationBlock === original && a.blocks.count == 1, "failed save leaves tools")
        check(original.content.contains("记录保存失败"), "metadata failure truthful")
        check(vm.canResume, "failed save does not end task"); cases += 1
        FixtureStorage.defaults.failReadback = false
        let b = ChatMessage(.assistant, 12); b.error = "external error"
        let other = AssistantBlock(kind: .info, content: "ordinary info")
        let tool = AssistantBlock(kind: .shellTool, content: "real tool result", toolUseId: original.toolUseId)
        b.blocks = [other, tool]; vm.messages = [a, u, b]
        vm.restoreTurnContinuationReceipts()
        check(original.content.contains("记录保存失败"), "cached restore preserves unsaved result")
        for _ in 0..<7 { vm.recordTurnContinuation(scope: scope, before: 20, after: 3) }
        check(a.turnContinuationBlock === original && b.turnContinuationBlock == nil, "later success never rehomes")
        check(b.error == "external error" && vm.messages.last === b && vm.canResume, "external error and Retry retained")
        check(b.blocks[0] === other && b.blocks[1] === tool, "ordinary info and actual tool retained"); cases += 1
        let cold = AIChatViewModel(); let coldRow = ChatMessage(.assistant, 7)
        let ct = AssistantBlock(kind: .text, content: "real reply"); ct.sourceSortOrder = 7; coldRow.blocks = [ct]
        cold.messages = [coldRow, u, b]; cold.restoreTurnContinuationReceipts(rawMessages: [raw])
        cold.restoreTurnContinuationReceipts(rawMessages: [raw])
        check(coldRow.turnContinuationBlock?.content == original.content && b.turnContinuationBlock == nil, "cold reload original raw location")
        check(store.records(for: "synthetic").count == 1, "cold restore does not grow history"); cases += 1
        let migrated = AIChatViewModel(); let early = ChatMessage(.assistant, 7); let late = ChatMessage(.assistant, 12)
        let legacyId = "turn-continuation." + UUID().uuidString
        let keep = AssistantBlock(kind: .text, content: "keep", toolUseId: legacyId); keep.sourceSortOrder = 7
        early.blocks = [keep, AssistantBlock(kind: .info, content: "old", toolUseId: legacyId)]
        let external = AssistantBlock(kind: .info, content: "external error", toolUseId: "turn-continuation.error")
        late.blocks = [external, AssistantBlock(kind: .info, content: "old", toolUseId: legacyId)]; late.error = "external error"
        migrated.messages = [early, u, late]; migrated.isProcessing = true; migrated.restoreTurnContinuationReceipts(rawMessages: [raw])
        check(early.blocks.count == 2 && late.blocks.count == 2, "no cleanup while streaming")
        migrated.isProcessing = false; migrated.isCompacting = true; migrated.restoreTurnContinuationReceipts(rawMessages: [raw])
        check(early.blocks.count == 2 && late.blocks.count == 2, "no cleanup while compacting"); cases += 1
        migrated.isCompacting = false; migrated.restoreTurnContinuationReceipts(rawMessages: [raw])
        check(early.blocks.count == 1 && early.blocks[0] === keep, "non-info UUID tool/text preserved")
        check(late.blocks.count == 1 && late.blocks[0] === external && early.turnContinuationBlock != nil, "only old UUID successes migrate")
        check(late.error == "external error" && migrated.messages.last === late, "migration keeps failure and real tail"); cases += 1
        late.turnContinuationBlock = AssistantBlock(kind: .info, content: "duplicate", toolUseId: early.turnContinuationBlock!.toolUseId)
        migrated.restoreTurnContinuationReceipts(); migrated.restoreTurnContinuationReceipts()
        check(late.turnContinuationBlock == nil && early.turnContinuationBlock != nil, "duplicate latest slots migrate once")
        migrated.isProcessing = true; migrated.recordTurnContinuation(scope: scope, before: 22, after: 3)
        check(late.blocks.count == 1 && early.blocks.count == 1, "live update does not reorder streaming blocks"); cases += 1
        let none = AIChatViewModel(); none.sessionId = "no-record"; let empty = ChatMessage(.assistant); none.messages = [empty]
        none.restoreTurnContinuationReceipts()
        check(empty.turnContinuationBlock == nil && empty.blocks.isEmpty, "no history no receipt")
        check(none.messages.last === empty && none.canResume, "no history keeps state"); cases += 1
        precondition(cases == 12 && assertions == 28)
        print("RECEIPT_TAIL_NATIVE_PASS cases=12 assertions=28")
        // Added position/codec/summary/stale-owner cases use the actual methods.
        let latest = store.records(for: "synthetic").last!
        let lost = AIChatViewModel(); let oldPlace = ChatMessage(.assistant, 1); let newest = ChatMessage(.assistant, 99)
        lost.messages = [oldPlace, newest]; lost.restoreTurnContinuationReceipts(rawMessages: [RawMessage(id: "new", role: .assistant, sortOrder: 99)])
        check(oldPlace.turnContinuationBlock?.turnContinuation?.positionKnown == false, "lost anchor disclosed at top")
        check(newest.turnContinuationBlock == nil && lost.messages.last === newest, "lost anchor never attaches to latest")
        check(oldPlace.turnContinuationBlock!.content.contains("原历史位置无法恢复"), "position loss is visible"); cases += 1
        cold.messages = [coldRow, u]; cold.restoreTurnContinuationReceipts(rawMessages: [raw])
        check(cold.messages.last === u, "cold load user tail")
        check(coldRow.turnContinuationBlock != nil && u.turnContinuationBlock == nil, "user tail cannot receive anchored old receipt")
        check(cold.canResume, "cold user-tail Resume untouched"); cases += 1
        let merged = ChatMessage(.assistant, 7); merged.lastSourceSortOrder = 10
        let bt1 = AssistantBlock(kind: .text, content: "first"); bt1.sourceSortOrder = 7
        let bt2 = AssistantBlock(kind: .shellTool, content: "result"); bt2.sourceSortOrder = 8
        merged.blocks = [bt1, bt2]
        let secondRaw = RawMessage(id: "second", role: .assistant, sortOrder: 8)
        var resultRaw = RawMessage(id: "tool-result", role: .user, sortOrder: 9); resultRaw.isToolResultOnly = true
        let divider = ChatMessage(.compactDivider)
        let mergeVM = AIChatViewModel(); mergeVM.messages = [merged, divider, newest]
        mergeVM.restoreTurnContinuationReceipts(rawMessages: [raw, secondRaw, resultRaw])
        check(merged.turnContinuationAfterBlockCount == 1 && merged.displayBlocks[1] === merged.turnContinuationBlock, "raw range places receipt between blocks")
        check(merged.blocks.count == 2 && merged.blocks[1] === bt2, "stream/tool fixed index intact")
        check(newest.turnContinuationBlock == nil && mergeVM.messages[1] === divider, "compact divider is not moved"); cases += 1
        var toolReceipt = latest; toolReceipt.anchorMessageHash = CompactLifecycleTrace.fingerprint(resultRaw.id)
        let toolMapped = AIChatViewModel.restoredTurnContinuationAnchor(toolReceipt, from: [raw, secondRaw, resultRaw], in: [merged, divider])
        check(toolMapped.index == 0 && toolMapped.blockCount == 2, "hidden tool result resolves assistant range")
        check(resultRaw.isToolResultOnly && merged.blocks.count == 2, "no extra tool result row")
        check(toolMapped.reason == "merged", "actual inclusive range mapping used"); cases += 1
        let missing = AIChatViewModel.restoredTurnContinuationAnchor(latest, from: [secondRaw], in: [merged, newest])
        check(missing.index == nil, "missing raw hash does not use sort coincidence")
        check(missing.blockCount == nil, "missing anchor has no fabricated block index")
        check(missing.reason == "anchor_missing_or_ambiguous", "missing reason retained"); cases += 1
        let duplicate = RawMessage(id: "sort-collision", role: .assistant, sortOrder: 7)
        let collision = AIChatViewModel.restoredTurnContinuationAnchor(latest, from: [raw, duplicate], in: [merged])
        check(collision.index == nil, "ambiguous sort rejected")
        var bridge = raw; bridge.isInternalBridge = true
        check(AIChatViewModel.restoredTurnContinuationAnchor(latest, from: [bridge], in: [merged]).index == nil, "hidden bridge rejected")
        check(merged.turnContinuationBlock != nil && merged.blocks.count == 2, "resolver is read-only"); cases += 1
        var ranged = latest; ranged.rangeFirstMessageHash = CompactLifecycleTrace.fingerprint(raw.id); ranged.rangeLastMessageHash = CompactLifecycleTrace.fingerprint(resultRaw.id)
        check(AIChatViewModel.turnContinuationRangeDescription(ranged, from: [raw, secondRaw, resultRaw]).contains("#7–#9"), "raw coverage readable")
        check(AIChatViewModel.turnContinuationRangeDescription(ranged, from: [raw]).contains("锚点已缺失"), "lost range disclosed")
        check(AIChatViewModel.turnContinuationRangeDescription(ranged, from: [raw, secondRaw, resultRaw]).contains("含保留部分"), "request range not claimed as summary selection"); cases += 1
        let oldDefaults = UserDefaults(suiteName: "OldReceipts." + UUID().uuidString)!
        let oldSid = "old-schema"; let oldHash = CompactLifecycleTrace.fingerprint(oldSid)
        let old1 = ProviderTurnContinuationReceipt(id: UUID(), sessionHash: oldHash, scope: scope, date: Date(timeIntervalSince1970: 10), before: 10, after: 2)
        let old2 = ProviderTurnContinuationReceipt(id: UUID(), sessionHash: oldHash, scope: scope, date: Date(timeIntervalSince1970: 20), before: 12, after: 3)
        oldDefaults.set(try! JSONEncoder().encode([old1, old2]), forKey: "provider.turn-limit.receipts.v1")
        let oldStore = ProviderTurnContinuationReceipts(defaults: oldDefaults)
        check(oldStore.records(for: oldSid).count == 1 && oldStore.records(for: oldSid)[0].before == 12, "v1 keeps latest result once")
        check(oldStore.records(for: oldSid)[0].firstDate == old1.date && oldStore.records(for: oldSid)[0].anchorMessageHash == nil, "v1 does not invent position")
        check(oldStore.bindAnchor(session: oldSid, receiptId: old2.id, messageHash: CompactLifecycleTrace.fingerprint(raw.id)) == nil, "cold legacy cannot acquire latest anchor"); cases += 1
        let repack = original.turnContinuation!
        check(repack.receipt.method == "request_repack" && repack.summary == nil, "codec receipt is not AI summary")
        check(repack.details.contains("未生成AI摘要"), "no-summary explanation available")
        check(repack.details.contains("不是任务完成提示"), "historical receipt cannot imply task end"); cases += 1
        let sg = AIChatViewModel(); sg.sessionId = goodSession
        var sgMarker = marker; sgMarker.sessionId = goodSession; sg.cachedLatestMarker = sgMarker
        let sgRow = ChatMessage(.assistant, 7); sgRow.blocks = [bt1]; sg.messages = [sgRow, newest]
        var sgRaw = raw; sgRaw.sessionId = goodSession
        sg.restoreTurnContinuationReceipts(rawMessages: [sgRaw])
        check(sgRow.turnContinuationBlock?.turnContinuation?.summary == marker.summary, "matching original summary read-only reference")
        check(sgRow.turnContinuationBlock?.turnContinuation?.receipt.method == "summary", "real summary method truthful")
        check(sgRow.turnContinuationBlock!.turnContinuation!.details.contains("可查看原有摘要"), "real summary entry available"); cases += 1
        let sb = AIChatViewModel(); sb.sessionId = badSession; sb.cachedLatestMarker = marker
        let sbRow = ChatMessage(.assistant, 7); sbRow.blocks = [bt1]; sb.messages = [sbRow, newest]
        var sbRaw = raw; sbRaw.sessionId = badSession
        sb.restoreTurnContinuationReceipts(rawMessages: [sbRaw])
        check(sbRow.turnContinuationBlock?.turnContinuation?.summary == nil, "unrelated summary cannot be linked")
        check(sbRow.turnContinuationBlock!.turnContinuation!.details.contains("现已无法读取"), "lost summary disclosed")
        check(newest.turnContinuationBlock == nil, "summary mismatch does not alter tail"); cases += 1
        let stale = AIChatViewModel(); stale.sessionId = "stale-owner"
        let staleRow = ChatMessage(.assistant); stale.messages = [staleRow]
        stale.recordTurnContinuation(scope: scope, before: 10, after: 2)
        let firstHandle = stale.pendingTurnContinuationAnchor!
        stale.recordTurnContinuation(scope: scope, before: 11, after: 2)
        let newHandle = stale.pendingTurnContinuationAnchor!
        let staleRaw = RawMessage(id: "stale-raw", sessionId: "stale-owner", role: .assistant, sortOrder: 1)
        stale.bindTurnContinuationAnchor(staleRaw, snapshot: firstHandle)
        check(stale.pendingTurnContinuationAnchor?.receiptId == newHandle.receiptId, "old async snapshot cannot clear new handle")
        check(store.records(for: "stale-owner")[0].anchorMessageHash == nil, "old snapshot cannot pin new result")
        stale.learnedTurnRunToken = UUID(); stale.bindTurnContinuationAnchor(staleRaw, snapshot: newHandle)
        check(stale.pendingTurnContinuationAnchor?.receiptId == newHandle.receiptId, "changed run cannot clear handle"); cases += 1
        let future = AIChatViewModel(); future.sessionId = "future"
        let fr = ChatMessage(.assistant); let f1 = AssistantBlock(kind: .shellTool, content: "settled old tool"); f1.sourceSortOrder = 1
        fr.blocks = [f1]; future.messages = [fr]; future.recordTurnContinuation(scope: scope, before: 10, after: 2)
        let futureRaw = RawMessage(id: "future-raw", sessionId: "future", role: .assistant, sortOrder: 1)
        future.bindTurnContinuationAnchor(futureRaw, snapshot: future.pendingTurnContinuationAnchor)
        let fixed = fr.turnContinuationBlock!
        let f2 = AssistantBlock(kind: .shellTool, content: "new tool"); f2.sourceSortOrder = 2; fr.blocks.append(f2)
        check(fr.displayBlocks[1] === fixed && fr.blocks[1] === f2, "future tool append leaves visual anchor and real index")
        future.messages = [fr, newest]; for _ in 0..<10 { future.restoreTurnContinuationReceipts(rawMessages: [futureRaw]) }
        check(fr.turnContinuationBlock === fixed && newest.turnContinuationBlock == nil && future.messages.last === newest, "repeated open cannot move old success")
        for _ in 0..<3 { future.recordTurnContinuation(scope: scope, before: 15, after: 3) }
        check(store.records(for: "future").count == 1 && fr.turnContinuationBlock === fixed && fr.displayBlocks[1] === fixed, "success/finish/Retry representation stays fixed"); cases += 1
        precondition(cases == 25 && assertions >= 65)
        // Follow-up cases: no replacement of the original 12/28 checkpoint.
        var laterKnown = old2
        laterKnown.anchorMessageHash = CompactLifecycleTrace.fingerprint("later-anchor")
        laterKnown.anchorSortOrder = 19
        for values in [[old1, laterKnown], [laterKnown, old1]] {
            oldDefaults.set(try! JSONEncoder().encode(values), forKey: "provider.turn-limit.receipts.v1")
            let mixed = ProviderTurnContinuationReceipts(defaults: oldDefaults).records(for: oldSid)[0]
            check(mixed.id == old2.id && mixed.firstDate == old1.date, "unordered migration latest result/first date")
            check(mixed.anchorMessageHash == nil && mixed.anchorSortOrder == nil, "first unknown cannot borrow later anchor")
        }
        check(oldStore.records(for: oldSid)[0].anchorMessageHash == nil, "migration does not mutate earlier store"); cases += 1
        check(future.clearTurnContinuationReceipt(), "clear metadata persisted/read back")
        check(store.records(for: "future").isEmpty && future.pendingTurnContinuationAnchor == nil, "clear removes record and owner")
        check(store.records(for: "synthetic").count == 1, "clear is session scoped")
        let clearedRow = ChatMessage(.assistant); future.messages = [clearedRow]
        future.restoreTurnContinuationReceipts()
        check(clearedRow.turnContinuationBlock == nil && future.messages.last === clearedRow, "cleared chat cannot resurrect old receipt"); cases += 1
        let failedClear = AIChatViewModel(); failedClear.sessionId = "failed-clear"
        failedClear.messages = [ChatMessage(.assistant)]
        failedClear.recordTurnContinuation(scope: scope, before: 10, after: 2)
        FixtureStorage.defaults.failReadback = true
        check(!failedClear.clearTurnContinuationReceipt() && failedClear.pendingTurnContinuationAnchor == nil, "failed clear non-success still drops async owner")
        check(store.records(for: "failed-clear").count == 1, "failed readback not claimed as removal")
        FixtureStorage.defaults.failReadback = false
        check(failedClear.clearTurnContinuationReceipt() && store.records(for: "failed-clear").isEmpty, "clear retry succeeds"); cases += 1
        let failedBind = AIChatViewModel(); failedBind.sessionId = "failed-bind"
        let fbRow = ChatMessage(.assistant); failedBind.messages = [fbRow]
        failedBind.recordTurnContinuation(scope: scope, before: 10, after: 2)
        let fbRaw = RawMessage(id: "fb-raw", sessionId: "failed-bind", role: .assistant, sortOrder: 1)
        FixtureStorage.defaults.failReadback = true
        failedBind.bindTurnContinuationAnchor(fbRaw, snapshot: failedBind.pendingTurnContinuationAnchor)
        check(fbRow.turnContinuationBlock!.content.contains("记录保存失败") && store.records(for: "failed-bind")[0].anchorMessageHash == nil, "anchor readback failure disclosed")
        check(failedBind.pendingTurnContinuationAnchor != nil, "failed bind cannot clear retryable owner")
        FixtureStorage.defaults.failReadback = false
        failedBind.bindTurnContinuationAnchor(fbRaw, snapshot: failedBind.pendingTurnContinuationAnchor)
        check(failedBind.pendingTurnContinuationAnchor == nil && !fbRow.turnContinuationBlock!.content.contains("记录保存失败"), "successful bind readback clears failure"); cases += 1
        let summarySlot = sgRow.turnContinuationBlock!
        sg.cachedLatestMarker = nil; sg.restoreTurnContinuationReceipts(rawMessages: [sgRaw])
        check(sgRow.turnContinuationBlock === summarySlot && summarySlot.turnContinuation?.summary == nil, "cached same-id refresh cannot retain missing summary")
        check(summarySlot.turnContinuation!.details.contains("现已无法读取"), "missing cached summary explicitly disclosed")
        var sameSessionMarker = marker; sameSessionMarker.sessionId = goodSession
        sg.cachedLatestMarker = sameSessionMarker; sg.restoreTurnContinuationReceipts(rawMessages: [sgRaw])
        check(summarySlot.turnContinuation?.summary == marker.summary, "cached current marker readback refreshed")
        vm.recordTurnContinuation(scope: scope, before: 23, after: 3)
        cold.restoreTurnContinuationReceipts(rawMessages: [raw])
        check(coldRow.turnContinuationBlock!.turnContinuation!.rangeDescription.contains("#7–#7"), "cached live range metadata refreshed"); cases += 1
        let readOnly = AIChatViewModel(); readOnly.sessionId = goodSession; readOnly.cachedLatestMarker = sameSessionMarker
        check(readOnly.latestTurnContinuationSummary()?.summary == marker.summary, "latest historical summary uses real current marker")
        var wrongMarker = marker; wrongMarker.sessionId = "other-session"; readOnly.cachedLatestMarker = wrongMarker
        check(readOnly.latestTurnContinuationSummary() == nil, "cross-session summary is unavailable")
        readOnly.cachedLatestMarker = CompactMarker(id: "empty", sessionId: goodSession, summary: " \n ")
        check(readOnly.latestTurnContinuationSummary() == nil, "empty summary never becomes fake content")
        var wrongRaw = raw; wrongRaw.sessionId = "other-session"
        check(AIChatViewModel.turnContinuationRangeDescription(ranged, from: [wrongRaw]).contains("锚点已缺失"), "range cannot cross session"); cases += 1
        let moved = AIChatViewModel(); moved.sessionId = "old-session"
        let movedRow = ChatMessage(.assistant); movedRow.error = "real failure"; movedRow.blocks = [f1, f2]; moved.messages = [movedRow]
        moved.recordTurnContinuation(scope: scope, before: 10, after: 2)
        let movedOwner = moved.pendingTurnContinuationAnchor
        moved.sessionId = "new-session"
        moved.bindTurnContinuationAnchor(RawMessage(id: "wrong", sessionId: "old-session", role: .assistant, sortOrder: 1), snapshot: movedOwner)
        check(store.records(for: "old-session")[0].anchorMessageHash == nil, "changed session cannot bind old async save")
        check(movedRow.error == "real failure" && moved.canResume && movedRow.blocks[1] === f2, "cancel/session change leaves error Retry and real tools")
        moved.sessionId = "old-session"; _ = moved.clearTurnContinuationReceipt()
        moved.bindTurnContinuationAnchor(RawMessage(id: "late", sessionId: "old-session", role: .assistant, sortOrder: 1), snapshot: movedOwner)
        check(store.records(for: "old-session").isEmpty && moved.pendingTurnContinuationAnchor == nil, "late build after clear cannot resurrect record"); cases += 1
        precondition(cases == 32 && assertions >= 86)
        print("RECEIPT_POSITION_NATIVE_PASS cases=\(cases) assertions=\(assertions)")
    }
}
