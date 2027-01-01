// Narrow assertions for verbatim production pure functions. No SwiftUI renderer.
@main struct AvatarUIPureChecks {
    static func main() throws {
        var checks: [[String: Any]] = []
        func expect(_ name: String, _ ok: Bool) {
            checks.append(["name": name, "passed": ok, "kind": "Foundation-runtime"])
        }
        let base = SoulFile(metadata: SoulMetadata(name: "Base", emoji: "🌟", style: "base-style", lang: "zh", icon: "🤖", userIcon: "🐱", profileRevisions: [.userIcon: 10]), body: "base body")
        var latest = base
        latest.metadata.name = "Latest"
        latest.metadata.emoji = "🌊"
        latest.metadata.style = "latest-style"
        latest.metadata.lang = "en"
        latest.metadata.icon = "🦉"
        latest.metadata.userIcon = "🐧"
        latest.metadata.profileRevisions[.userIcon] = 900
        latest.body = "latest body"
        let noEdits = ExtractedSoulSettingsView.mergedDraft(base, baseline: base, latest: latest)
        expect("unchanged_draft_returns_complete_latest", noEdits == latest)
        expect("unchanged_avatar_keeps_latest_revision", noEdits?.metadata.profileRevisions[.userIcon] == 900)
        var assistantOnly = base
        assistantOnly.metadata.name = "My assistant"
        let named = ExtractedSoulSettingsView.mergedDraft(assistantOnly, baseline: base, latest: latest)!
        expect("assistant_edit_preserves_latest_user_avatar", named.metadata.userIcon == latest.metadata.userIcon)
        expect("assistant_edit_preserves_latest_user_revision", named.metadata.profileRevisions[.userIcon] == 900)
        expect("assistant_edit_only_overwrites_edited_field", named.metadata.name == "My assistant" && named.metadata.style == latest.metadata.style && named.body == latest.body)
        for (label, value) in [("picture", fixtureImageURI), ("emoji", "🦊"), ("clear", "")] {
            var draft = base
            draft.metadata.userIcon = value
            let merged = ExtractedSoulSettingsView.mergedDraft(draft, baseline: base, latest: latest)!
            expect(label+"_applies_user_selection", merged.metadata.userIcon == value)
            expect(label+"_keeps_latest_assistant_fields", merged.metadata.name == latest.metadata.name && merged.metadata.emoji == latest.metadata.emoji && merged.metadata.style == latest.metadata.style && merged.metadata.lang == latest.metadata.lang && merged.metadata.icon == latest.metadata.icon)
            expect(label+"_keeps_latest_body", merged.body == latest.body)
            expect(label+"_gets_new_revision", (merged.metadata.profileRevisions[.userIcon] ?? 0) > 900)
        }
        for bad in ["plain text", "🐱🐧", "data:image/png;base64,broken"] {
            var draft = base
            draft.metadata.userIcon = bad
            expect("invalid_avatar_rejected_"+bad, ExtractedSoulSettingsView.mergedDraft(draft, baseline: base, latest: latest) == nil)
        }
        var allEdited = base
        allEdited.metadata.name = "Mine"
        allEdited.metadata.emoji = "🍀"
        allEdited.metadata.style = "mine-style"
        allEdited.metadata.lang = "auto"
        allEdited.metadata.icon = "🚀"
        allEdited.body = "my body"
        let all = ExtractedSoulSettingsView.mergedDraft(allEdited, baseline: base, latest: latest)!
        expect("changed_assistant_fields_win", all.metadata.name == "Mine" && all.metadata.emoji == "🍀" && all.metadata.style == "mine-style" && all.metadata.lang == "auto" && all.metadata.icon == "🚀")
        expect("changed_body_wins", all.body == "my body")
        expect("all_assistant_edits_keep_latest_avatar", all.metadata.userIcon == latest.metadata.userIcon && all.metadata.profileRevisions[.userIcon] == 900)
        for loading in [false, true] {
            for over in [false, true] {
                for changed in [false, true] {
                    let actual = ExtractedSoulSettingsView.canSaveDraft(isPickingImage: loading, bodyOverLimit: over, bodyChanged: changed)
                    expect("save_gate_loading_\(loading)_over_\(over)_changed_\(changed)", actual == (!loading && !(over && changed)))
                }
            }
        }
        expect("legacy_long_body_avatar_only_save_allowed", ExtractedSoulSettingsView.canSaveDraft(isPickingImage: false, bodyOverLimit: true, bodyChanged: false))
        expect("new_long_body_save_denied", !ExtractedSoulSettingsView.canSaveDraft(isPickingImage: false, bodyOverLimit: true, bodyChanged: true))
        var state = SoulIconSelectionState()
        expect("idle_does_not_commit_without_selection", !state.finish(state.generation))
        let cancelled = state.begin()
        state.cancel()
        expect("cancel_advances_generation", state.generation != cancelled)
        expect("cancel_clears_loading", !state.isLoading)
        expect("cancelled_callback_is_rejected", !state.finish(cancelled))
        let old = state.begin()
        let newer = state.begin()
        expect("new_selection_rejects_old_callback", !state.finish(old))
        expect("rejected_old_callback_keeps_new_loading", state.isLoading)
        expect("new_selection_finishes_once", state.finish(newer))
        expect("finish_clears_loading", !state.isLoading)
        expect("duplicate_completion_rejected", !state.finish(newer))
        var user = SoulIconSelectionState()
        var assistant = SoulIconSelectionState()
        let u = user.begin()
        let a = assistant.begin()
        user.cancel()
        expect("two_channels_user_cancel_keeps_assistant_loading", assistant.isLoading)
        expect("two_channels_user_old_callback_rejected", !user.finish(u))
        expect("two_channels_assistant_callback_accepted", assistant.finish(a))
        let u2 = user.begin()
        assistant.cancel()
        expect("two_channels_assistant_cancel_keeps_user_loading", user.isLoading)
        expect("two_channels_user_callback_accepted", user.finish(u2))
        var latestClear = latest
        latestClear.metadata.userIcon = ""
        latestClear.metadata.profileRevisions[.userIcon] = 901
        expect("untouched_draft_keeps_latest_clear_tombstone", ExtractedSoulSettingsView.mergedDraft(base, baseline: base, latest: latestClear) == latestClear)
        let passed = checks.filter { $0["passed"] as? Bool == true }.count
        let result: [String: Any] = ["passed": passed, "failed": checks.count-passed, "total": checks.count, "checks": checks]
        let encoded = try JSONSerialization.data(withJSONObject: result, options: [.prettyPrinted, .sortedKeys])
        print(String(data: encoded, encoding: .utf8)!)
        if passed != checks.count { exit(1) }
    }
}
