// macOS fixture: custom URLProtocol consumes every request. No live network,
// no real Keychain read/write, no installer, no actual environment credential.
final class UpdateFixtureProtocol: URLProtocol, @unchecked Sendable {
    nonisolated(unsafe) static var identityMode = "valid" // Serial fixture only.
    nonisolated(unsafe) static var assetRequests: [Int] = []
    nonisolated(unsafe) static var cdnRequests = 0
    nonisolated(unsafe) static var cdnRedirect = false
    static var manifestBody: Data {
        Data(("{\"build\":427,\"version\":\"fixture\",\"notes\":\"fixture\",\"ipa\":\"OpenMinis.ipa\",\"sha256\":\"" + String(repeating: "0", count: 64) + "\",\"size\":4}").utf8)
    }
    private func respond(_ status: Int, body: Data, headers: [String: String] = [:]) {
        let response = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: "HTTP/1.1", headerFields: headers)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: body)
        client?.urlProtocolDidFinishLoading(self)
    }
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        let path=request.url!.path
        if path=="/wait" { return }
        if request.url?.host == "api.github.com" {
            guard request.value(forHTTPHeaderField: "Authorization") == "Bearer fixture-not-a-github-secret",
                  request.value(forHTTPHeaderField: "Cookie") == nil else { fatalError("API auth contract broken") }
            if path.hasSuffix("/releases/tags/beta-latest") {
                let json = "{\"id\":7,\"tag_name\":\"beta-latest\",\"draft\":false,\"assets\":[{\"id\":17,\"name\":\"latest.json\",\"size\":\(Self.manifestBody.count),\"state\":\"uploaded\"},{\"id\":18,\"name\":\"OpenMinis.ipa\",\"size\":4,\"state\":\"uploaded\"}]}"
                respond(200, body: Data(json.utf8)); return
            }
            if path.contains("/releases/assets/") {
                let id = Int(path.split(separator: "/").last!)!
                Self.assetRequests.append(id)
                precondition(id == 17, "read-only check attempted IPA bytes")
                respond(302, body: Data(), headers: ["Location": PrivateUpdateResponseFieldsFixtures.url().absoluteString]); return
            }
            let status = Self.identityMode == "expired" ? 401 : (Self.identityMode == "forbidden" ? 403 : 200)
            let login = Self.identityMode == "wrong-account" ? "other" : "Niubiprass"
            let isPrivate = Self.identityMode == "public" ? "false" : "true"
            let id = Self.identityMode == "wrong-id" ? "99" : "1392495730"
            let json = path == "/user" ? "{\"id\":7,\"login\":\"\(login)\"}" :
                "{\"id\":\(id),\"full_name\":\"Niubiprass/OpenMinis\",\"private\":\(isPrivate),\"permissions\":{\"pull\":true}}"
            let response = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: "HTTP/1.1", headerFields: [:])!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: Data(json.utf8))
            client?.urlProtocolDidFinishLoading(self)
            return
        }
        if request.url?.host == "release-assets.githubusercontent.com" {
            precondition(request.value(forHTTPHeaderField: "Authorization") == nil && request.value(forHTTPHeaderField: "Cookie") == nil, "CDN inherited API credentials")
            Self.cdnRequests += 1
            respond(Self.cdnRedirect ? 302 : 200, body: Self.manifestBody, headers: Self.cdnRedirect ? ["Location": "https://fixture.invalid/never-follow"] : [:]); return
        }
        let headers = path=="/header-limit" ? ["Content-Length":"1000"] : [:]
        let response=HTTPURLResponse(url:request.url!,statusCode:path=="/redirect" ? 302 : 200,httpVersion:"HTTP/1.1",headerFields:headers)!
        client?.urlProtocol(self,didReceive:response,cacheStoragePolicy:.notAllowed)
        client?.urlProtocol(self,didLoad:Data((path=="/chunk-limit" ? "toolarge" : "ok").utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}
@main struct PrivateUpdateNativeMain {
 @MainActor static func main() async throws {
  try PrivateUpdatePolicyFixtures.policy()
  try PrivateUpdateResponseFieldsFixtures.run()
  try PrivateUpdateCredentialFixtures.run()
  PrivateUpdateHTTP.fixtureProtocols=[UpdateFixtureProtocol.self]
  EnvVarStore.shared.configure()
  let credential = try PrivateUpdateAuthorization.snapshot()
  try await PrivateUpdateAPI.verifyOwner(credential)
  try PrivateUpdateAuthorization.requireCurrent(credential, verified: true)
  for mode in ["expired", "forbidden", "wrong-account", "public", "wrong-id"] {
   EnvVarStore.shared.configure()
   let context = try PrivateUpdateAuthorization.snapshot()
   UpdateFixtureProtocol.identityMode = mode
   do { try await PrivateUpdateAPI.verifyOwner(context); fatalError("server identity negative accepted") } catch {}
   assert(!PrivateUpdateAuthorization.isCurrent(context))
  }
  UpdateFixtureProtocol.identityMode = "valid"
  let cdn = "https://release-assets.githubusercontent.com/github-production-release-asset/1392495730/file?sig=fixture&se=2099-01-01T00:00:00Z&spr=https"
  let current = try PrivateUpdateAuthorization.snapshot()
  let (sameBuild, metadataAsset) = try await PrivateUpdateAPI.manifest(current)
  precondition(sameBuild.build == 427 && sameBuild.build <= 427 && metadataAsset.id == 18, "same-build manifest")
  precondition(UpdateFixtureProtocol.assetRequests == [17] && UpdateFixtureProtocol.cdnRequests == 1, "check fetched IPA")
  UpdateFixtureProtocol.cdnRedirect = true
  do { _ = try await PrivateUpdateAPI.assetData(17, credential: current, limit: 65536, assetName: "latest.json"); fatalError("CDN redirect accepted") } catch {}
  UpdateFixtureProtocol.cdnRedirect = false
  let asset = PrivateUpdateURLPolicy.assetURL(id: 17)!
  let normalLocation = HTTPURLResponse(url: asset, statusCode: 302, httpVersion: "HTTP/1.1", headerFields: ["Location": PrivateUpdateResponseFieldsFixtures.url().absoluteString])!
  _ = try PrivateUpdateAPI.location(normalLocation, credential: current, assetName: "latest.json")
  do { _ = try PrivateUpdateAPI.location(normalLocation, credential: current, assetName: "other.json"); fatalError("wrong resource accepted") } catch {}
  for location in [cdn + "&access_token=fixture", cdn.replacingOccurrences(of: "sig=fixture", with: "sig=" + current.token),
                   cdn.replacingOccurrences(of: "/1392495730/", with: "/99/")] {
   let response = HTTPURLResponse(url: asset, statusCode: 302, httpVersion: "HTTP/1.1", headerFields: ["Location":location])!
   do { _ = try PrivateUpdateAPI.location(response, credential: current); fatalError("unsafe signed URL accepted") } catch {}
  }
  func request(_ path:String)->URLRequest { URLRequest(url:URL(string:"https://fixture.invalid"+path)!) }
  let (body,response)=try await PrivateUpdateHTTP(limit:4).execute(request("/ok"))
  assert(body==Data("ok".utf8)&&response.statusCode==200)
  for path in ["/chunk-limit","/header-limit"] {
   do { _=try await PrivateUpdateHTTP(limit:4).execute(request(path));fatalError("oversized private response accepted") } catch {}
  }
  let task=Task { try await PrivateUpdateHTTP(limit:4).execute(request("/wait")) }
  task.cancel()
  do { _=try await task.value;fatalError("cancelled request completed") } catch is CancellationError {} catch { fatalError("cancel kind lost") }
  let (_,redirect)=try await PrivateUpdateHTTP(limit:4).execute(request("/redirect"))
  assert(redirect.statusCode==302)
  precondition(AppLogger.messages.contains { $0.contains("stage=manifest http=302") })
  precondition(AppLogger.messages.contains { $0.contains("stage=cdn-manifest http=200") })
  precondition(AppLogger.messages.allSatisfy { !$0.contains(current.token) && !$0.contains("https://") && !$0.contains("fixture.only.not.jwt") && !$0.contains("\"build\"") }, "sensitive update log")
  print("PRIVATE_UPDATE_NATIVE_PASS: exact URL/header/session policy, real bounded HTTP success/overflow/cancel/302 and same-build manifest; Keychain/live account/UI NOTRUN")
 }
}
