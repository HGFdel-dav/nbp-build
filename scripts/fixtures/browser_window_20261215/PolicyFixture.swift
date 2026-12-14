import Foundation

// Runs the production BrowserWindowPlan, not a reimplementation. Swift 5 and 6.
@main
struct BrowserWindowPolicyFixture {
    static func main() {
        var agent = BrowserWindowPlan(keepsWindow: true)
        precondition(agent.target == .anchor)
        agent.claim(1, inWindow: false)
        precondition(agent.target == .anchor)
        agent.claim(1, inWindow: true)
        precondition(agent.target == .slot(1))
        agent.claim(2, inWindow: true)
        agent.claim(1, inWindow: true) // Old update must not steal.
        precondition(agent.target == .slot(2))
        agent.releaseSlot(2) // Cancel newer presentation restores older.
        precondition(agent.target == .slot(1))
        agent.claim(1, inWindow: false)
        precondition(agent.target == .anchor)
        agent.releaseSlot(1)
        precondition(agent.target == .anchor)
        agent.close()
        agent.claim(1, inWindow: true)
        agent.releaseSlot(99)
        precondition(agent.target == .none && agent.claims.isEmpty)
        var replacement = BrowserWindowPlan(keepsWindow: true)
        replacement.claim(9, inWindow: true)
        precondition(replacement.target == .slot(9) && agent.target == .none)

        var preview = BrowserWindowPlan(keepsWindow: false)
        precondition(preview.target == .none)
        preview.claim(1, inWindow: true)
        preview.claim(2, inWindow: false)
        precondition(preview.target == .slot(1))
        preview.claim(2, inWindow: true)
        preview.claim(1, inWindow: true)
        precondition(preview.target == .slot(2))
        preview.releaseSlot(2)
        precondition(preview.target == .slot(1))
        preview.releaseSlot(1)
        precondition(preview.target == .none) // Never an agent anchor.
    }
}
