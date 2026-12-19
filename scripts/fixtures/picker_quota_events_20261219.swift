// Production callback/relay/loader bodies are inserted by the Python entry.
// All notifications and records belong to this isolated synthetic executable.
@main struct PickerQuotaEventsProbe {
    typealias Loader = ProviderQuotaRowProjectionLoader
    @MainActor static func pause() async { try? await Task.sleep(nanoseconds: 30_000_000) }
    @MainActor static func until(_ message: String, _ predicate: () -> Bool) async {
        for _ in 0..<3000 {
            if predicate() { return }
            try? await Task.sleep(nanoseconds: 1_000_000)
        }
        preconditionFailure("Timed out: " + message)
    }
    @MainActor static func scope(_ instance: ProviderInstance) -> Loader.Scope {
        let store = ProviderConfigStore.shared
        return Loader.makeScope(instance: instance, authRevision: store.authRevision,
            configRevision: store.configRevision, snapshotRevision: store.modelSnapshotRevision,
            credentialGeneration: ProviderRowCredentialCache.shared.generation)
    }
    @MainActor static func main() async {
        let service = ProviderQuotaService.shared
        let store = ProviderConfigStore.shared
        let first = ProviderInstance()
        var second = ProviderInstance(); second.id = "row-B"
        store.instances = [first, second]
        service.set(amount: 5, threshold: 3)
        let a = scope(first), b = scope(second)
        let ga = RowReadGate(), gb = RowReadGate()
        gb.set(.init(displayText: "synthetic-B", highlighted: false, kind: .balance))
        let la = Loader(reader: { ga.read($0) }), lb = Loader(reader: { gb.read($0) })
        let pa = PickerQuotaCallbackProbe(scope: a, loader: la)
        let pb = PickerQuotaCallbackProbe(scope: b, loader: lb)
        let center = NotificationCenter.default
        pa.connect(center); pb.connect(center)
        var seen: [String] = []
        let displaySubscription = la.$display.sink { if let value = $0 { seen.append(value.displayText) } }
        pa.appear(); pb.appear()
        await until("initial row projections") { la.display != nil && lb.display != nil }
        precondition(ga.counts().started == 1 && gb.counts().started == 1)

        // One post-commit notification per ID in a burst; both handlers receive
        // it, but only the matching provider starts a cache read.
        let initialNotices = pa.quotaNotices
        for _ in 0..<12 { service.advanceDisplayRevision(for: first.id) }
        await until("notification count coalesced") { pa.quotaNotices == initialNotices + 1 && pb.quotaNotices == initialNotices + 1 }
        await until("scoped row read") { ga.counts().finished == 2 }
        await pause()
        precondition(gb.counts().started == 1, "unrelated provider must not project")
        precondition(seen.count == 1, "equal display cannot republish")
        center.post(name: ProviderQuotaService.displayDidChange, object: "row-unknown")
        await until("unknown ID notification count") { pa.quotaNotices == initialNotices + 2 && pb.quotaNotices == initialNotices + 2 }
        precondition(ga.counts().started == 2 && gb.counts().started == 1)

        // Unrelated Defaults (including bursts) must not reread either cache.
        for _ in 0..<20 { center.post(name: UserDefaults.didChangeNotification, object: nil) }
        await until("unrelated Defaults notification count") { pa.defaultsNotices == 20 && pb.defaultsNotices == 20 }
        precondition(ga.counts().started == 2 && gb.counts().started == 1)
        service.set(amount: 5, threshold: 9)
        ga.set(.init(displayText: "synthetic-A", highlighted: true, kind: .balance))
        gb.set(.init(displayText: "synthetic-B", highlighted: true, kind: .balance))
        for _ in 0..<20 { center.post(name: UserDefaults.didChangeNotification, object: nil) }
        await until("threshold notification count") { pa.defaultsNotices == 40 && pb.defaultsNotices == 40 }
        await until("one read for changed threshold") { la.display?.highlighted == true && lb.display?.highlighted == true }
        precondition(ga.counts().started == 3 && gb.counts().started == 2)
        precondition(seen.count == 2)

        // An intentional wildcard invalidates all rows, preserving the service
        // semantics used for credential reset rather than guessing an owner.
        let beforeWildcard = pa.quotaNotices
        service.advanceDisplayRevision(for: nil)
        await until("wildcard notification count") { pa.quotaNotices == beforeWildcard + 1 && pb.quotaNotices == beforeWildcard + 1 }
        await until("wildcard both rows") { ga.counts().finished == 4 && gb.counts().finished == 3 }

        // Disappear cancels a genuinely blocked cache read. Later callbacks may
        // still be delivered to the view, but none may refill a hidden badge.
        ga.set(.init(displayText: "synthetic-late-stale", highlighted: false, kind: .used))
        ga.blockNext()
        service.advanceDisplayRevision(for: first.id)
        await until("late stale read started") { ga.counts().started == 5 }
        pa.disappear()
        precondition(la.display == nil)
        let hiddenNotices = pa.quotaNotices
        service.advanceDisplayRevision(for: first.id)
        await until("hidden callback notification count") { pa.quotaNotices == hiddenNotices + 1 }
        service.set(amount: 5, threshold: 10)
        center.post(name: UserDefaults.didChangeNotification, object: nil)
        await until("hidden callback Defaults") { pa.defaultsNotices == 41 && pb.defaultsNotices == 41 }
        pa.scopeChanged()
        precondition(ga.counts().started == 5)
        ga.set(.init(displayText: "synthetic-visible-latest", highlighted: true, kind: .balance))
        ga.release()
        await until("hidden cancelled read returned") { ga.counts().finished == 5 }
        await pause()
        precondition(la.display == nil && !seen.contains("synthetic-late-stale"))
        pa.appear()
        await until("reappear reads current value") { la.display?.displayText == "synthetic-visible-latest" }
        precondition(ga.counts().started == 6 && ga.counts().peak == 1)
        pa.disappear(); pb.disappear()
        pa.subscriptions.removeAll(); pb.subscriptions.removeAll()
        withExtendedLifetime(displaySubscription) {}

        // The session path must have zero deliveries from the legacy global
        // publisher, while non-session pickers retain the historical stream.
        var sessionDeliveries = 0, legacyDeliveries = 0
        let session = PickerLegacyProbe(session: true), legacy = PickerLegacyProbe(session: false)
        let sessionSubscription = session.listen { _ in sessionDeliveries += 1 }
        let legacySubscription = legacy.listen { _ in legacyDeliveries += 1 }
        await until("legacy initial delivery") { legacyDeliveries == 1 }
        let beforeLegacy = service.revision
        service.advanceDisplayRevision(for: first.id)
        await until("legacy scoped commit delivery") { service.revision > beforeLegacy && legacyDeliveries == 2 }
        precondition(sessionDeliveries == 0)
        withExtendedLifetime((sessionSubscription, legacySubscription)) {}

        await interleaved(first, second)
        await warming()
        print("PICKER_QUOTA_NATIVE_PASS notification count / unrelated Defaults / wildcard / hidden callback / late stale / interleaved provider / warm cancellation")
    }

