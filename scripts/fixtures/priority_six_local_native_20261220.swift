// App-independent fixture. The Python runner prepends the EXACT production
// ScheduledJobRecord / ScheduledJobRecovery / BackupSecrets declarations.
// This does not execute the UI, job registry, Keychain, rclone or the full App.
@MainActor
@main
struct PrioritySixFixture {
    static func main() throws {
        var checks = 0
        func expect(_ ok: @autoclosure () -> Bool) {
            if !ok() { fatalError("priority-six policy failed at \(checks + 1)") }
            checks += 1
        }
        func decodeSecrets(_ json: String) throws -> BackupSecrets {
            try JSONDecoder().decode(BackupSecrets.self, from: Data(json.utf8))
        }
        func failsDecode(_ json: String) -> Bool {
            do { _ = try decodeSecrets(json); return false } catch { return true }
        }
        let empty = try decodeSecrets("{}")
        expect(empty.v == 1 && empty.providers.isEmpty && empty.envVars.isEmpty && empty.mcpOAuth.isEmpty)
        let omitted = try decodeSecrets("{\"providers\":[]}")
        expect(omitted.envVars.isEmpty && omitted.mcpOAuth.isEmpty)
        let nulls = try decodeSecrets("{\"v\":null,\"providers\":null,\"envVars\":null,\"mcpOAuth\":null}")
        expect(nulls.v == 1 && nulls.providers.isEmpty)
        let encoded = try JSONEncoder().encode(empty)
        let again = try JSONDecoder().decode(BackupSecrets.self, from: encoded)
        expect(again.v == 1 && again.envVars.isEmpty)
        expect(failsDecode("{\"v\":\"one\"}"))
        expect(failsDecode("{\"providers\":{}}"))

        let now = Date(timeIntervalSince1970: 10_000)
        let future = now.addingTimeInterval(300)
        let past = now.addingTimeInterval(-300)
        func record(_ t: ScheduledJobRecord.Trigger, at: Date? = nil,
                    started: Date? = nil, enabled: Bool = true, remaining: Int? = nil) -> ScheduledJobRecord {
            ScheduledJobRecord(id: "fixture", label: nil, title: "Fixture", origin: "cli",
                               trigger: t, target: .new, prompt: "Fixture", followsUpParent: false,
                               thenTemplate: nil, isEnabled: enabled, remaining: remaining,
                               firedCount: 2, lastFireOk: nil, nextFireAt: at,
                               firingStartedAt: started, createdAt: past,
                               modelEntryId: nil, thinkingLevel: nil, creatorSessionId: nil)
        }
        func plan(_ r: ScheduledJobRecord, upstream: Bool = false) -> ScheduledJobRecovery.Plan {
            ScheduledJobRecovery.plan(r, now: now, upstreamRestored: upstream) { _ in future }
        }
        func dropped(_ p: ScheduledJobRecovery.Plan) -> Bool {
            if case .drop = p { return true }; return false
        }
        expect(plan(record(.once(after: 10), at: future)) == .arm(at: future))
        expect(plan(record(.once(after: 10), at: past)) == .catchUp)
        expect(dropped(plan(record(.once(after: 10), at: past, started: past))))
        expect(plan(record(.once(after: 10), at: past, enabled: false)) == .keepDisabled)
        expect(dropped(plan(record(.loop(interval: 100, count: 2), at: past, remaining: 0))))
        expect(plan(record(.loop(interval: 100, count: nil), at: future)) == .arm(at: future))
        expect(plan(record(.loop(interval: 100, count: nil), at: past)) == .catchUp)
        let stopped = record(.loop(interval: 100, count: 4), at: past, started: past, remaining: 2)
        let settled = ScheduledJobRecovery.settledCounters(stopped)
        expect(settled.fired == 3 && settled.remaining == 1)
        expect(plan(record(.loop(interval: 600, count: nil), at: past, started: past)) == .arm(at: future))
        expect(plan(stopped) == .catchUp)
        let cron = ScheduledJobRecord.Trigger.cron(hour: 8, minute: 0, days: [], start: nil, end: nil)
        expect(plan(record(cron, at: future)) == .arm(at: future))
        expect(plan(record(cron, at: now.addingTimeInterval(-1800))) == .catchUp)
        expect(plan(record(cron, at: now.addingTimeInterval(-1801))) == .arm(at: future))
        expect(plan(record(cron, at: past, started: past)) == .arm(at: future))
        expect(plan(record(.onCompletion(ofJobId: "upstream")), upstream: true) == .arm(at: nil))
        expect(dropped(plan(record(.onCompletion(ofJobId: "upstream")), upstream: false)))
        var rootJob = record(.once(after: 10), at: future)
        rootJob.id = "root"
        var childJob = record(.onCompletion(ofJobId: "root"))
        childJob.id = "child"
        let aliveChain = ScheduledJobRecovery.plans([childJob, rootJob], now: now) { _, _ in future }
        expect(aliveChain["child"] == .arm(at: nil))
        rootJob.firingStartedAt = past
        let goneChain = ScheduledJobRecovery.plans([childJob, rootJob], now: now) { _, _ in future }
        expect(goneChain["child"].map(dropped) == true)
        rootJob.trigger = .onCompletion(ofJobId: "child")
        rootJob.firingStartedAt = nil
        let cycle = ScheduledJobRecovery.plans([childJob, rootJob], now: now) { _, _ in future }
        expect(cycle["root"].map(dropped) == true && cycle["child"].map(dropped) == true)
        if checks != 25 { fatalError("wrong check count") }
        print("PRIORITY_SIX_POLICY_PASS checks=25")
    }
}
