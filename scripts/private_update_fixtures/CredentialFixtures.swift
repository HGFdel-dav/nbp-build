// Exact production authorization helper; all credentials and responses synthetic.
// No SecItem calls, real EnvVarStore, live GitHub, or consent record fixture.
import Foundation

@MainActor
struct PrivateUpdateCredentialFixtures {
    static func run() throws {
        let store = EnvVarStore.shared
        let auth = PrivateUpdateAuthorization.self
        func fails(_ label: String, _ action: () throws -> Void) {
            do { try action(); fatalError("accepted forbidden state: " + label) } catch {}
        }
        func user(_ login: String = "Niubiprass", _ id: Int = 7) -> Data {
            Data("{\"id\":\(id),\"login\":\"\(login)\"}".utf8)
        }
        func repo(_ isPrivate: Bool = true, _ id: Int64 = 1_392_495_730,
                  _ name: String = "Niubiprass/OpenMinis", _ pull: Bool = true) -> Data {
            Data("{\"id\":\(id),\"full_name\":\"\(name)\",\"private\":\(isPrivate),\"permissions\":{\"pull\":\(pull)}}".utf8)
        }
        defer { UserDefaults.standard.removeVolatileDomain(forName: UserDefaults.argumentDomain) }
        store.configure(ids: [])
        fails("missing") { _ = try auth.snapshot() }
        store.configure(enabled: false)
        fails("disabled") { _ = try auth.snapshot() }
        store.configure(ids: ["a", "b"])
        fails("duplicate even if only one enabled") { _ = try auth.snapshot() }
        store.enabledIDs = ["a"]
        fails("duplicate with one disabled") { _ = try auth.snapshot() }
        for value in [nil, "", "fixture\n", "fixture value", String(repeating: "x", count: 4097)] as [String?] {
            store.configure(token: value)
            fails("invalid value") { _ = try auth.snapshot() }
        }
        // New experience: usable stored credential is sufficient, with no consent
        // setup, migration call, special toggle, or Keychain consent readback.
        store.configure(revision: "fixture-r1")
        let first = try auth.snapshot()
        assert(first.entryID == "fixture-entry" && first.credentialRevision == "fixture-r1")
        assert(first.description == "<private-update-credential redacted>")
        fails("unverified release") { _ = try auth.apiRequest(.release, using: first) }
        try auth.acceptValidation(userData: user(), repositoryData: repo(), for: first)
        try auth.requireCurrent(first, verified: true)
        let request = try auth.apiRequest(.release, using: first)
        assert(request.url == PrivateUpdateURLPolicy.releaseAPI)
        assert(request.value(forHTTPHeaderField: "Authorization") == "Bearer fixture-not-a-github-secret")
        assert(!request.url!.absoluteString.contains(first.token))
        // An unchanged foreground refresh must not cancel a good background transfer.
        var invalidations = 0
        auth.onInvalidated = { invalidations += 1 }
        auth.refresh()
        assert(invalidations == 0)
        // Revision catches A->B->A / OFF->ON even when token bytes match again.
        store.configure(revision: "fixture-r2")
        auth.refresh()
        assert(invalidations == 1)
        fails("old generation") { try auth.requireCurrent(first, verified: true) }
        let changed = try auth.snapshot()
        assert(changed.generation != first.generation)
        fails("new generation not validated") { try auth.requireCurrent(changed, verified: true) }
        // External value replacement without a revision is caught by fingerprint.
        store.values["GITHUB_TOKEN"] = "fixture-replacement"
        fails("fingerprint changed") { try auth.requireCurrent(changed) }
        let replacement = try auth.snapshot()
        store.entries = [EnvVarStore.Entry(id: "new-entry", key: "GITHUB_TOKEN")]
        store.enabledIDs = ["new-entry"]
        fails("entry ID changed") { try auth.requireCurrent(replacement) }
        let current = try auth.snapshot()
        store.enabledIDs = []
        fails("disabled existing context") { try auth.requireCurrent(current) }
        // Every server-side gate still fails closed and invalidates the context.
        let badResponses: [(Data, Data)] = [
            (user("other"), repo()), (user("Niubiprass", 0), repo()),
            (user(), repo(false)), (user(), repo(true, 99)),
            (user(), repo(true, 1_392_495_730, "other/OpenMinis")),
            (user(), repo(true, 1_392_495_730, "Niubiprass/OpenMinis", false)),
            (Data("bad".utf8), repo())
        ]
        for (u, r) in badResponses {
            store.configure()
            let context = try auth.snapshot()
            fails("wrong account/public/wrong repo/no permission") {
                try auth.acceptValidation(userData: u, repositoryData: r, for: context)
            }
            fails("failed validation invalidates") { try auth.requireCurrent(context) }
        }
        store.configure()
        let pinned = try auth.snapshot()
        try auth.acceptValidation(userData: user(), repositoryData: repo(), for: pinned)
        fails("account ID changes within generation") {
            try auth.acceptValidation(userData: user("Niubiprass", 8), repositoryData: repo(), for: pinned)
        }
        auth.onInvalidated = nil
        print("PASS: exact credential helper, no extra consent; missing/disabled/duplicate/invalid/revision/fingerprint/entry/account/private/ID/pull negative fixtures")
    }
}
