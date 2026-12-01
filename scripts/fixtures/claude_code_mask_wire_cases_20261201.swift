@main struct ClaudeCodeMaskWireFixture {
    static func main() throws {
        var checks = 0
        func require(_ condition: @autoclosure () -> Bool) {
            precondition(condition(), "Claude Code request compatibility failed")
            checks += 1
        }
        let prefix = "You are Claude Code, Anthropic's official CLI for Claude."
        func encoded(_ provider: AnthropicProvider, prompt: String?) throws -> [String:Any] {
            let body = FixtureRequest(system:provider.resolveSystemPrompt(prompt))
            let request = try FixtureEndpoint().request(apiKey:"fixture-not-a-real-key",version:"2023-06-01",method:.post,params:body,betaHeaders:provider.betaHeaders)
            require(request.url?.absoluteString == "https://fixture.invalid/v1/messages")
            if !provider.isClaudeCode { require(request.value(forHTTPHeaderField:"anthropic-beta") == nil) }
            return try JSONSerialization.jsonObject(with:request.httpBody!) as! [String:Any]
        }
        let ordinary = AnthropicProvider(apiKey:"fixture-not-a-real-key")
        require(!ordinary.claudeCodeClientMask && !ordinary.isClaudeCode && ordinary.betaHeaders == nil)
        let emptyBody = try encoded(ordinary,prompt:nil)
        require(emptyBody["system"] == nil)
        let prompts: [String?] = [nil,""," ","保持原有系统指令\n工具照常工作","first\r\nsecond\t\"quoted\"",prefix]
        for text in prompts {
            let off = AnthropicProvider(apiKey:"fixture-not-a-real-key",basePath:"https://fixture.invalid/v1/",customUserAgent:"fixture-agent")
            let on = AnthropicProvider(apiKey:"fixture-not-a-real-key",basePath:"https://fixture.invalid/v1/",customUserAgent:"fixture-agent",claudeCodeClientMask:true)
            let record = FixtureRecords.shared.last()
            require(record.basePath == "https://fixture.invalid" && record.userAgent == "fixture-agent" && record.beta == nil && record.auth == "api")
            require(!on.isClaudeCode && on.claudeCodeClientMask && on.betaHeaders == nil)
            let before = try encoded(off,prompt:text)
            let after = try encoded(on,prompt:text)
            let blocks = after["system"] as? [[String:Any]]
            require(blocks != nil)
            require(blocks?.first?["type"] as? String == "text")
            require(blocks?.first?["text"] as? String == prefix)
            require(blocks?.first?["cache_control"] == nil)
            if let text, !text.isEmpty {
                require(blocks?.count == 2)
                require(blocks?[1]["text"] as? String == text)
                require((blocks?[1]["cache_control"] as? [String:String])?["type"] == "ephemeral")
                let old = before["system"] as? [[String:Any]]
                require(old?.count == 1 && old?.first?["text"] as? String == text)
                require(NSDictionary(dictionary:old![0]).isEqual(to:blocks![1]))
            } else {
                require(blocks?.count == 1 && before["system"] == nil)
            }
            var oldNonSystem = before;oldNonSystem.removeValue(forKey:"system")
            var newNonSystem = after;newNonSystem.removeValue(forKey:"system")
            require(NSDictionary(dictionary:oldNonSystem).isEqual(to:newNonSystem))
            let again = try encoded(on,prompt:text)
            require(NSDictionary(dictionary:after).isEqual(to:again))
        }
        let manual = AnthropicProvider(manualToken:"fixture-manual",customUserAgent:"keep-manual")
        require(!manual.claudeCodeClientMask && !manual.isClaudeCode && manual.betaHeaders == nil)
        let manualBody = try encoded(manual,prompt:"manual-system")
        require((manualBody["system"] as? [[String:Any]])?.first?["text"] as? String == "manual-system")
        let verbatim = AnthropicProvider(apiKey:"fixture",basePath:"https://fixture.invalid/anthropic",appendV1Suffix:false,claudeCodeClientMask:true)
        require(!verbatim.isOfficialAnthropicEndpoint && FixtureRecords.shared.last().basePath == "https://fixture.invalid/anthropic")
        if ProcessInfo.processInfo.arguments.contains("--oauth-configured") {
            let oauth = AnthropicProvider(oauthTokenProvider:{ "fixture-unused-oauth" })
            require(oauth.isClaudeCode && !oauth.claudeCodeClientMask)
            require(oauth.betaHeaders == ["oauth-2025-04-20"])
            let body = try encoded(oauth,prompt:"keep-oauth-system")
            let blocks = body["system"] as! [[String:Any]]
            require(blocks.count == 2 && blocks[0]["text"] as? String == "fixture-oauth-prefix")
            require(blocks[1]["text"] as? String == "keep-oauth-system")
        }
        print("CLAUDE_CODE_MASK_WIRE_PASS assertions=\(checks) real_sdk_system_codec=true live_network=false")
    }
}
