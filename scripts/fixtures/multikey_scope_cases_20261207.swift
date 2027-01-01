// Scenarios invoke real production configure/status/context.record, the real
// manager identity lookup and actual lease selection. No transport is present.
@main @MainActor struct MultikeyScopeFixture {
    static var assertions = 0
    static func check(_ condition: Bool, _ label: String) {
        assertions += 1
        if !condition {
            FileHandle.standardError.write(Data(("MULTIKEY_SCOPE_FAILURE:scope regression: " + label + "\n").utf8))
            fatalError("scope regression: " + label)
        }
    }
    static func setup(_ id: String, main: String? = "main-key", ring: [ProviderAPIKey] = [],
                      enabled: Bool = true, strategy: MultiKeyStrategy = .roundRobin) -> (ProviderInstance, ModelEntry) {
        let instance = ProviderInstance(id: id)
        let entry = ModelEntry(id: id + "-entry")
        ProviderKeychainHelper.store(main, id: id)
        ProviderMultiKeyManager.shared.put(ring, id: id, enabled: enabled, strategy: strategy)
        ProviderConfigStore.shared.instances[id] = instance
        ProviderConfigStore.shared.entries[entry.id] = entry
        ProviderConfigStore.shared.authRevision += 1
        return (instance, entry)
    }
    static func configured(_ key: String, _ instance: ProviderInstance, _ entry: ModelEntry) -> OpenAIProvider {
        let provider = OpenAIProvider(key: key, instance: instance)
        let returned = ProviderChatAPI.configure(provider, instance: instance, entry: entry)
        check(returned === provider, "configure preserves provider")
        check(provider.chatAPIContext != nil, "real chat configure installs context")
        check(provider.turnCompactionContext != nil, "real deferred compaction configure installs context")
        return provider
    }
    static func pair(_ provider: OpenAIProvider, expected: Bool, label: String, id: String) async {
        let manager = ProviderMultiKeyManager.shared
        let before = manager.state(id)
        check(await provider.chatAPIContext!.validate() == expected, label + " chat")
        check(await provider.turnCompactionContext!.validate() == expected, label + " compaction")
        check(manager.state(id) == before, label + " validation does not select/count/advance")
    }
    static func strategies() async {
        let manager = ProviderMultiKeyManager.shared
        for strategy in MultiKeyStrategy.allCases {
            let extra = ProviderAPIKey(key: "extra-key")
            let id = "strategy-" + strategy.rawValue
            let (instance, entry) = setup(id, ring: [extra], strategy: strategy)
            // Actual production selection, with deterministic exclusions. Even
            // random must select each credential when it is the sole candidate.
            let mainLease = await manager.leaseAsync(for: id, excluding: [extra.id])
            let extraLease = await manager.leaseAsync(for: id, excluding: ["main"])
            check(mainLease?.id == "main" && mainLease?.key == "main-key", "strategy leases main")
            check(extraLease?.id == extra.id && extraLease?.key == "extra-key", "strategy leases extra")
            let unconstrained = await manager.leaseAsync(for: id)
            check(["main-key", "extra-key"].contains(unconstrained?.key ?? ""), "strategy actual pool")
            await pair(configured(mainLease!.key, instance, entry), expected: true, label: "main " + id, id: id)
            await pair(configured(extraLease!.key, instance, entry), expected: true, label: "extra " + id, id: id)
        }
    }
    static func membership() async {
        let manager = ProviderMultiKeyManager.shared
        var disabled = ProviderAPIKey(key: "extra-key"); disabled.status = .disabled
        let (fallback, fe) = setup("disabled-main-fallback", ring: [disabled])
        manager.parkMain("main-key", id: fallback.id)
        let fallbackLease = await manager.leaseAsync(for: fallback.id)
        check(fallbackLease?.id == "main", "disabled-main-fallback")
        await pair(configured(fallbackLease!.key, fallback, fe), expected: true, label: "disabled-main-fallback", id: fallback.id)
        await pair(configured("extra-key", fallback, fe), expected: false, label: "disabled", id: fallback.id)
        for enabled in [false, true] {
            let id = enabled ? "empty-ring" : "switch-off"
            let ring = enabled ? [] : [ProviderAPIKey(key: "extra-key")]
            let (instance, entry) = setup(id, ring: ring, enabled: enabled)
            let lease = await manager.leaseAsync(for: id)
            check(lease?.id == "main", id)
            let reads = manager.ringReads(id)
            await pair(configured("main-key", instance, entry), expected: true, label: id, id: id)
            await pair(configured("extra-key", instance, entry), expected: false, label: id, id: id)
            if !enabled { check(manager.ringReads(id) == reads, "switch-off never reads ring") }
        }
        let (trimmed, te) = setup("trim-dedup", main: " \n main-key \t", ring: [
            ProviderAPIKey(key: "main-key"), ProviderAPIKey(key: "\nmain-key \t"),
            ProviderAPIKey(key: " extra-key\n"), ProviderAPIKey(key: "  \n")])
        let before = manager.state(trimmed.id)
        check(await manager.currentCredentialSnapshotAsync(for: trimmed.id)?.keys == Set(["main-key", "extra-key"]), "trim-dedup")
        let p = configured(" \nmain-key ", trimmed, te)
        check(p.chatAPIContext!.credentialFingerprint == ProviderChatAPI.fingerprint("main-key"), "trim fingerprint")
        await pair(p, expected: true, label: "trim-dedup", id: trimmed.id)
        check(manager.state(trimmed.id) == before, "identity lookup never creates main state")
        for raw in ["", "  \n", "unknown-key"] {
            await pair(configured(raw, trimmed, te), expected: false, label: "empty or unknown", id: trimmed.id)
        }
        var cooling = ProviderAPIKey(key: "cooling-key")
        cooling.status = .error; cooling.unavailableUntil = Date().addingTimeInterval(3600)
        let (cool, ce) = setup("cooldown", ring: [cooling])
        check(!cooling.isSelectable(recoveryInterval: 300), "cooldown excludes new selection")
        await pair(configured("cooling-key", cool, ce), expected: true, label: "cooldown", id: cool.id)
        for mode in ["replaced", "deleted", "disabled", "isEnabled-false", "main-replaced", "main-deleted", "provider-disabled", "entry-changed"] {
            let extra = ProviderAPIKey(key: "extra-key")
            let (instance, entry) = setup("reject-" + mode, ring: [extra])
            let key = mode.hasPrefix("main-") ? "main-key" : "extra-key"
            let provider = configured(key, instance, entry)
            switch mode {
            case "replaced": manager.put([ProviderAPIKey(key: "other-key")], id: instance.id)
            case "deleted": manager.put([], id: instance.id)
            case "disabled": var row = extra; row.status = .disabled; manager.put([row], id: instance.id)
            case "isEnabled-false": var row = extra; row.isEnabled = false; manager.put([row], id: instance.id)
            case "main-replaced": ProviderKeychainHelper.store("other-main", id: instance.id)
            case "main-deleted": ProviderKeychainHelper.store(nil, id: instance.id)
            case "provider-disabled": var changed = instance; changed.isEnabled = false; ProviderConfigStore.shared.instances[instance.id] = changed
            case "entry-changed":
                // Entry labels are display-only. This case must change a wire-affecting field.
                var changed = entry; changed.overrides.temperature = 0.5
                ProviderConfigStore.shared.entries[entry.id] = changed
            default: fatalError("unexpected membership mode: \(mode)")
            }
            await pair(provider, expected: false, label: mode, id: instance.id)
        }
    }

