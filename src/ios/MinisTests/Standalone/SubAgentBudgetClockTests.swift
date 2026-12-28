import Foundation

var failures = 0
func check(_ label: String, _ condition: @autoclosure () -> Bool) {
    if condition() { print("PASS \(label)") }
    else { failures += 1; fputs("FAIL \(label)\n", stderr) }
}

@main
enum SubAgentBudgetClockTests {
    static func main() {
        let start = Date(timeIntervalSince1970: 1_000)
        var clock = SubAgentBudgetClock(minutes: 10, startedAt: start)
        check("initial deadline is wall-clock based", clock.deadline == start.addingTimeInterval(600))
        check("no action outside warning window", clock.tick(now: start.addingTimeInterval(420)) == .none)
        check("warning occurs once per deadline", clock.tick(now: start.addingTimeInterval(540)) == .warn && clock.tick(now: start.addingTimeInterval(541)) == .none)
        check("deadline asks for one tool-less wrap-up", clock.tick(now: start.addingTimeInterval(600)) == .askWrapUp && clock.tick(now: start.addingTimeInterval(601)) == .none)
        check("long model/tool wait stops before wrap-up cancellation", clock.tick(now: start.addingTimeInterval(619)) == .none && clock.tick(now: start.addingTimeInterval(620)) == .stopTool && clock.tick(now: start.addingTimeInterval(621)) == .none)
        check("wrap-up grace ends in cancel", clock.tick(now: start.addingTimeInterval(690)) == .cancel)

        var grace = SubAgentBudgetClock(minutes: 1, startedAt: start)
        check("expired run enters wrap-up", grace.tick(now: start.addingTimeInterval(60)) == .askWrapUp)
        let newDeadline = start.addingTimeInterval(70 + 120)
        check("extension inside wrap-up adds a fresh segment", grace.extend(minutes: 2, now: start.addingTimeInterval(70)) == .success(newDeadline))
        check("extension revokes wrap-up and resets tool stop", !grace.isWrappingUp && !grace.toolStopped && grace.deadline == newDeadline)
        check("new segment can warn once again", grace.tick(now: newDeadline.addingTimeInterval(-20)) == .warn)

        var capped = SubAgentBudgetClock(minutes: 50, startedAt: start)
        capped.priorMinutes = 5
        check("total cap includes the child's prior run", capped.extend(minutes: 6, now: start) == .failure(.budgetCap) && capped.extendableMinutes == 5)
        check("valid extension respects remaining total budget", capped.extend(minutes: 5, now: start) == .success(start.addingTimeInterval(55 * 60)))
        check("extension amount has a finite maximum", capped.extend(minutes: 31, now: start) == .failure(.invalidMinutes))

        var countCap = SubAgentBudgetClock(minutes: 1, startedAt: start)
        for _ in 0..<SubAgentBudgetClock.maxExtensions { _ = countCap.extend(minutes: 1, now: start) }
        check("extension count is capped and rejected attempt changes no state", countCap.extend(minutes: 1, now: start) == .failure(.extensionCap) && countCap.extensions == SubAgentBudgetClock.maxExtensions)
        var cut = SubAgentBudgetClock(minutes: 1, startedAt: start)
        check("cut needs an active wrap-up", !cut.markCut())
        _ = cut.tick(now: start.addingTimeInterval(60))
        check("cut becomes terminal only in wrap-up", cut.markCut() && cut.extend(minutes: 1, now: start) == .failure(.cutOff))
        check("tool skipping is scoped to an unrevoked wrap-up", SubAgentBudgetClock.skipsTool(wrapUpRequested: true, wrapUpRevoked: false) && !SubAgentBudgetClock.skipsTool(wrapUpRequested: true, wrapUpRevoked: true))
        check("only a waiting model call is cut at tool-stop", SubAgentBudgetClock.cutsModelWait(.stopTool, awaitingModel: true) && !SubAgentBudgetClock.cutsModelWait(.stopTool, awaitingModel: false))
        check("short warning lead and formatted clock are bounded", SubAgentBudgetClock.warnLead(segment: 20) == 15 && SubAgentBudgetClock.clock(65) == "1m05s")

        print("checks=19 failures=\(failures)")
        if failures != 0 { exit(1) }
    }
}
