// Synthetic provider types only; persistence below uses the production
// Codable fields, extras helpers, SQL schema/bind/load and instance loops.
import Foundation
import SQLite3

enum ProviderType: String, Codable, Hashable, Sendable {
    case anthropic, openAI, openAIResponses, workBuddy, traeCN, unsupported
    var isDomesticSubscription: Bool { self == .workBuddy || self == .traeCN }
    static func decoded(_ raw: String) -> Self { Self(rawValue:raw) ?? .unsupported }
}
enum ProviderCredential: String, Codable, Hashable, Sendable { case apiKey, oauth }
enum ProviderChatAPIError: Error { case scopeChanged }
struct AppLogger {
    let category: String
    func error(_ text: String) {}
    func info(_ text: String) {}
}
let logger = AppLogger(category:"fixture")
// PRODUCTION_INSTANCE
// PRODUCTION_EXTRAS

final class MaskFixtureDB {
    var db: OpaquePointer?
    init(path: String) {
        precondition(sqlite3_open(path,&db)==SQLITE_OK)
        precondition(sqlite3_exec(db,"PRAGMA busy_timeout=2000",nil,nil,nil)==SQLITE_OK)
    }
    func close() { if let db { precondition(sqlite3_close(db)==SQLITE_OK);self.db=nil } }
    deinit { if let db { sqlite3_close(db) } }
    func create() {
        let schema = """
// PRODUCTION_SCHEMA
        """
        precondition(sqlite3_exec(db,schema,nil,nil,nil)==SQLITE_OK)
    }
    struct Config { var instances:[ProviderInstance] }
    func write(_ values:[ProviderInstance], at now: Double) -> Int {
        let config=Config(instances:values)
        let storedInst=Dictionary(uniqueKeysWithValues:loadAllInstanceRows().map{($0["id"] as! String,$0)})
        var instChanged=0
// PRODUCTION_BULK_INSTANCE_LOOP
        return instChanged
    }
    func hydrate() -> [ProviderInstance] {
        let instanceRows=loadAllInstanceRows()
        var instances:[ProviderInstance]=[]
// PRODUCTION_HYDRATE_INSTANCE_LOOP
        return instances
    }
// PRODUCTION_DB_METHODS
}

@MainActor final class MaskActionStore {
    var rows:[String:ProviderInstance]=[:]
    var writes=0
    var afterWrite:(@MainActor ()->Void)?
    var journal:[ProviderInstance]=[]
    func instance(for id:String)->ProviderInstance?{rows[id]}
    func updateInstance(_ instance:ProviderInstance){rows[instance.id]=instance;writes+=1;journal.append(instance);afterWrite?()}
}
@MainActor final class MaskActionHarness {
    var instanceId:String
    let store:MaskActionStore
    init(id:String,store:MaskActionStore){self.instanceId=id;self.store=store}
// PRODUCTION_UI_ACTION
}
