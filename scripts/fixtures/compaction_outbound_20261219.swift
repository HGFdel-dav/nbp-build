import Foundation
/* PRODUCT_TYPES */
struct FixtureLogger { func info(_ text: String) {} }
let logger = FixtureLogger()
struct TokenBoundary {
    static let shared = TokenBoundary()
    func countPartTokens(_ part: AgentContentPart) -> Int { 1000 }
}
typealias BPETokenizer = TokenBoundary
struct ChatMessage {
    struct Block { let toolUseId: String? }
    var blocks: [Block]
}
final class OutboundProbe {
    var agentHistory: [AgentMessage] = []
    var sent: [AgentMessage] = []
    func effectiveAgentHistoryUncounted() -> [AgentMessage] { sent }
/* PAIRING_KEY */
/* USER_BUBBLE */
/* RESULT_BOUNDARY */
    static func isOffloadedStub(_ text: String) -> Bool { text.hasPrefix("[saved]") }
    func eligible() -> [String] {
/* ACTUAL_SCAN */
        return candidates.map { "\($0.msgIdx):\($0.partIdx)" }
    }
    func retainedTask(postAnchor: [AgentMessage], anchorIdx: Int) -> [AgentMessage] {
        let summaryText = "<context-summary>completed work</context-summary>"
/* ACTUAL_TASK_RETAIN */
        return postAnchor
    }
}
func call(_ id: String, _ size: Int = 2000) -> AgentMessage {
    AgentMessage(role: .assistant, parts: [.toolUse(id: id, name: "file_write", input: ["content":String(repeating:"x",count:size)])], dbMessageId: "call-"+id)
}
func result(_ id: String, _ size: Int = 2000) -> AgentMessage {
    AgentMessage(role: .user, parts: [.toolResult(id: id, name: "file_read", content: String(repeating:"y",count:size), isError:false)], dbMessageId:"result-"+id)
}
@main struct OutboundTests {
    static func main() {
        let h = OutboundProbe()
        h.agentHistory = [AgentMessage(role:.user,parts:[.text("real task")],dbMessageId:"user"),
                          call("dead"),result("dead",90000),call("warm"),result("warm",90000),
                          call("live"),result("live"),call("tail1"),result("tail1"),call("tail2"),result("tail2")]
        // The real outbound slice pruned the large warm-up result/call pair.
        // A separate warm-up file_write may still be on the wire.
        h.sent = [h.agentHistory[0],h.agentHistory[3]] + Array(h.agentHistory[5...])
        precondition(h.eligible() == ["3:0","5:0","6:0"], "dead/pruned output must not spend budget; retained warm-up can shrink")
        h.sent = Array(h.agentHistory.suffix(4))
        precondition(h.eligible().isEmpty,"the latest four raw rows remain protected")
        h.sent = h.agentHistory
        precondition(h.eligible().count == 6,"uncompacted history still eligible")
        let text = "task-must-be-kept-verbatim"
        h.agentHistory = [AgentMessage(role:.user,parts:[.text(text)],dbMessageId:"current-user"),call("a"),result("a")]
        let tail = [call("b"),result("b")]
        let kept = h.retainedTask(postAnchor:tail,anchorIdx:2)
        precondition(kept.count==3 && kept[0].dbMessageId=="current-user" && kept[0].parts.count==2)
        if case .text(let value)=kept[0].parts[1] { precondition(value==text) } else { preconditionFailure("lost task") }
        h.agentHistory.append(AgentMessage(role:.user,parts:[.text("<system-reminder>runtime</system-reminder>")],dbMessageId:"reminder"))
        let reminded = h.retainedTask(postAnchor:tail,anchorIdx:3)
        precondition(reminded[0].dbMessageId=="current-user","runtime reminder never replaces user's instruction")
        let reminder = AgentMessage(role:.user,parts:[.text("<system-reminder>runtime</system-reminder>")],dbMessageId:"head-reminder")
        let headReminder = h.retainedTask(postAnchor:[reminder]+tail,anchorIdx:3)
        precondition(headReminder[0].dbMessageId=="current-user" && headReminder[1].dbMessageId=="head-reminder")
        let bubble = ChatMessage(blocks:[.init(toolUseId:"x|item"),.init(toolUseId:"y|item")])
        let matched = AgentMessage(role:.user,parts:[.toolResult(id:"x",name:"echo",content:"ok",isError:false)])
        precondition(OutboundProbe.isPairedCompactToolBoundary(matched,assistant:bubble))
        let missing = AgentMessage(role:.user,parts:[.toolResult(id:"unknown",name:"echo",content:"ok",isError:false)])
        precondition(!OutboundProbe.isPairedCompactToolBoundary(missing,assistant:bubble))
        let duplicate = AgentMessage(role:.user,parts:matched.parts+matched.parts)
        precondition(!OutboundProbe.isPairedCompactToolBoundary(duplicate,assistant:bubble))
        let mixed = AgentMessage(role:.user,parts:matched.parts+[.text("unrelated")])
        precondition(!OutboundProbe.isPairedCompactToolBoundary(mixed,assistant:bubble))
        print("COMPACTION_OUTBOUND_20261219_PASS cases=10")
    }
}
