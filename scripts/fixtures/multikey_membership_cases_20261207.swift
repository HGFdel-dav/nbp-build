// Additional offline cases. All writes below call extracted production CRUD.
// The only artificial race seam is the scheduling-only return adapter; chat,
// turn and status are the production consumers, not fixture implementations.
extension MultikeyScopeFixture {
    enum ScopeConsumer: String, CaseIterable, Sendable { case chat, turn, status }
    enum MembershipEdit: String, CaseIterable, Sendable {
        case saveEmpty = "save-empty", remove, updateKey = "update-key"
        case rowOff = "isEnabled-false", rowDisabled = "status-disabled", add
        case switchOff = "switch-off", abaRemove = "aba-remove", abaKey = "aba-key"
        case abaSwitch = "aba-switch", abaSave = "aba-save"
        var freshStatus: String {
            switch self {
            case .add, .abaRemove, .abaKey, .abaSwitch, .abaSave: return "自动（按模型适配）"
            default: return "自动（已识别：Responses）"
            }
        }
    }
    static func applyMembershipEdit(_ edit: MembershipEdit, row: ProviderAPIKey, id: String) {
        let manager = ProviderMultiKeyManager.shared
        switch edit {
        case .saveEmpty: manager.save([], for: id)
        case .remove: manager.remove(keyId: row.id, for: id)
        case .updateKey: manager.update(keyId: row.id, for: id) { $0.key = "replacement-key" }
        case .rowOff: manager.update(keyId: row.id, for: id) { $0.isEnabled = false }
        case .rowDisabled: manager.update(keyId: row.id, for: id) { $0.status = .disabled }
        case .add: _ = manager.add("new-key", name: "new", for: id)
        case .switchOff: manager.setEnabled(false, for: id)
        case .abaRemove:
            manager.remove(keyId: row.id, for: id)
            _ = manager.add(row.key, for: id)
        case .abaKey:
            manager.update(keyId: row.id, for: id) { $0.key = "replacement-key" }
            manager.update(keyId: row.id, for: id) { $0.key = row.key }
        case .abaSwitch:
            manager.setEnabled(false, for: id); manager.setEnabled(true, for: id)
        case .abaSave:
            manager.save([], for: id); manager.save([row], for: id)
        }
    }
    static func seedMixedHistory(_ instance: ProviderInstance, _ entry: ModelEntry) async -> OpenAIProvider {
        let main = configured("main-key", instance, entry)
        let extra = configured("extra-key", instance, entry)
        do {
            try await main.chatAPIContext!.record(.responses)
            try await extra.chatAPIContext!.record(.chatCompletions)
        } catch { fatalError("mixed history setup failed: \(error)") }
        check(await ProviderChatAPI.status(for: instance) == "自动（按模型适配）", "real mixed history precondition")
        return extra
    }
    static func consume(_ consumer: ScopeConsumer, _ provider: OpenAIProvider, _ instance: ProviderInstance) async -> String {
        switch consumer {
        case .chat: return await provider.chatAPIContext!.validate() ? "accepted" : "rejected"
        case .turn: return await provider.turnCompactionContext!.validate() ? "accepted" : "rejected"
        case .status: return await ProviderChatAPI.status(for: instance)
        }
    }
    static func contextStamp(_ provider: OpenAIProvider) -> String {
        let chat = provider.chatAPIContext!, turn = provider.turnCompactionContext!
        return [chat.scope, chat.epoch.uuidString, chat.configuration, chat.credentialFingerprint,
                chat.modelId, chat.initial.rawValue, turn.seed, turn.entryId ?? "nil",
                String(provider.forceResponsesAPI), provider.customBaseURL ?? "nil"].joined(separator: "|")
    }
    static func returnMembershipRaces() async {
        let manager = ProviderMultiKeyManager.shared
        for edit in MembershipEdit.allCases {
            for consumer in ScopeConsumer.allCases {
                let label = "membership-return-" + edit.rawValue + "-" + consumer.rawValue
                let row = ProviderAPIKey(key: "extra-key")
                let (instance, entry) = setup(label, ring: [row])
                let provider = await seedMixedHistory(instance, entry)
                let chat = provider.chatAPIContext!, turn = provider.turnCompactionContext!
                let stamp = contextStamp(provider), remembered = ProviderChatAPIHistory.shared.cached(chat.scope)
                let authRevision = ProviderConfigStore.shared.authRevision
                let gate = ScopeReturnGate(); ScopeReturnGates.shared.arm(gate, id: instance.id)
                let reads = ProviderKeychainHelper.counts().reads
                let work = Task { @MainActor in await consume(consumer, provider, instance) }
                await gate.waitForArrival()
                check(await gate.producedSnapshot(), "return gate helper completed " + label)
                // This function is MainActor-isolated; real CRUD runs before the
                // caller can resume, AFTER production helper returned a snapshot.
                applyMembershipEdit(edit, row: row, id: instance.id)
                let stateAfterEdit = manager.state(instance.id)
                await gate.release()
                check(await work.value == (consumer == .status ? "自动" : "rejected"), label)
                check(manager.state(instance.id) == stateAfterEdit, label + " no lease/count/cursor mutation")
                check(ProviderKeychainHelper.counts().reads == reads + 1, label + " no credential reread or new lease")
                check(provider.chatAPIContext === chat && provider.turnCompactionContext === turn, label + " closure identity unchanged")
                check(contextStamp(provider) == stamp, label + " context state unchanged")
                check(ProviderChatAPIHistory.shared.cached(chat.scope) == remembered, label + " history unchanged")
                check(ProviderConfigStore.shared.authRevision == authRevision, label + " ring not masked by auth revision")
                check(ProviderConfigStore.shared.instance(for: instance.id) == instance &&
                      ProviderConfigStore.shared.entry(for: entry.id) == entry, label + " config unchanged")
                await pair(configured("main-key", instance, entry), expected: true, label: label + " fresh read", id: instance.id)
                check(await ProviderChatAPI.status(for: instance) == edit.freshStatus, label + " fresh status")
            }
        }
    }
    static func readMembershipRaces() async {
        let manager = ProviderMultiKeyManager.shared
        for edit in MembershipEdit.allCases {
            for consumer in ScopeConsumer.allCases {
                let label = "membership-read-" + edit.rawValue + "-" + consumer.rawValue
                let row = ProviderAPIKey(key: "extra-key")
                let (instance, entry) = setup(label, ring: [row])
                let provider = await seedMixedHistory(instance, entry)
                let gate = ScopeReadGate(); ProviderKeychainHelper.arm(gate, id: instance.id)
                let reads = ProviderKeychainHelper.counts().reads
                let work = Task { @MainActor in await consume(consumer, provider, instance) }
                await gate.waitForArrival()
                applyMembershipEdit(edit, row: row, id: instance.id)
                let afterEdit = manager.state(instance.id)
                gate.release()
                check(await work.value == (consumer == .status ? "自动" : "rejected"), label)
                check(manager.state(instance.id) == afterEdit, label + " no lease/count/cursor mutation")
                check(ProviderKeychainHelper.counts().reads == reads + 1, label + " no retry or reread")
            }
        }
    }
    static func membershipRevisionRegressions() async {
        await returnMembershipRaces()
        await readMembershipRaces()
        await nonmembershipReturnRaces()
        await snapshotVersionSemantics()
        await cancellationReturnRaces()
    }
}

