@main struct ProviderPagesPerfFixture {
    @MainActor static func until(_ name:String,_ check:()->Bool) async {
        let end=Date().addingTimeInterval(8)
        while Date()<end { if check(){return};try? await Task.sleep(nanoseconds:1_000_000) }
        fatalError(name)
    }
    @MainActor static func main() async {
        var assertions=0
        func check(_ value:Bool){precondition(value,"provider pages regression");assertions+=1}
        var state=ProviderDisplayChangeSet()
        check(state.version(for:"A")==0 && state.version(for:"B")==0)
        state.insert("A");let a=state.version(for:"A")
        check(a>0 && state.version(for:"B")==0)
        for _ in 0..<1000 {state.insert("A")}
        state.insert("B")
        check(state.take()==["A","B"] && state.take().isEmpty)
        let b=state.version(for:"B");state.insert("A")
        check(state.version(for:"B")==b && state.version(for:"A")>a)
        state.insert(nil);state.insert("B")
        check(state.take()==[nil] && state.version(for:"A")>a && state.version(for:"C")>0)
        var legacy=0;var notices:[String?]=[]
        let name=Notification.Name("fixture.scoped")
        let relay=ProviderDisplayChangeRelay(name:name){legacy+=1}
        let sub=NotificationCenter.default.publisher(for:name).sink{notices.append($0.object as? String)}
        for _ in 0..<1000 {relay.enqueue("A")}
        relay.enqueue("B")
        check(legacy==0 && relay.version(for:"A")>0 && relay.version(for:"C")==0)
        await until("notification coalescing failed"){legacy==1 && notices.count==2}
        check(Set(notices.compactMap{$0})==Set(["A","B"]))
        notices=[];relay.enqueue("A");relay.enqueue(nil);relay.enqueue("B")
        await until("global invalidation missing"){legacy==2 && notices.count==1}
        check(notices[0]==nil);sub.cancel()

        let detail=DetailSnapshotHarness();var emissions=0
        let displaySub=detail.$snapshot.dropFirst().sink{_ in emissions+=1}
        var info=ProviderQuotaService.QuotaInfo(displayText:"余额 $9",highlighted:false,kind:.balance,amountUSD:9)
        info.observedAt=Date(timeIntervalSince1970:1)
        var row=ProviderQuotaService.KeyQuota(id:"key-A",title:"main",badge:"主",masked:"synthetic",isMain:true,info:info)
        let old=DetailSnapshotHarness.Snapshot(rows:[row],enabled:false,usage:["main":"same"])
        detail.publish(old);check(emissions==1)
        row.info?.observedAt=Date(timeIntervalSince1970:2);row.queriedAt=Date()
        detail.publish(.init(rows:[row],enabled:false,usage:["main":"same"]))
        check(emissions==1 && detail.row(for:"key-A")?.info?.observedAt==Date(timeIntervalSince1970:2))
        row.info?.secondaryText="另一额度 $2";detail.publish(.init(rows:[row],enabled:false,usage:["main":"same"]))
        check(emissions==2)
        row.info=ProviderQuotaService.QuotaInfo(displayText:"余额 $9",highlighted:true,kind:.balance,amountUSD:9,secondaryText:"另一额度 $2");detail.publish(.init(rows:[row],enabled:false,usage:["main":"same"]))
        check(emissions==3)
        row.failureNote="fixture failure";row.info=nil;detail.publish(.init(rows:[row],enabled:false,usage:["main":"same"]))
        check(emissions==4 && detail.snapshot.rows[0].isUnavailable)
        detail.publish(.init());check(emissions==5 && detail.row(for:"key-A")==nil);displaySub.cancel()

        let pa=ProviderInstance(id:"A"),pb=ProviderInstance(id:"B")
        func entries(_ id:String)->[ModelEntry]{
            [.init(providerInstanceId:id,baseModel:.init(id:"older",displayName:"old",contextWindow:100)),
             .init(providerInstanceId:id,baseModel:.init(id:"newer",displayName:"new",contextWindow:200))]
        }
        let ea=entries("A"),eb=entries("B");let store=ProviderConfigStore.shared
        store.instances=["A":pa,"B":pb];store.config.modelEntries=ea+eb
        let loader=ProviderDetailDisplayLoader();let reads=FixturePricingReads.shared
        loader.project(for:pa,entries:ea,pricingRevision:0)
        await until("initial display failed"){loader.snapshot.ready}
        check(loader.snapshot.entries.map{$0.baseModel.id}==["newer","older"] && loader.snapshot.siteRate==7.5)
        let count=reads.counts().0
        for _ in 0..<1000 {loader.project(for:pa,entries:ea,pricingRevision:0)}
        for _ in 0..<6 {await Task.yield()}
        check(reads.counts().0==count)
        ProviderPricingService.shared.versions["A"]=1;reads.set(9,id:"A")
        loader.project(for:pa,entries:ea,pricingRevision:1)
        await until("price change ignored"){loader.snapshot.siteRate==9}
        check(loader.snapshot.entries.count==2)
        reads.block();loader.project(for:pa,entries:ea,pricingRevision:1,force:true)
        await until("worker not paused"){reads.counts().0==count+2}
        loader.cancel();loader.project(for:pb,entries:eb,pricingRevision:0)
        for _ in 0..<200 {loader.project(for:pb,entries:eb,pricingRevision:0)}
        check(reads.counts().0==count+2 && !loader.snapshot.ready)
        reads.release()
        await until("new scope did not resume"){loader.snapshot.ready && loader.snapshot.entries.first?.providerInstanceId=="B"}
        check(loader.snapshot.siteRate==8.5 && reads.counts().0==count+3)
        reads.block();loader.project(for:pb,entries:eb,pricingRevision:0,force:true)
        await until("second worker not paused"){reads.counts().0==count+4}
        loader.cancel();reads.release()
        await until("cancelled worker did not finish"){reads.counts().1==count+4 && loader.task==nil}
        check(!loader.snapshot.ready && loader.snapshot.entries.isEmpty)
        // Changes before the UI's observer runs must still reject a late result.
        for mutation in 0..<3 {
            store.instances["A"]=pa;store.config.modelEntries=ea+eb
            ProviderPricingService.shared.versions["A"]=1
            loader.cancel();let began=reads.counts().0;reads.block()
            loader.project(for:pa,entries:ea,pricingRevision:1)
            await until("scope test worker not held"){reads.counts().0==began+1}
            switch mutation {
            case 0: store.instances.removeValue(forKey:"A")
            case 1: store.config.modelEntries=eb
            default: ProviderPricingService.shared.versions["A"]=2
            }
            reads.release();await until("scope test did not settle"){loader.task==nil}
            check(!loader.snapshot.ready && loader.snapshot.entries.isEmpty)
        }
        check(await ProviderDetailDisplayLoader.hasCachedPricing(for:"A"))
        print("PROVIDER_PAGES_NATIVE_PASS assertions=\(assertions) live_network=false catalog_and_store=mock ui_runtime=false")
    }
}
