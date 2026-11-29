// macOS fixture: custom URLProtocol consumes every request. No live network,
// no real Keychain read/write, no installer, no actual environment credential.
final class UpdateFixtureProtocol: URLProtocol, @unchecked Sendable {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        let path=request.url!.path
        if path=="/wait" { return }
        let headers = path=="/header-limit" ? ["Content-Length":"1000"] : [:]
        let response=HTTPURLResponse(url:request.url!,statusCode:path=="/redirect" ? 302 : 200,httpVersion:"HTTP/1.1",headerFields:headers)!
        client?.urlProtocol(self,didReceive:response,cacheStoragePolicy:.notAllowed)
        client?.urlProtocol(self,didLoad:Data((path=="/chunk-limit" ? "toolarge" : "ok").utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}
@main struct PrivateUpdateNativeMain {
 static func main() async throws {
  try PrivateUpdatePolicyFixtures.policy()
  PrivateUpdateHTTP.fixtureProtocols=[UpdateFixtureProtocol.self]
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