extension MultikeyScopeFixture {
    static func nonmembershipReturnRaces() async {
        let manager = ProviderMultiKeyManager.shared
        let modes = ["other-instance", "name", "order", "counts", "cooldown", "active-error",
                     "duplicate-save", "duplicate-remove", "duplicate-add", "blank-disabled",
                     "same-switch", "same-save", "trim-only", "strategy"]
        for mode in modes {
            for consumer in ScopeConsumer.allCases {
                let label = "nonmembership-return-" + mode + "-" + consumer.rawValue
                let row = ProviderAPIKey(key: "extra-key"), otherRow = ProviderAPIKey(key: "unremembered-key")
                let (instance, entry) = setup(label, ring: [row, otherRow])
                // Create the other instance BEFORE the await so its setup's
                // authRevision increment cannot accidentally reject this case.
                let (other, _) = setup(label + "-other", ring: [ProviderAPIKey(key: "other-ring")])
                let provider = await seedMixedHistory(instance, entry)
                let stamp = contextStamp(provider)
                let chat = provider.chatAPIContext!, turn = provider.turnCompactionContext!
                let snapshot = await manager.currentCredentialSnapshotAsync(for: instance.id)!
                let authRevision = ProviderConfigStore.shared.authRevision
                let gate = ScopeReturnGate(); ScopeReturnGates.shared.arm(gate, id: instance.id)
                let reads = ProviderKeychainHelper.counts().reads
                let work = Task { @MainActor in await consume(consumer, provider, instance) }
                await gate.waitForArrival()
                check(await gate.producedSnapshot(), "return gate helper completed " + label)
                switch mode {
                case "other-instance": manager.save([], for: other.id); manager.setEnabled(false, for: other.id)
                case "name": manager.update(keyId: row.id, for: instance.id) { $0.name = "renamed" }
                case "order": manager.save([otherRow, row], for: instance.id)
                case "counts":
                    manager.update(keyId: row.id, for: instance.id) {
                        $0.successCount += 2; $0.failureCount += 3; $0.consecutiveFailures += 1
                        $0.lastUsed = Date(); $0.lastError = "synthetic count edit"
                    }
                case "cooldown":
                    manager.update(keyId: row.id, for: instance.id) { $0.unavailableUntil = Date().addingTimeInterval(3600) }
                case "active-error":
                    manager.update(keyId: row.id, for: instance.id) { $0.status = .error }
                    manager.update(keyId: row.id, for: instance.id) { $0.status = .active }
                case "duplicate-save":
                    manager.save([row, otherRow, ProviderAPIKey(key: " \nextra-key\t")], for: instance.id)
                case "duplicate-remove":
                    let duplicate = ProviderAPIKey(key: row.key)
                    manager.save([row, otherRow, duplicate], for: instance.id)
                    manager.remove(keyId: duplicate.id, for: instance.id)
                case "duplicate-add": _ = manager.add(" \nextra-key ", for: instance.id)
                case "blank-disabled":
                    var disabled = ProviderAPIKey(key: "never-enabled"); disabled.status = .disabled
                    manager.save([row, otherRow, disabled, ProviderAPIKey(key: " \n\t")], for: instance.id)
                case "same-switch": manager.setEnabled(true, for: instance.id)
                case "same-save": manager.save([row, otherRow], for: instance.id)
                case "trim-only": manager.update(keyId: row.id, for: instance.id) { $0.key = " \nextra-key\t" }
                default: manager.setStrategy(.leastUsed, for: instance.id)
                }
                check(manager.isCurrentCredentialSnapshot(snapshot, for: instance.id), label + " token not rotated")
                let afterEdit = manager.state(instance.id)
                await gate.release()
                check(await work.value == (consumer == .status ? "自动（按模型适配）" : "accepted"), label)
                check(manager.state(instance.id) == afterEdit, label + " no lease/count/cursor mutation")
                check(ProviderKeychainHelper.counts().reads == reads + 1, label + " single read")
                check(ProviderConfigStore.shared.authRevision == authRevision, label + " auth unchanged")
                check(provider.chatAPIContext === chat && provider.turnCompactionContext === turn &&
                      contextStamp(provider) == stamp, label + " closures and context unchanged")
                await pair(provider, expected: true, label: label + " fresh read", id: instance.id)
            }
        }
    }
}

