@main struct ChatFormatInlineFixture {
    @MainActor static func main() {
        var checks = 0
        @MainActor func require(_ condition: @autoclosure () -> Bool) {
            precondition(condition(), "inline format production action failed")
            checks += 1
        }
        @MainActor func make(_ instance: ProviderInstance = ProviderInstance(id:"fixture-A")) -> FormatActionHarness {
            let store = FormatFixtureStore()
            store.rows[instance.id] = instance
            return FormatActionHarness(instanceId: instance.id, store: store)
        }
        let choices = ProviderChatAPIMode.allCases
        require(choices.count == 3)
        // Opening/closing is UI-only, including legacy nil preference fallbacks.
        for type in [TestProviderType.openAI, .openAIResponses] {
            var value = ProviderInstance(id:"fixture-A"); value.providerType = type
            let h = make(value)
            h.toggleChatFormatOptions(instanceID:value.id)
            require(h.chatFormatSelection.expandedInstanceID == value.id)
            require(h.store.writes == 0 && h.store.rows[value.id] == value)
            h.selectChatFormat(type == .openAIResponses ? .responses : .chatCompletions, instanceID:value.id)
            require(h.store.writes == 0 && h.store.rows[value.id]?.chatAPIFormatMode == nil)
            require(h.chatFormatSelection.expandedInstanceID == nil)
        }
        for from in choices {
            for to in choices {
                var value = ProviderInstance(id:"fixture-A")
                value.chatAPIFormatMode = from
                value.providerType = from == .responses ? .openAIResponses : .openAI
                let h = make(value)
                h.toggleChatFormatOptions(instanceID:value.id)
                require(h.store.writes == 0)
                h.selectChatFormat(to, instanceID:value.id)
                require(h.store.writes == (from == to ? 0 : 1))
                require(h.store.invalidations == h.store.writes)
                var expected = value; expected.chatAPIFormatMode = to
                expected.providerType = to == .responses ? .openAIResponses : .openAI
                require(h.store.rows[value.id] == expected)
                require(h.chatFormatSelection.expandedInstanceID == nil)
            }
        }
        for mask in [false, true] {
            for to in choices {
                var value=ProviderInstance(id:"fixture-mask")
                value.codexClientMask=mask
                value.providerType=to == .responses ? .openAI : .openAIResponses
                let h=make(value)
                h.toggleChatFormatOptions(instanceID:value.id)
                h.selectChatFormat(to,instanceID:value.id)
                require(h.store.writes==1 && h.store.rows[value.id]?.codexClientMask==mask)
            }
        }
        for reason in ["cancel","disappear","instance_changed","instance_removed","scope_changed"] {
            let h = make(); h.toggleChatFormatOptions(instanceID:h.instanceId)
            h.closeChatFormatOptions(reason:reason)
            h.selectChatFormat(.automatic, instanceID:h.instanceId)
            require(h.store.writes == 0 && h.chatFormatSelection.expandedInstanceID == nil)
        }
        let collapsed = make()
        collapsed.toggleChatFormatOptions(instanceID:collapsed.instanceId)
        collapsed.toggleChatFormatOptions(instanceID:collapsed.instanceId)
        collapsed.selectChatFormat(.automatic, instanceID:collapsed.instanceId)
        require(collapsed.store.writes == 0)
        let unopened = make(); unopened.selectChatFormat(.automatic, instanceID:unopened.instanceId)
        require(unopened.store.writes == 0)
        // A concurrent update must survive: the action re-reads, never captures the old row.
        let fresh = make(); fresh.toggleChatFormatOptions(instanceID:fresh.instanceId)
        var latest = fresh.store.rows[fresh.instanceId]!
        latest.label="updated";latest.customBaseURL="https://new.fixture.invalid"
        latest.customUserAgent="new-agent";latest.codexClientMask=false
        latest.azureMode=true;latest.appendV1Suffix=false;latest.isEnabled=false
        latest.imageEndpointResolved="new-cache"
        fresh.store.rows[latest.id]=latest
        fresh.selectChatFormat(.chatCompletions, instanceID:latest.id)
        latest.chatAPIFormatMode = .chatCompletions;latest.providerType = .openAI
        require(fresh.store.rows[latest.id] == latest && fresh.store.writes == 1)
        // Same-value check also uses the latest value, not the originally shown row.
        let same = make();same.toggleChatFormatOptions(instanceID:same.instanceId)
        same.store.rows[same.instanceId]?.chatAPIFormatMode = .automatic
        same.store.rows[same.instanceId]?.providerType = .openAI
        same.selectChatFormat(.automatic, instanceID:same.instanceId)
        require(same.store.writes == 0)
        // Ticket consumed before publication; reentrant or late taps cannot apply twice.
        let twice=make();twice.toggleChatFormatOptions(instanceID:twice.instanceId)
        twice.store.afterWrite = { twice.selectChatFormat(.responses, instanceID:twice.instanceId) }
        twice.selectChatFormat(.automatic, instanceID:twice.instanceId)
        twice.store.afterWrite=nil
        require(twice.store.writes==1 && twice.store.rows[twice.instanceId]?.chatAPIFormatMode == .automatic)
        twice.store.rows[twice.instanceId]?.chatAPIFormatMode = .responses
        twice.store.rows[twice.instanceId]?.providerType = .openAIResponses
        twice.selectChatFormat(.automatic, instanceID:twice.instanceId)
        require(twice.store.writes==1 && twice.store.rows[twice.instanceId]?.chatAPIFormatMode == .responses)
        let removed=make();removed.toggleChatFormatOptions(instanceID:removed.instanceId)
        removed.store.rows.removeValue(forKey:removed.instanceId)
        removed.selectChatFormat(.automatic, instanceID:removed.instanceId)
        require(removed.store.writes==0 && removed.store.rows.isEmpty && removed.chatFormatSelection.expandedInstanceID==nil)
        for badType in [TestProviderType.anthropic,.workBuddy] {
            let h=make();h.toggleChatFormatOptions(instanceID:h.instanceId)
            h.store.rows[h.instanceId]?.providerType=badType
            h.selectChatFormat(.automatic, instanceID:h.instanceId)
            require(h.store.writes==0 && h.store.rows[h.instanceId]?.providerType==badType)
        }
        let oauth=make();oauth.toggleChatFormatOptions(instanceID:oauth.instanceId)
        oauth.store.rows[oauth.instanceId]?.credentialType = .oauth
        oauth.selectChatFormat(.automatic, instanceID:oauth.instanceId)
        require(oauth.store.writes==0)
        let moved=make();moved.toggleChatFormatOptions(instanceID:moved.instanceId)
        moved.instanceId="fixture-B";moved.store.rows["fixture-B"]=ProviderInstance(id:"fixture-B")
        moved.selectChatFormat(.automatic,instanceID:"fixture-A")
        require(moved.store.writes==0 && moved.chatFormatSelection.expandedInstanceID==nil)
        let mismatched=make();mismatched.toggleChatFormatOptions(instanceID:mismatched.instanceId)
        mismatched.store.rows[mismatched.instanceId]=ProviderInstance(id:"fixture-B")
        mismatched.selectChatFormat(.automatic,instanceID:mismatched.instanceId)
        require(mismatched.store.writes==0)
        require(!FormatFixtureLog.lines.contains { $0.contains("fixture.invalid") || $0.contains("new-agent") })
        print("CHAT_FORMAT_INLINE_NATIVE_PASS assertions=\(checks) synthetic_store=true native_ui=false")
    }
}