    static func races() async {
        let manager = ProviderMultiKeyManager.shared
        let (owner, scopeEntry) = setup("primary-epoch")
        let original = configured("main-key", owner, scopeEntry)
        ProviderConfigStore.shared.authRevision += 1
        manager.invalidatePrimaryKey(for: "unrelated-instance")
        await pair(original, expected: true, label: "check-in and unrelated auth", id: owner.id)
        manager.invalidatePrimaryKey(for: owner.id)
        manager.invalidatePrimaryKey(for: owner.id)
        await pair(original, expected: false, label: "primary-aba-before-read", id: owner.id)
        await pair(configured("main-key", owner, scopeEntry), expected: true, label: "fresh primary", id: owner.id)
        let beforeSync = configured("main-key", owner, scopeEntry)
        ProviderKeychainHelper.changeStamp("unrelated-instance")
        manager.notePrimarySync()
        await pair(beforeSync, expected: true, label: "unrelated sync", id: owner.id)
        ProviderKeychainHelper.changeStamp(owner.id)
        manager.notePrimarySync()
        await pair(beforeSync, expected: false, label: "external edit same final value", id: owner.id)
        await pair(configured("main-key", owner, scopeEntry), expected: true, label: "fresh after sync", id: owner.id)
        for mode in ["entry-during-await", "entry-label-during-await", "revision-during-await", "ui-during-await", "provider-during-await", "cancel-during-await"] {
            for turn in [false, true] {
                let (instance, entry) = setup(mode + (turn ? "-turn" : "-chat"), ring: [ProviderAPIKey(key: "extra-key")])
                let provider = configured("main-key", instance, entry)
                let gate = ScopeReadGate()
                ProviderKeychainHelper.arm(gate, id: instance.id)
                let before = manager.state(instance.id)
                let work = Task { @MainActor in
                    if turn { return await provider.turnCompactionContext!.validate() }
                    return await provider.chatAPIContext!.validate()
                }
                await gate.waitForArrival()
                switch mode {
                case "entry-during-await":
                    var changed = entry; changed.overrides.temperature = 0.5
                    ProviderConfigStore.shared.entries[entry.id] = changed
                case "entry-label-during-await":
                    var changed = entry; changed.overrides.label = "refreshed-display-name"
                    ProviderConfigStore.shared.entries[entry.id] = changed
                case "revision-during-await": manager.invalidatePrimaryKey(for: instance.id)
                case "ui-during-await": ProviderConfigStore.shared.authRevision += 1
                case "provider-during-await":
                    var changed = instance; changed.customBaseURL = "https://changed.invalid/v1"
                    ProviderConfigStore.shared.instances[instance.id] = changed
                default: work.cancel()
                }
                gate.release()
                let accepted = await work.value
                check(accepted == (mode == "ui-during-await" || mode == "entry-label-during-await"), mode + (turn ? " turn" : " chat"))
                check(manager.state(instance.id) == before, mode + " no selection mutation")
            }
        }
        let (instance, entry) = setup("cancel-before-await", ring: [ProviderAPIKey(key: "extra-key")])
        let provider = configured("main-key", instance, entry)
        let reads = ProviderKeychainHelper.counts().reads
        let work = Task { @MainActor in
            await pair(provider, expected: false, label: "pre-cancel", id: instance.id)
        }
        // This actor does not yield until after cancellation, so the worker
        // cannot begin before it has been cancelled.
        work.cancel(); await work.value
        check(ProviderKeychainHelper.counts().reads == reads, "pre-cancel no Keychain IO")
    }