extension MultikeyScopeFixture {
    static func snapshotVersionSemantics() async {
        let manager = ProviderMultiKeyManager.shared
        let (instance, _) = setup("snapshot-instance", ring: [ProviderAPIKey(key: "extra-key")])
        let snapshot = await manager.currentCredentialSnapshotAsync(for: instance.id)!
        check(snapshot.instanceId == instance.id && snapshot.keys == Set(["main-key", "extra-key"]), "snapshot instance and members")
        check(manager.isCurrentCredentialSnapshot(snapshot, for: instance.id), "fresh snapshot current")
        let mismatched = ProviderMultiKeyManager.CredentialSnapshot(instanceId: "wrong-instance", keys: snapshot.keys, revision: snapshot.revision)
        check(!manager.isCurrentCredentialSnapshot(mismatched, for: instance.id), "snapshot instance mismatch rejected")
        let wrongRevision = ProviderMultiKeyManager.CredentialSnapshot(instanceId: instance.id, keys: snapshot.keys, revision: UUID())
        check(!manager.isCurrentCredentialSnapshot(wrongRevision, for: instance.id), "snapshot revision mismatch rejected")
        for edit in MembershipEdit.allCases {
            let row = ProviderAPIKey(key: "extra-key")
            let (current, _) = setup("helper-read-" + edit.rawValue, ring: [row])
            let gate = ScopeReadGate(); ProviderKeychainHelper.arm(gate, id: current.id)
            let work = Task { await manager.currentCredentialSnapshotAsync(for: current.id) }
            await gate.waitForArrival()
            applyMembershipEdit(edit, row: row, id: current.id)
            gate.release()
            let stale = await work.value
            check(stale.map { _ in false } ?? true, "helper rejects membership-during-read-" + edit.rawValue)
            let fresh = await manager.currentCredentialSnapshotAsync(for: current.id)
            check(fresh.map { manager.isCurrentCredentialSnapshot($0, for: current.id) } ?? false,
                  "helper fresh read after " + edit.rawValue)
        }
        // Unknown cached ring is not equivalent to a known empty ring. Neither
        // the IO stub nor production keysReady silently promotes this state.
        let unknownSave = "unknown-save-" + UUID().uuidString
        ProviderKeychainHelper.store("main-key", id: unknownSave)
        let beforeSave = await manager.currentCredentialSnapshotAsync(for: unknownSave)!
        check(!manager.keysReady(for: unknownSave), "unknown ring not ready")
        manager.save([], for: unknownSave)
        check(manager.keysReady(for: unknownSave), "real save establishes readiness")
        check(!manager.isCurrentCredentialSnapshot(beforeSave, for: unknownSave), "unknown save revokes")
        let knownEmpty = await manager.currentCredentialSnapshotAsync(for: unknownSave)!
        manager.save([], for: unknownSave)
        check(manager.isCurrentCredentialSnapshot(knownEmpty, for: unknownSave), "known empty same-save keeps token")
        let unknownSwitch = "unknown-switch-" + UUID().uuidString
        ProviderKeychainHelper.store("main-key", id: unknownSwitch)
        let beforeSwitch = await manager.currentCredentialSnapshotAsync(for: unknownSwitch)!
        // storedEnabled's synthetic IO read reports false without publishing a
        // cache entry; the first explicit false write must still rotate token.
        manager.setEnabled(false, for: unknownSwitch)
        check(!manager.isCurrentCredentialSnapshot(beforeSwitch, for: unknownSwitch), "unknown switch write revokes")
        let knownOff = await manager.currentCredentialSnapshotAsync(for: unknownSwitch)!
        manager.setEnabled(false, for: unknownSwitch)
        check(manager.isCurrentCredentialSnapshot(knownOff, for: unknownSwitch), "same false switch rewrite keeps token")
        let unready = "unready-mutation-" + UUID().uuidString
        ProviderKeychainHelper.store("main-key", id: unready)
        let beforeUnready = await manager.currentCredentialSnapshotAsync(for: unready)!
        let unreadyState = manager.state(unready)
        manager.remove(keyId: "missing", for: unready)
        check(!manager.keysReady(for: unready), "unreadable ring not promoted")
        check(manager.state(unready) == unreadyState && manager.isCurrentCredentialSnapshot(beforeUnready, for: unready),
              "unready CRUD neither overwrites nor rotates")
    }
    static func cancellationReturnRaces() async {
        let manager = ProviderMultiKeyManager.shared
        for consumer in ScopeConsumer.allCases {
            let label = "cancel-return-" + consumer.rawValue
            let (instance, entry) = setup(label, ring: [ProviderAPIKey(key: "extra-key")])
            let provider = await seedMixedHistory(instance, entry)
            let stamp = contextStamp(provider), before = manager.state(instance.id)
            let chat = provider.chatAPIContext!, turn = provider.turnCompactionContext!
            let remembered = ProviderChatAPIHistory.shared.cached(chat.scope)
            let gate = ScopeReturnGate(); ScopeReturnGates.shared.arm(gate, id: instance.id)
            let reads = ProviderKeychainHelper.counts().reads
            let work = Task { @MainActor in await consume(consumer, provider, instance) }
            await gate.waitForArrival()
            check(await gate.producedSnapshot(), "return gate helper completed " + label)
            work.cancel(); await gate.release()
            check(await work.value == (consumer == .status ? "自动" : "rejected"), label)
            check(manager.state(instance.id) == before, label + " no new lease or count")
            check(ProviderKeychainHelper.counts().reads == reads + 1, label + " no reread or transport")
            check(provider.chatAPIContext === chat && provider.turnCompactionContext === turn &&
                  contextStamp(provider) == stamp, label + " closures and context unchanged")
            check(ProviderChatAPIHistory.shared.cached(chat.scope) == remembered, label + " no history save")
            await pair(provider, expected: true, label: label + " fresh uncancelled", id: instance.id)
        }
        let (instance, _) = setup("helper-cancellation", ring: [ProviderAPIKey(key: "extra-key")])
        let reads = ProviderKeychainHelper.counts().reads
        let preCancelled = Task { @MainActor in await manager.currentCredentialSnapshotAsync(for: instance.id) }
        preCancelled.cancel()
        let pre = await preCancelled.value
        check(pre.map { _ in false } ?? true, "helper pre-cancel returns nil")
        check(ProviderKeychainHelper.counts().reads == reads, "helper pre-cancel no IO")
        let gate = ScopeReadGate(); ProviderKeychainHelper.arm(gate, id: instance.id)
        let duringRead = Task { await manager.currentCredentialSnapshotAsync(for: instance.id) }
        await gate.waitForArrival(); duringRead.cancel(); gate.release()
        let cancelled = await duringRead.value
        check(cancelled.map { _ in false } ?? true, "helper post-read cancel returns nil")
        check(ProviderKeychainHelper.counts().reads == reads + 1, "helper cancelled read no retry")
    }
}
