// Production policy & URL predicate are prepended verbatim by the runner.
typealias P = BrowserHumanWindowPolicy
let other: P.Node = (0, UUID(), nil)
let site: P.Node = (1, UUID(), nil)
let auth: P.Node = (2, UUID(), site.life)
let nested: P.Node = (3, UUID(), auth.life)
let reused: P.Node = (1, UUID(), nil)
let live = [other, site, auth, nested]
precondition(P.selection(afterClosing: auth, selected: 2, remaining: [other,site]) == 1)
precondition(P.selection(afterClosing: auth, selected: 0, remaining: [other,site]) == 0)
precondition(P.selection(afterClosing: nested, selected: 3, remaining: [other,site,auth]) == 2)
precondition(P.selection(afterClosing: auth, selected: 2, remaining: [other,reused]) == 0)
precondition(P.selection(afterClosing: auth, selected: 2, remaining: []) == 0)
precondition(P.visibleFamily(selected: 3, nodes: live, presented: true) == Set([site.life,auth.life,nested.life]))
precondition(P.visibleFamily(selected: 0, nodes: live, presented: true) == Set([other.life]))
precondition(P.visibleFamily(selected: 10, nodes: live, presented: true).isEmpty)
precondition(P.visibleFamily(selected: 2, nodes: live, presented: false).isEmpty)
precondition(P.visibleFamily(selected: 2, nodes: [other,reused,auth], presented: true) == Set([auth.life]))
precondition(Location.isConnectLocation(URL(string: "https://connect.linux.do/")))
precondition(Location.isConnectLocation(URL(string: "https://CONNECT.LINUX.DO:443/")))
for s in ["http://connect.linux.do/", "https://connect.linux.do:444/", "https://connect.linux.do.example.invalid/", "https://example.invalid/?next=connect.linux.do", "https://irrelevant@connect.linux.do/"] {
    precondition(!Location.isConnectLocation(URL(string:s)))
}
precondition(!Location.isConnectLocation(nil))
print("PASS: real window/foreground policy & top-level origin; no website or account used")