    static func historyAndStatus() async {
        let manager = ProviderMultiKeyManager.shared
        let (instance, entry) = setup("status-main", ring: [ProviderAPIKey(key: "extra-key")])
        let main = configured("main-key", instance, entry)
        let extra = configured("extra-key", instance, entry)
        check(await ProviderChatAPI.status(for: instance) == "自动", "initial status")
        do { try await main.chatAPIContext!.record(.responses) }
        catch { fatalError("main record failed: \(error)") }
        check(await ProviderChatAPI.status(for: instance) == "自动（已识别：Responses）", "status-main")
        check(configured("main-key", instance, entry).forceResponsesAPI, "main remembered route")
        do { try await extra.chatAPIContext!.record(.chatCompletions) }
        catch { fatalError("extra record failed: \(error)") }
        check(await ProviderChatAPI.status(for: instance) == "自动（按模型适配）", "status-mixed")
        manager.put([], id: instance.id)
        check(await ProviderChatAPI.status(for: instance) == "自动（已识别：Responses）", "removed ring history not shown")
        ProviderKeychainHelper.store("replacement", id: instance.id)
        check(await ProviderChatAPI.status(for: instance) == "自动", "removed main history not shown")
        let cached = ProviderChatAPIHistory.shared.cached(main.chatAPIContext!.scope)
        do {
            try await main.chatAPIContext!.record(.chatCompletions)
            fatalError("invalid memory save succeeded")
        } catch ProviderChatAPIError.scopeChanged {
            check(ProviderChatAPIHistory.shared.cached(main.chatAPIContext!.scope) == cached, "invalid record keeps memory")
        } catch { fatalError("unexpected save error: \(error)") }
        // The production stream's try? call is asserted by SourceContracts;
        // this harness tests its record implementation, not an upstream reply.
        let discarded: Void? = try? await main.chatAPIContext!.record(.chatCompletions)
        check(discarded == nil, "save-does-not-upgrade-reply")
        for mode in ["status-entry-race", "status-revision-race", "status-cancel-race"] {
            let (current, _) = setup(mode)
            let gate = ScopeReadGate(); ProviderKeychainHelper.arm(gate, id: current.id)
            let work = Task { @MainActor in await ProviderChatAPI.status(for: current) }
            await gate.waitForArrival()
            if mode == "status-entry-race" {
                var changed = current; changed.isEnabled = false
                ProviderConfigStore.shared.instances[current.id] = changed
            } else if mode == "status-revision-race" { ProviderConfigStore.shared.authRevision += 1 }
            else { work.cancel() }
            gate.release()
            check(await work.value == "自动", mode)
        }
    }