    @MainActor static func interleaved(_ first: ProviderInstance, _ second: ProviderInstance) async {
        let service = ProviderQuotaService.shared
        let a = scope(first), b = scope(second)
        let ga = RowReadGate(), gb = RowReadGate()
        ga.blockNext(); gb.blockNext()
        let la = Loader(reader: { ga.read($0) }), lb = Loader(reader: { gb.read($0) })
        let revisionA = service.displayRevision(for: first.id)
        let revisionB = service.displayRevision(for: second.id)
        la.project(scope: a, quotaRevision: revisionA)
        lb.project(scope: b, quotaRevision: revisionB)
        await until("interleaved provider reads blocked") { ga.counts().started == 1 && gb.counts().started == 1 }
        service.advanceDisplayRevision(for: second.id)
        precondition(service.displayRevision(for: first.id) == revisionA)
        precondition(service.displayRevision(for: second.id) != revisionB)
        ga.release(); gb.release()
        await until("interleaved provider reads returned") { ga.counts().finished == 1 && gb.counts().finished == 1 && la.display != nil }
        await pause()
        precondition(lb.display == nil, "same-provider stale revision must be rejected")
        precondition(la.display?.displayText == "synthetic-A", "other provider revision cannot invalidate a useful read")
        gb.set(.init(displayText: "synthetic-B-current", highlighted: false, kind: .used))
        lb.project(scope: b, quotaRevision: service.displayRevision(for: second.id))
        await until("latest second provider accepted") { lb.display?.displayText == "synthetic-B-current" }
        ga.set(.init(displayText: "synthetic-wildcard-stale", highlighted: true, kind: .used))
        ga.blockNext()
        la.project(scope: a, quotaRevision: service.displayRevision(for: first.id))
        await until("wildcard read blocked") { ga.counts().started == 2 }
        service.advanceDisplayRevision(for: nil)
        let globalRevision = service.displayRevision(for: first.id)
        precondition(globalRevision == service.displayRevision(for: second.id))
        ga.release()
        await until("wildcard invalidated read returned") { ga.counts().finished == 2 }
        await pause()
        // Rejection retains the previous display, but cannot publish a new value.
        precondition(la.display?.displayText == "synthetic-A")
        la.cancel(); lb.cancel()
    }

    @MainActor static func warming() async {
        let canceled = PickerWarmProbe()
        let task = Task { await canceled.warm() }
        try? await Task.sleep(nanoseconds: 20_000_000)
        task.cancel()
        await task.value
        precondition(canceled.quotaService.calls.isEmpty, "warm cancellation cannot start service work")
        let live = PickerWarmProbe()
        let liveTask = Task { await live.warm() }
        try? await Task.sleep(nanoseconds: 20_000_000)
        precondition(live.quotaService.calls.isEmpty, "warm delay must precede service work")
        var latest = ProviderInstance(); latest.id = "row-latest-at-warm"
        ProviderConfigStore.shared.instances = [latest]
        await liveTask.value
        precondition(live.quotaService.calls == [[latest.id]], "warm once with latest instances")
    }
}
