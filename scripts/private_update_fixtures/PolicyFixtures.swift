// Compile together with the EXACT helper and EnvVarStoreFixture.swift. No network/Keychain calls.
import Foundation

@main
struct PrivateUpdatePolicyFixtures {
    static func main() throws {
        func u(_ s: String) -> URL { URL(string: s)! }
        let p = PrivateUpdateURLPolicy.self
        assert(p.isAPIMetadata(p.userAPI))
        assert(p.isAPIMetadata(p.repositoryAPI))
        assert(p.isAPIMetadata(p.releaseAPI))
        assert(p.isAssetAPI(p.assetURL(id: 17)!))
        assert(p.assetURL(id: 0) == nil && p.assetURL(id: -1) == nil)
        let release = p.releaseAPI.absoluteString
        for bad in [release + "?x=1", release + "?", release + "#", release + "#x",
                    release.replacingOccurrences(of: "https:", with: "http:"),
                    release.replacingOccurrences(of: "api.github.com", with: "api.github.com.evil"),
                    release.replacingOccurrences(of: "api.github.com", with: "api.github.com:443"),
                    release.replacingOccurrences(of: "api.github.com", with: "u:p@api.github.com"),
                    release.replacingOccurrences(of: "/repos/", with: "/%72epos/"),
                    release.replacingOccurrences(of: "Niubiprass", with: "other"),
                    "https://github.com/Niubiprass/OpenMinis/releases/download/beta-latest/app.ipa"] {
            assert(!p.isAPIMetadata(u(bad)), "API accepted forbidden URL")
        }
        for bad in ["0", "-1", "+17", "017", "17/", "17?x=1", "17#x", "9223372036854775808"] {
            assert(!p.isAssetAPI(u("https://api.github.com/repos/Niubiprass/OpenMinis/releases/assets/" + bad)))
        }
        let cdn = "https://release-assets.githubusercontent.com/github-production-release-asset/1392495730/opaque?sig=fixture&se=2099-01-01T00:00:00Z&spr=https"
        assert(p.isCDN(u(cdn)))
        for bad in [cdn.replacingOccurrences(of: "release-assets.githubusercontent.com", with: "release-assets.githubusercontent.com.evil"),
                    cdn.replacingOccurrences(of: "release-assets.githubusercontent.com", with: "objects.githubusercontent.com"),
                    cdn.replacingOccurrences(of: "release-assets.githubusercontent.com", with: "u@release-assets.githubusercontent.com"),
                    cdn.replacingOccurrences(of: "release-assets.githubusercontent.com", with: "release-assets.githubusercontent.com:443"),
                    cdn.replacingOccurrences(of: "https:", with: "http:"), cdn + "#fragment",
                    cdn + "&sig=second", cdn.replacingOccurrences(of: "spr=https", with: "spr=http"),
                    cdn + "&access_token=fixture", cdn + "&token=fixture", cdn + "&Authorization=fixture",
                    cdn.replacingOccurrences(of: "/1392495730/", with: "/99/"),
                    cdn.replacingOccurrences(of: "sig=fixture", with: "sig="),
                    cdn.components(separatedBy: "?")[0],
                    cdn.components(separatedBy: "?")[0] + "?x=1"] {
            assert(!p.isCDN(u(bad)), "CDN accepted forbidden URL")
        }
        let request = try p.signedAssetRequest(u(cdn))
        assert(request.value(forHTTPHeaderField: "Authorization") == nil)
        assert(request.value(forHTTPHeaderField: "Cookie") == nil)
        assert(!request.httpShouldHandleCookies)
        let config = p.sessionConfiguration()
        assert(config.httpCookieStorage == nil && config.urlCredentialStorage == nil && config.urlCache == nil)
        assert(!config.httpShouldSetCookies && config.httpCookieAcceptPolicy == .never)
        print("PASS: compiled helper URL/request/session fixtures; no auth runtime or live HTTP tested")
    }
}
