// Real ModelEntry/LLMModel, configure closures and credential snapshots are
// inserted by the Python extractor. Only IO/storage/context carriers are fake.
// No transport, real Keychain, environment credentials or device access exists.
@main @MainActor struct ModelEntryRequestScopeFixture {
    static var assertions = 0
    static var cases = 0
    static func check(_ condition: Bool, _ label: String) {
        assertions += 1
        if !condition {
            FileHandle.standardError.write(Data(("MODEL_ENTRY_SCOPE_FAILURE: " + label + "\n").utf8))
            fatalError(label)
        }
    }
    static func pass(_ label: String) { cases += 1; print("CASE PASS: " + label) }
    static func seed(_ id: String) -> ModelEntry {
        var model = LLMModel(id: "scope-model", displayName: "Catalog name", provider: "OpenAI",
            modalityOverride: .vision, contextWindow: 128_000, maxOutputTokens: 16_384,
            supportsReasoning: true, reasoningEffortValues: ["low", "high"])
        model.effortDeclarationIsAuthoritative = true
        model.voiceRole = VoiceRole.none
        return ModelEntry(uuid: "old-uuid", providerInstanceId: id, model: model)
    }
    static func modality(_ value: ModelModality) throws -> Any {
        try JSONSerialization.jsonObject(with: JSONEncoder().encode(value), options: [.fragmentsAllowed])
    }
    // Changes go through REAL Codable, not a duplicated request-comparison model.
    // NSNull deletes an optional key; empty dictionaries stay explicitly empty.
    static func edit(_ entry: ModelEntry, model: [String: Any] = [:],
                     overrides: [String: Any] = [:], fields: [String: Any] = [:]) throws -> ModelEntry {
        let encoded = try JSONEncoder().encode(entry)
        var root = try JSONSerialization.jsonObject(with: encoded) as! [String: Any]
        func patch(_ source: inout [String: Any], _ changes: [String: Any]) {
            for (key, value) in changes {
                if value is NSNull { source.removeValue(forKey: key) } else { source[key] = value }
            }
        }
        var base = root["model"] as! [String: Any]; patch(&base, model); root["model"] = base
        var user = root["overrides"] as? [String: Any] ?? [:]
        patch(&user, overrides); root["overrides"] = user
        patch(&root, fields)
        return try JSONDecoder().decode(ModelEntry.self, from: JSONSerialization.data(withJSONObject: root))
    }
    static func configure(_ entry: ModelEntry, mode: ProviderChatAPIMode? = .automatic) -> OpenAIProvider {
        var instance = ProviderInstance(id: entry.providerInstanceId)
        instance.chatAPIFormatMode = mode
        ProviderConfigStore.shared.instances[instance.id] = instance
        ProviderConfigStore.shared.entries[entry.id] = entry
        ProviderConfigStore.shared.authRevision += 1
        ProviderKeychainHelper.store("fixture-main-only", id: instance.id)
        ProviderMultiKeyManager.shared.put([ProviderAPIKey(key: "fixture-selected-only")], id: instance.id)
        let provider = OpenAIProvider(key: "fixture-selected-only", instance: instance)
        provider.model = entry.model
        ProviderChatAPI.configure(provider, instance: instance, entry: entry)
        check(provider.turnCompactionContext != nil, "real deferred turn context")
        if mode == .automatic { check(provider.chatAPIContext != nil, "real chat context") }
        return provider
    }
    static func pair(_ provider: OpenAIProvider, _ expected: Bool, _ label: String) async {
        let id = provider.turnCompactionContext!.entryId!.components(separatedBy: "/").first!
        let priorState = ProviderMultiKeyManager.shared.state(id)
        check(await provider.chatAPIContext!.validate() == expected, label + " chat")
        check(await provider.turnCompactionContext!.validate() == expected, label + " turn")
        check(provider.turnCompactionContext!.confirm() == expected, label + " confirm")
        check(ProviderMultiKeyManager.shared.state(id) == priorState, label + " no key selection/count mutation")
    }
    static func compare(_ before: ModelEntry, _ after: ModelEntry, _ expected: Bool, _ label: String) async throws {
        check(before != after, label + " full equality still observes change")
        check(before.hasSameRequestConfiguration(as: after) == expected, label + " forward")
        check(after.hasSameRequestConfiguration(as: before) == expected, label + " reverse")
        let roundTrip = try JSONDecoder().decode(ModelEntry.self, from: JSONEncoder().encode(after))
        check(after == roundTrip, label + " full Codable round trip")
        let provider = configure(before)
        await pair(provider, true, label + " initial")
        ProviderConfigStore.shared.entries[before.id] = after
        await pair(provider, expected, label + " changed")
        let reverse = configure(after)
        ProviderConfigStore.shared.entries[after.id] = before
        await pair(reverse, expected, label + " reversed-context")
        pass(label)
    }
    static func positives() async throws {
        let base = seed("positive")
        let catalog: [(String, ModelEntry)] = [
            ("uuid-only", try edit(base, fields: ["uuid": "refreshed-uuid"])),
            ("catalog-name-only", try edit(base, model: ["displayName": "Refreshed catalog name"])),
            ("user-name-only", try edit(base, overrides: ["displayName": "User name"])),
            ("edit-time-only", try edit(base, fields: ["userModifiedAt": 12345.0])),
            ("catalog-effort-order-duplicates", try edit(base, model: ["reasoningEffortValues": ["high", "low", "high"]])),
            ("voice-catalog-no-route-change", try edit(base, model: ["voiceRole": NSNull()])),
            ("provider-label-same-capabilities", try edit(base, model: ["provider": "OpenRouter"])),
            ("equivalent-context-override", try edit(base, overrides: ["contextWindow": 128_000])),
            ("equivalent-output-override", try edit(base, overrides: ["maxOutputTokens": 16_384])),
            ("equivalent-thinking-override", try edit(base, overrides: ["supportsReasoning": true, "maxThinkingLevel": "high"])),
            ("equivalent-modality-override", try edit(base, overrides: ["modalityOverride": try modality(.vision)])),
            ("refresh-combined", try edit(base, model: ["displayName": "Fresh"], overrides: ["displayName": "Alias"],
                fields: ["uuid": "new-uuid", "userModifiedAt": 54321.0]))
        ]
        for (label, changed) in catalog { try await compare(base, changed, true, label) }
        let masked = try edit(base, overrides: ["contextWindow": 200_000, "maxOutputTokens": 4096,
            "supportsReasoning": false, "modalityOverride": try modality(.textOnly)])
        try await compare(masked, edit(masked, model: ["contextWindow": 999_999, "maxOutputTokens": 9999,
            "supportsReasoning": true, "modalityOverride": try modality(.fullMultimodal)]), true, "masked-base-metadata")
        let inferred = try edit(base, model: ["contextWindow": NSNull(), "modalityOverride": NSNull()])
        try await compare(inferred, base, true, "materialized-same-context-modality")
        let absent = try edit(base, fields: ["absentSince": 100.0])
        try await compare(absent, edit(absent, fields: ["absentSince": 200.0]), true, "absence-time-same-state")
        let named = try edit(base, overrides: ["displayName": "Alias"])
        check(named.model.reasoningEffortValues == base.model.reasoningEffortValues, "rename keeps effort values")
        check(named.model.effortDeclarationIsAuthoritative == base.model.effortDeclarationIsAuthoritative, "rename keeps authority")
        let noTiers = try edit(base, model: ["declaresNoEffortTiers": true])
        let renamedNoTiers = try edit(noTiers, overrides: ["displayName": "Alias"])
        check(renamedNoTiers.model.declaresNoEffortTiers == true, "rename keeps no-effort declaration")
        try await compare(noTiers, renamedNoTiers, true, "rename-keeps-no-effort-declaration")
    }
    static func negatives() async throws {
        let base = seed("negative")
        let changes: [(String, ModelEntry)] = [
            ("model-replaced", try edit(base, model: ["id": "other-model"])),
            ("provider-instance-replaced", try edit(base, fields: ["providerInstanceId": "other-instance"])),
            ("hidden", try edit(base, fields: ["isHidden": true])),
            ("unavailable", try edit(base, fields: ["absentSince": 100.0])),
            ("custom-lifecycle", try edit(base, fields: ["isCustom": true])),
            ("context-changed", try edit(base, model: ["contextWindow": 64_000])),
            ("output-changed", try edit(base, model: ["maxOutputTokens": 8192])),
            ("output-unknown", try edit(base, model: ["maxOutputTokens": NSNull()])),
            ("reasoning-disabled", try edit(base, model: ["supportsReasoning": false])),
            ("reasoning-unknown", try edit(base, model: ["supportsReasoning": NSNull()])),
            ("interleaved-decoder-field", try edit(base, model: ["interleavedReasoningField": "reasoning_content"])),
            ("effort-tier-changed", try edit(base, model: ["reasoningEffortValues": ["low", "max"]])),
            ("effort-authority", try edit(base, model: ["effortDeclarationIsAuthoritative": false])),
            ("no-effort-declaration", try edit(base, model: ["declaresNoEffortTiers": true])),
            ("modality-changed", try edit(base, model: ["modalityOverride": try modality(.textOnly)])),
            ("voice-route-changed", try edit(base, model: ["voiceRole": VoiceRole.tts])),
            ("context-override-changed", try edit(base, overrides: ["contextWindow": 256_000])),
            ("output-override-changed", try edit(base, overrides: ["maxOutputTokens": 1024])),
            ("reasoning-override-changed", try edit(base, overrides: ["supportsReasoning": false])),
            ("thinking-ceiling-changed", try edit(base, overrides: ["maxThinkingLevel": "low"])),
            ("modality-override-changed", try edit(base, overrides: ["modalityOverride": try modality(.textOnly)])),
            ("temperature-changed", try edit(base, overrides: ["temperature": 0.3])),
            ("top-p-changed", try edit(base, overrides: ["topP": 0.8])),
            ("headers-changed", try edit(base, overrides: ["customHeaders": ["X-Scope-Fixture": "new"]])),
            ("headers-empty-distinct", try edit(base, overrides: ["customHeaders": [String: String]()])),
            ("body-changed", try edit(base, overrides: ["extraBodyParams": ["service_tier": "fixture"]])),
            ("body-empty-distinct", try edit(base, overrides: ["extraBodyParams": [String: String]()])),
            ("reserved-header-stays-fenced", try edit(base, overrides: ["customHeaders": ["Host": "fixture.invalid"]]))
        ]
        for (label, changed) in changes { try await compare(base, changed, false, label) }
        let nilTiers = try edit(base, model: ["reasoningEffortValues": NSNull()])
        try await compare(nilTiers, edit(nilTiers, model: ["reasoningEffortValues": [String]()]), false, "nil-empty-effort-off-path")
        let fallback = try edit(base, model: ["modalityOverride": NSNull()])
        try await compare(fallback, edit(fallback, model: ["provider": "Unknown provider"]), false, "provider-capability-lookup-changed")
        check(!base.hasSameRequestConfiguration(as: nil), "nil is deletion not equality")
        let provider = configure(base)
        ProviderConfigStore.shared.entries[base.id] = nil
        await pair(provider, false, "deleted-entry")
        pass("deleted-entry")
    }
    static func stateFences() async {
        for label in ["selected-key-replaced", "selected-key-deleted", "selected-key-disabled",
                      "primary-epoch-invalidated", "provider-disabled", "provider-removed", "provider-endpoint"] {
            let base = seed(label)
            let provider = configure(base)
            let manager = ProviderMultiKeyManager.shared
            switch label {
            case "selected-key-replaced": manager.put([ProviderAPIKey(key: "fixture-replaced-only")], id: base.providerInstanceId)
            case "selected-key-deleted": manager.put([], id: base.providerInstanceId)
            case "selected-key-disabled":
                var disabled = ProviderAPIKey(key: "fixture-selected-only"); disabled.isEnabled = false
                manager.put([disabled], id: base.providerInstanceId)
            case "primary-epoch-invalidated": manager.invalidatePrimaryKey(for: base.providerInstanceId)
            case "provider-disabled": ProviderConfigStore.shared.instances[base.providerInstanceId]!.isEnabled = false
            case "provider-removed": ProviderConfigStore.shared.instances[base.providerInstanceId] = nil
            default: ProviderConfigStore.shared.instances[base.providerInstanceId]!.customBaseURL = "https://changed.invalid/v1"
            }
            check(await provider.chatAPIContext!.validate() == false, label + " chat rejects")
            check(await provider.turnCompactionContext!.validate() == false, label + " turn rejects")
            pass(label)
        }
        let base = seed("stop-before-validate")
        let provider = configure(base)
        let work = Task { @MainActor in
            check(await provider.chatAPIContext!.validate() == false, "Stop chat")
            check(await provider.turnCompactionContext!.validate() == false, "Stop turn")
        }
        work.cancel(); await work.value
        pass("stop-before-validate")
    }
    static func suspendedFences() async throws {
        for turn in [false, true] {
            for label in ["refresh-during-await", "ui-auth-during-await", "request-edit-during-await", "delete-during-await",
                          "key-edit-during-await", "primary-epoch-during-await", "stop-during-await"] {
                let base = seed(label + (turn ? "-turn" : "-chat"))
                let provider = configure(base)
                let gate = ScopeReturnGate()
                ScopeReturnGates.shared.arm(gate, id: base.providerInstanceId)
                let work = Task { @MainActor in
                    if turn { return await provider.turnCompactionContext!.validate() }
                    return await provider.chatAPIContext!.validate()
                }
                await gate.waitForArrival()
                check(await gate.producedSnapshot(), label + " actual snapshot finished")
                switch label {
                case "refresh-during-await":
                    ProviderConfigStore.shared.entries[base.id] = try edit(base, model: ["displayName": "New catalog name"],
                        overrides: ["displayName": "Alias"], fields: ["uuid": "new-uuid", "userModifiedAt": 98765.0])
                case "ui-auth-during-await": ProviderConfigStore.shared.authRevision += 1
                case "request-edit-during-await":
                    ProviderConfigStore.shared.entries[base.id] = try edit(base, overrides: ["temperature": 0.1])
                case "delete-during-await": ProviderConfigStore.shared.entries[base.id] = nil
                case "key-edit-during-await": ProviderMultiKeyManager.shared.put([], id: base.providerInstanceId)
                case "primary-epoch-during-await": ProviderMultiKeyManager.shared.invalidatePrimaryKey(for: base.providerInstanceId)
                default: work.cancel()
                }
                await gate.release()
                check(await work.value == (label == "refresh-during-await" || label == "ui-auth-during-await"), label + (turn ? " turn" : " chat"))
                pass(label + (turn ? "-turn" : "-chat"))
            }
        }
    }
    static func fixedPaths() async throws {
        for mode in [ProviderChatAPIMode?.none, .some(.chatCompletions), .some(.responses)] {
            let base = seed("fixed-" + (mode?.rawValue ?? "legacy"))
            let provider = configure(base, mode: mode)
            if let mode {
                check(provider.chatAPIContext?.initial == (mode == .responses ? .responses : .chatCompletions), "manual starts on selected route")
                check(await provider.chatAPIContext?.validate() == true, "manual credential validated")
            } else { check(provider.chatAPIContext == nil, "legacy remains fixed") }
            check(await provider.turnCompactionContext!.validate(), "fixed/legacy initial turn")
            ProviderConfigStore.shared.entries[base.id] = try edit(base, overrides: ["displayName": "Alias"])
            check(await provider.turnCompactionContext!.validate(), "fixed/legacy rename preserved")
            ProviderConfigStore.shared.entries[base.id] = try edit(base, overrides: ["topP": 0.5])
            check(await provider.turnCompactionContext!.validate() == false, "fixed/legacy request edit rejected")
            pass("fixed-" + (mode?.rawValue ?? "legacy"))
        }
    }
    static func main() async throws {
        try await positives()
        try await negatives()
        await stateFences()
        try await suspendedFences()
        try await fixedPaths()
        print("MODEL_ENTRY_SCOPE_RECEIPT cases=\(cases) assertions=\(assertions)")
    }
}
