@main struct ClaudeCodeMaskStorageFixture {
    @MainActor static func main() throws {
        var checks=0
        func require(_ yes:Bool){precondition(yes,"Claude Code persistence failed");checks+=1}
        func object(_ raw:String?) throws -> [String:Any] {
            guard let raw else{return [:]}
            return try JSONSerialization.jsonObject(with:Data(raw.utf8)) as! [String:Any]
        }
        func invalid(_ run:() throws->Void){do{try run();preconditionFailure("malformed accepted")}catch{checks+=1}}
        let encoder=JSONEncoder();encoder.outputFormatting=[.sortedKeys]
        let decoder=JSONDecoder()
        var a=ProviderInstance(id:"A",label:"fixture-A",providerType:.anthropic,credentialType:.apiKey,createdAt:Date(timeIntervalSince1970:100))
        let offData=try encoder.encode(a)
        require(!a.claudeCodeClientMask && !(String(decoding:offData,as:UTF8.self).contains("claudeCodeClientMask")))
        let legacy=try decoder.decode(ProviderInstance.self,from:offData)
        require(!legacy.claudeCodeClientMask)
        a.claudeCodeClientMask=true;a.codexClientMask=true
        let on=try decoder.decode(ProviderInstance.self,from:encoder.encode(a))
        require(on==a && on.claudeCodeClientMask && on.codexClientMask)
        var decodedOff=on;decodedOff.claudeCodeClientMask=false
        let off=try decoder.decode(ProviderInstance.self,from:encoder.encode(decodedOff))
        require(!off.claudeCodeClientMask && off.codexClientMask)
        let unknown="{ \"future\": {\"array\":[1,2,3]}, \"chatAPIFormatMode\":\"automatic\" }"
        require(try ProviderClaudeCodeMaskStorage.merging(legacy,into:unknown)==unknown)
        let withOn=try ProviderClaudeCodeMaskStorage.merging(a,into:unknown)
        require((try object(withOn))["claudeCodeClientMask"] as? Bool == true)
        require(try ProviderClaudeCodeMaskStorage.merging(a,into:withOn)==withOn)
        let withOff=try ProviderClaudeCodeMaskStorage.merging(off,into:withOn)
        require((try object(withOff))["claudeCodeClientMask"] as? Bool == false)
        require((try object(withOff))["future"] is [String:Any])
        require(try ProviderClaudeCodeMaskStorage.merging(off,into:withOff)==withOff)
        let mergedIncoming=try ProviderClaudeCodeMaskStorage.mergingInbound("{\"new\":2}",preserving:withOn)
        let inboundObject=try object(mergedIncoming)
        require(inboundObject["claudeCodeClientMask"] as? Bool == true && inboundObject["future"]==nil && inboundObject["new"] as? Int==2)
        let explicitOff="{ \"claudeCodeClientMask\": false, \"new\":3 }"
        require(try ProviderClaudeCodeMaskStorage.mergingInbound(explicitOff,preserving:withOn)==explicitOff)
        require(try ProviderClaudeCodeMaskStorage.importedFlag([:])==false)
        require(try ProviderClaudeCodeMaskStorage.importedFlag(["claudeCodeClientMask":true]))
        require(importFields(shareFields(on))?.claudeCodeClientMask==true)
        require(importFields(shareFields(off))?.claudeCodeClientMask==false)
        require(importFields([:])?.claudeCodeClientMask==false)
        require(importFields(["claudeCodeClientMask":"true"])==nil)
        require(try ProviderClaudeCodeMaskStorage.merging(legacy,into:nil)==nil)
        require(try ProviderClaudeCodeMaskStorage.mergingInbound(nil,preserving:nil)==nil)
        for bad in ["[]","not-json","{\"claudeCodeClientMask\":1}","{\"claudeCodeClientMask\":null}","{\"claudeCodeClientMask\":\"true\"}"] {
            invalid{_ = try ProviderClaudeCodeMaskStorage.applying(bad,to:a)}
            invalid{_ = try ProviderClaudeCodeMaskStorage.merging(a,into:bad)}
            invalid{_ = try ProviderClaudeCodeMaskStorage.mergingInbound(bad,preserving:withOn)}
        }
        invalid{_ = try ProviderClaudeCodeMaskStorage.importedFlag(["claudeCodeClientMask":1])}
        let temp=FileManager.default.temporaryDirectory.appendingPathComponent("claude-mask-"+UUID().uuidString,isDirectory:true)
        try FileManager.default.createDirectory(at:temp,withIntermediateDirectories:true)
        let file=temp.appendingPathComponent("providers.sqlite").path
        // Temporary test DB only; real account storage/Keychain is never opened.
        var db=MaskFixtureDB(path:file);db.create()
        require(db.write([a],at:10)==1)
        require(db.hydrate().first==a)
        require(db.write([a],at:20)==0) // same setting doesn't restamp row
        require(db.loadAllInstanceRows().first?["updated_at"] as? Double==10)
        db.close();db=MaskFixtureDB(path:file)
        require(db.hydrate().first?.claudeCodeClientMask==true) // genuine close/reopen
        var b=ProviderInstance(id:"B",label:"fixture-B",providerType:.anthropic,credentialType:.apiKey,createdAt:Date(timeIntervalSince1970:200))
        require(db.write([a,b],at:30)==1 && db.hydrate().count==2)
        require(db.hydrate().first(where:{$0.id=="B"})?.claudeCodeClientMask==false)
        a.claudeCodeClientMask=false;require(db.write([a,b],at:40)==1)
        db.close();db=MaskFixtureDB(path:file)
        require(db.hydrate().first(where:{$0.id=="A"})?.claudeCodeClientMask==false)
        let stored=db.loadAllInstanceRows().first(where:{$0["id"] as? String=="A"})!
        require((try object(stored["extras_json"] as? String))["claudeCodeClientMask"] as? Bool==false)
        func inbound(_ extras:String?,at:Double)->Bool {
            db.upsertInstanceFromInbound(id:"A",label:"inbound-A",providerType:"anthropic",credentialType:"apiKey",customBaseURL:nil,appendV1Suffix:true,imageEndpointMode:"auto",imageEndpointResolved:nil,isEnabled:true,sortOrder:0,secretBlob:nil,secretKind:nil,secretUpdatedAt:nil,createdAt:100,updatedAt:at,extrasJson:extras,customUserAgent:nil,codexClientMask:nil)
        }
        require(inbound("{\"claudeCodeClientMask\":true,\"future\":[4]}",at:50))
        require(db.hydrate().first(where:{$0.id=="A"})?.claudeCodeClientMask==true)
        require(inbound(nil,at:60)) // old peer with no extras cannot clear the setting
        require(db.hydrate().first(where:{$0.id=="A"})?.claudeCodeClientMask==true)
        require(!inbound("{\"claudeCodeClientMask\":false}",at:59))
        require(inbound("{\"claudeCodeClientMask\":false}",at:70))
        require(db.hydrate().first(where:{$0.id=="A"})?.claudeCodeClientMask==false)
        require(!inbound("{\"claudeCodeClientMask\":\"yes\"}",at:80))
        require(db.loadAllInstanceRows().first(where:{$0["id"] as? String=="A"})?["updated_at"] as? Double==70)
        let badStored="{\"claudeCodeClientMask\":\"malformed\",\"future\":7}"
        let seedBad="UPDATE provider_instances SET extras_json='\(badStored)' WHERE id='A'"
        require(sqlite3_exec(db.db,seedBad,nil,nil,nil)==SQLITE_OK)
        require(db.write([a,b],at:90)==0)
        require(db.loadAllInstanceRows().first(where:{$0["id"] as? String=="A"})?["extras_json"] as? String==badStored)
        require(!inbound(nil,at:90)) // missing key cannot erase malformed local data
        require(inbound("{\"claudeCodeClientMask\":false}",at:91)) // explicit valid peer may repair it
        // Actual UI action reads the latest full instance; mutate unrelated fields meanwhile.
        let store=MaskActionStore();store.rows["B"]=b;let action=MaskActionHarness(id:"B",store:store)
        b.customBaseURL="https://fixture.invalid/new";b.customUserAgent="keep-UA";b.codexClientMask=true
        store.rows["B"]=b;action.setClaudeCodeClientMask(true,instanceID:"B")
        b.claudeCodeClientMask=true
        require(store.rows["B"]==b && store.writes==1)
        action.setClaudeCodeClientMask(true,instanceID:"B");require(store.writes==1)
        action.setClaudeCodeClientMask(false,instanceID:"other");require(store.writes==1)
        action.setClaudeCodeClientMask(false,instanceID:"B");require(store.writes==2 && store.rows["B"]?.claudeCodeClientMask==false)
        store.rows["B"]?.providerType = .openAI
        action.setClaudeCodeClientMask(true,instanceID:"B");require(store.writes==2)
        store.rows["B"]=ProviderInstance(id:"B",label:"oauth",providerType:.anthropic,credentialType:.oauth)
        action.setClaudeCodeClientMask(true,instanceID:"B");require(store.writes==2)
        store.rows.removeValue(forKey:"B");action.setClaudeCodeClientMask(true,instanceID:"B");require(store.writes==2)
        db.close()
        print("CLAUDE_CODE_MASK_STORAGE_PASS checks=\(checks) actual_sqlite=true real_instance_codec=true live_accounts=false")
    }
}
