// Fixture only: isolated memory log, no real AppLogger/device/Keychain/network.
struct AppLogger {
    let category: String
    init(category: String) { self.category = category }
    nonisolated(unsafe) private static var lines: [String] = []
    private static let lock = NSLock()
    static var messages: [String] { lock.lock(); defer { lock.unlock() }; return lines }
    private func log(_ text: String) { Self.lock.lock(); Self.lines.append(text); Self.lock.unlock() }
    func info(_ text: String) { log(text) }
    func warning(_ text: String) { log(text) }
    func error(_ text: String) { log(text) }
}
// BEGIN NATIVE TESTS
final class SingleRepoProtocol: URLProtocol, @unchecked Sendable {
    // Sequential tests; no concurrent mutation of these fixture controls.
    nonisolated(unsafe) static var mode = "normal"
    nonisolated(unsafe) static var seen: [String] = []
    static let ipa = Data("test".utf8)
    static let sha = SHA256.hash(data: ipa).map { String(format: "%02x", $0) }.joined()
    static var manifest: Data {
        let size = mode == "oversized-manifest" ? 1_073_741_825 : 4
        return Data("{\"build\":435,\"version\":\"1.16\",\"notes\":\"fixture\",\"ipa\":\"app.ipa\",\"sha256\":\"\(sha)\",\"size\":\(size)}".utf8)
    }
    static func cdn(_ name: String) -> String {
        "https://release-assets.githubusercontent.com/github-production-release-asset/1485508175/opaque?sig=fixture&se=2099-01-01T00:00:00Z&spr=https&rscd=attachment%3B%20filename%3D\(name)"
    }
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    func respond(_ status: Int, _ data: Data = Data(), _ headers: [String:String] = [:]) {
        let r = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: "HTTP/1.1", headerFields: headers)!
        client?.urlProtocol(self, didReceive: r, cacheStoragePolicy: .notAllowed)
        if !data.isEmpty { client?.urlProtocol(self, didLoad: data) }
        client?.urlProtocolDidFinishLoading(self)
    }
    override func startLoading() {
        precondition(request.value(forHTTPHeaderField: "Authorization") == nil)
        precondition(request.value(forHTTPHeaderField: "Cookie") == nil)
        let u = request.url!, path = u.path
        Self.seen.append((request.httpMethod ?? "GET") + " " + path)
        if u.host == "api.github.com" {
            precondition(path != "/user", "public updater queried an account")
            if path == "/repos/HGFdel-dav/nbp-build" {
                let privacy = Self.mode == "private" ? "true" : "false"
                let owner = Self.mode == "wrong-owner" ? "other" : "HGFdel-dav"
                let id = Self.mode == "wrong-id" ? 99 : 1485508175
                respond(200, Data("{\"id\":\(id),\"name\":\"nbp-build\",\"full_name\":\"HGFdel-dav/nbp-build\",\"private\":\(privacy),\"owner\":{\"login\":\"\(owner)\"}}".utf8)); return
            }
            if path.hasSuffix("/releases/tags/beta-latest") {
                let duplicate = Self.mode == "duplicate" ? ",{\"id\":19,\"name\":\"latest.json\",\"size\":\(Self.manifest.count),\"state\":\"uploaded\"}" : ""
                let oldIPA = ",{\"id\":16,\"name\":\"old-build434.ipa\",\"size\":4,\"state\":\"uploaded\"}"
                let body = "{\"id\":7,\"tag_name\":\"beta-latest\",\"draft\":false,\"assets\":[{\"id\":17,\"name\":\"latest.json\",\"size\":\(Self.manifest.count),\"state\":\"uploaded\"},{\"id\":18,\"name\":\"app.ipa\",\"size\":4,\"state\":\"uploaded\"}\(oldIPA)\(duplicate)]}"
                respond(200, Data(body.utf8)); return
            }
            if path.hasSuffix("/releases/assets/17") {
                respond(302, Data(), ["Location": Self.cdn("latest.json")]); return
            }
            if path.hasSuffix("/releases/assets/18") {
                precondition(request.httpMethod == "HEAD", "metadata check downloaded IPA bytes")
                if Self.mode == "head-fallback" { respond(405); return }
                respond(302, Data(), ["Location": Self.cdn("app.ipa")]); return
            }
            fatalError("unhandled fixed fixture endpoint")
        }
        if u.host == "github.com" {
            precondition(request.httpMethod == "HEAD" && path == "/HGFdel-dav/nbp-build/releases/download/beta-latest/app.ipa")
            respond(302, Data(), ["Location": Self.cdn("app.ipa")]); return
        }
        if u.host == "release-assets.githubusercontent.com" {
            let filename = URLComponents(url: u, resolvingAgainstBaseURL: false)?.queryItems?.first { $0.name == "rscd" }?.value ?? ""
            if request.httpMethod == "HEAD" { respond(200, Data(), ["Content-Length": "4"]); return }
            if Self.mode == "cdn-redirect" { respond(302, Data(), ["Location": "https://untrusted.invalid/never-follow"]); return }
            precondition(filename.contains("latest.json"), "check fetched IPA body")
            respond(200, Self.manifest); return
        }
        // Direct bounded-HTTP tests are consumed here; never leave this protocol.
        if path == "/wait" { return }
        if path == "/header-limit" { respond(200, Data(), ["Content-Length":"100"]); return }
        if path == "/chunk-limit" { respond(200, Data("oversized".utf8)); return }
        if path == "/redirect" { respond(302, Data(), ["Location":"https://fixture.invalid/other"]); return }
        respond(200, Data("ok".utf8))
    }
    override func stopLoading() {}
}
@main struct SingleRepoNativeMain {
    @MainActor static func main() async throws {
        let channel = try PublicUpdateChannel.snapshot()
        precondition(channel.binding == "public:HGFdel-dav/nbp-build:1485508175:beta-latest:v1")
        let policy = PrivateUpdateURLPolicy.self
        precondition(policy.isAPIMetadata(policy.repositoryAPI))
        precondition(policy.isAPIMetadata(policy.releaseAPI))
        precondition(!policy.isAPIMetadata(URL(string:"https://api.github.com/user")!))
        precondition(!policy.isAPIMetadata(URL(string:"https://api.github.com/repos/Niubiprass/OpenMinis")!))
        for bad in [policy.releaseAPI.absoluteString+"?x=1", policy.releaseAPI.absoluteString+"#x", policy.releaseAPI.absoluteString.replacingOccurrences(of:"https:",with:"http:")] {
            precondition(!policy.isAPIMetadata(URL(string:bad)!))
        }
        let good = SingleRepoProtocol.cdn("app.ipa")
        precondition(policy.isCDN(URL(string:good)!, assetName:"app.ipa"))
        for bad in [good+"&token=fixture",good+"&sig=second",good.replacingOccurrences(of:"/1485508175/",with:"/1392495730/"),good.replacingOccurrences(of:"spr=https",with:"spr=http"),good.replacingOccurrences(of:"2099-",with:"2000-")] {
            precondition(!policy.isCDN(URL(string:bad)!,assetName:"app.ipa"))
        }
        let request = try policy.signedAssetRequest(URL(string:good)!)
        precondition(request.value(forHTTPHeaderField:"Authorization") == nil && request.value(forHTTPHeaderField:"Cookie") == nil)
        PrivateUpdateHTTP.fixtureProtocols = [SingleRepoProtocol.self]
        let (m,a) = try await PrivateUpdateAPI.manifest(channel)
        precondition(m.build == 435 && a.id == 18)
        precondition(!SingleRepoProtocol.seen.contains { $0.contains("/assets/18") })
        // Retaining old versioned IPA assets MUST NOT make a new update invalid.
        _ = try await PrivateUpdateAPI.signedDownload(manifest:m,channel:channel)
        SingleRepoProtocol.mode = "head-fallback"
        _ = try await PrivateUpdateAPI.signedDownload(manifest:m,channel:channel)
        precondition(SingleRepoProtocol.seen.contains("HEAD /HGFdel-dav/nbp-build/releases/download/beta-latest/app.ipa"))
        for mode in ["private","wrong-id","wrong-owner","duplicate","oversized-manifest","cdn-redirect"] {
            SingleRepoProtocol.mode = mode
            do { _ = try await PrivateUpdateAPI.manifest(channel); fatalError("public negative accepted: \(mode)") } catch {}
        }
        SingleRepoProtocol.mode = "normal"
        let id = UUID().uuidString
        let valid = PersistedUpdateDownload(transferID:id,manifest:m,sourceURL:PublicUpdateChannel.sourceURL(asset:m.ipa)!.absoluteString,relativePath:"MinisUpdates/\(id)/\(m.ipa)",taskIdentifier:1,authorizationBinding:channel.binding)
        precondition(valid.isValid)
        let old = PersistedUpdateDownload(transferID:id,manifest:m,sourceURL:"https://github.com/Niubiprass/OpenMinis/releases/download/beta-latest/app.ipa",relativePath:valid.relativePath,taskIdentifier:1,authorizationBinding:"old:credential")
        precondition(!old.isValid)
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at:file) }
        try SingleRepoProtocol.ipa.write(to:file)
        try UpdateChecker.verifyFile(file,manifest:m)
        try Data("evil".utf8).write(to:file)
        do { try UpdateChecker.verifyFile(file,manifest:m); fatalError("wrong SHA accepted") } catch {}
        let tooShort = Data("bad".utf8);try tooShort.write(to:file)
        do { try UpdateChecker.verifyFile(file,manifest:m); fatalError("wrong size accepted") } catch {}
        func req(_ path:String)->URLRequest { URLRequest(url:URL(string:"https://fixture.invalid"+path)!) }
        let (body,response) = try await PrivateUpdateHTTP(limit:4).execute(req("/ok"))
        precondition(body == Data("ok".utf8) && response.statusCode == 200)
        for path in ["/chunk-limit","/header-limit"] {
            do { _ = try await PrivateUpdateHTTP(limit:4).execute(req(path)); fatalError("HTTP overflow accepted") } catch {}
        }
        let wait = Task { try await PrivateUpdateHTTP(limit:4).execute(req("/wait")) };wait.cancel()
        do { _ = try await wait.value; fatalError("cancel accepted") } catch is CancellationError {} catch { fatalError("wrong cancel type") }
        let (_,redirect) = try await PrivateUpdateHTTP(limit:4).execute(req("/redirect"));precondition(redirect.statusCode==302)
        precondition(AppLogger.messages.allSatisfy { !$0.contains("https://") && !$0.contains("\"build\"") })
        print("SINGLE_REPO_NATIVE_PASS: actual fixed public endpoint/body/policy/HTTP/retained old IPA/restore binding/SHA/size/cancel; no live network/device")
    }
}