    static func fixedAndStages() async {
        let modes: [ProviderChatAPIMode?] = [nil, .chatCompletions, .responses]
        for mode in modes {
            let (original, entry) = setup("fixed-" + (mode?.rawValue ?? "legacy"), ring: [ProviderAPIKey(key: "extra-key")])
            var instance = original; instance.chatAPIFormatMode = mode
            ProviderConfigStore.shared.instances[instance.id] = instance
            let provider = OpenAIProvider(key: "main-key", instance: instance)
            ProviderChatAPI.configure(provider, instance: instance, entry: entry)
            check(provider.turnCompactionContext != nil, "fixed retains real compaction configure")
            check(await provider.turnCompactionContext!.validate(), "fixed compaction accepts main")
            if let mode {
                check(provider.chatAPIContext?.initial == (mode == .responses ? .responses : .chatCompletions), "manual fixed route context")
                check(await provider.chatAPIContext!.validate(), "manual fixed context validates")
                check(provider.forceResponsesAPI == (mode == .responses), "fixed route unchanged")
            } else { check(provider.chatAPIContext == nil, "legacy remains fixed") }
        }
        let (instance, entry) = setup("stage-errors")
        let provider = configured("main-key", instance, entry)
        ProviderKeychainHelper.store("replacement", id: instance.id)
        for run in [scopeRequestGate0, scopeRequestGate1] {
            do { try await run(provider.chatAPIContext!); fatalError("request guard accepted changed key") }
            catch ProviderChatAPIError.requestScopeChanged { check(true, "request-stage-error") }
            catch { fatalError("wrong request stage: \(error)") }
        }
        for run in [scopeTurnGate0, scopeTurnGate1] {
            do { try await run(provider.turnCompactionContext!); fatalError("turn guard accepted changed key") }
            catch let error as ProviderTurnLimitRejection {
                check(error.traceStop == "scope_changed" && !error.confirmedServerRejection, "turn-stage-error")
            } catch { fatalError("wrong turn stage: \(error)") }
        }
        check(ProviderChatAPIError.requestScopeChanged.errorDescription != ProviderChatAPIError.scopeChanged.errorDescription,
              "request and memory messages distinct")
        let cancelled = Task { @MainActor in
            do { try await scopeRequestGate0(provider.chatAPIContext!); fatalError("cancel accepted") }
            catch is CancellationError { check(true, "stage-cancel-is-cancellation") }
            catch { fatalError("cancellation became scope failure") }
        }
        cancelled.cancel(); await cancelled.value
    }

    static func main() async {
        await strategies()
        await membership()
        await races()
        await historyAndStatus()
        await fixedAndStages()
        await membershipRevisionRegressions()
        check(ProviderKeychainHelper.counts().mainReads == 0, "all synthetic credential reads off main")
        print("multikey-scope-production-ok assertions=\(assertions)")
    }
}
