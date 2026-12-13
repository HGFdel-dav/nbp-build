// macOS fixture: custom URLProtocol consumes every request. No live network,
// no real Keychain read/write, no installer, no actual environment credential.
final class UpdateFixtureProtocol: URLProtocol, @unchecked Sendable {
    nonisolated(unsafe) static var identityMode = "valid" // Serial fixture only.
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        let path=request.url!.path
        if path=="/wait" { return }
        if request.url?.host == "api.github.com" {
            guard request.value(forHTTPHeaderField: "Authorization") == "Bearer fixture-not-a-github-secret",
                  request.value(forHTTPHeaderField: "Cookie") == nil else { fatalError("API auth contract broken") }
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
  let cdn = "https://release-assets.githubusercontent.com/github-production-release-asset/1392495730/file?sig=fixture&se=2099&spr=https"
  let current = try PrivateUpdateAuthorization.snapshot()
  let asset = PrivateUpdateURLPolicy.assetURL(id: 17)!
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
  print("PRIVATE_UPDATE_NATIVE_PASS: exact URL/header/session policy, real bounded HTTP success/overflow/cancel/302; Keychain/live account/UI NOTRUN")
 }
}
