// Only platform/catalog/store dependencies are synthetic. Production relay,
// display equality, publication and background loader bodies are inserted verbatim.
import Foundation
import Combine

struct ProviderInstance: Equatable, Sendable { let id: String; var label = "fixture" }
struct FixtureModel: Equatable { let id: String; var displayName: String; var contextWindow: Int? }
struct ModelEntry: Equatable { let providerInstanceId: String; let baseModel: FixtureModel }
@MainActor final class ProviderConfigStore {
    static let shared = ProviderConfigStore()
    struct Config { var modelEntries: [ModelEntry] = [] }
    var config = Config()
    var instances: [String:ProviderInstance] = [:]
    func instance(for id: String) -> ProviderInstance? { instances[id] }
}
enum ModelsDevAPI { struct ReleaseIndex: Sendable {}; static func releaseIndex() -> ReleaseIndex? { nil } }
enum ModelReleaseIndex {
    static func rank(modelId: String, displayName: String, contextWindow: Int?, index: ModelsDevAPI.ReleaseIndex?) -> Int {
        precondition(!Thread.isMainThread, "model ranks must not be read in body/MainActor")
        return -(contextWindow ?? 0)
    }
}
enum TurnCost { static let usdToCny=7.3 }
final class FixturePricingReads: @unchecked Sendable {
    static let shared=FixturePricingReads()
    private let lock=NSLock()
    private let gate=DispatchSemaphore(value:0)
    private var blockNext=false
    private var arrivals=0, completions=0
    private var rates:[String:Double]=["A":7.5,"B":8.5]
    func block() { lock.lock();blockNext=true;lock.unlock() }
    func release() { gate.signal() }
    func set(_ rate: Double, id: String) { lock.lock();rates[id]=rate;lock.unlock() }
    func counts() -> (Int,Int) { lock.lock();defer{lock.unlock()};return (arrivals,completions) }
    func read(_ id: String) -> Double? {
        precondition(!Thread.isMainThread,"price disk/JSON seam must run off-main")
        lock.lock();arrivals+=1;let paused=blockNext;blockNext=false;let value=rates[id];lock.unlock()
        if paused { precondition(gate.wait(timeout:.now()+8) == .success) }
        lock.lock();completions+=1;lock.unlock()
        return value
    }
}
final class ProviderPricingService: @unchecked Sendable {
    static let shared=ProviderPricingService()
    struct Site { let exchangeRate: Double? }
    @MainActor var versions:[String:Int]=[:]
    @MainActor func displayRevision(for id:String) -> Int { versions[id] ?? 0 }
    func rateOverride(instanceId: String) -> Double? { precondition(!Thread.isMainThread);return nil }
    func pricing(for id:String) -> Site? { Site(exchangeRate:FixturePricingReads.shared.read(id)) }
    func summary(for id:String) -> Int? { precondition(!Thread.isMainThread);return 2 }
}
enum RelayQuotaProtocol { struct Reading {};struct Attempt {} }
final class ProviderQuotaService {
// PRODUCTION_QUOTA_TYPES
}

// PRODUCTION_DISPLAY_RELAY

@MainActor final class DetailSnapshotHarness: ObservableObject {
// PRODUCTION_SNAPSHOT
// PRODUCTION_SNAPSHOT_PUBLISH
}

// PRODUCTION_DETAIL_DISPLAY
