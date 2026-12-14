// Synthetic GitHub-shaped values only. Compile with the EXACT shipping policy;
// no Python replacement policy, live signature, private API, or download.
import Foundation

enum PrivateUpdateResponseFieldsFixtures {
    static func url(filename: String = "latest.json", mime: String = "application/octet-stream") -> URL {
        var c = URLComponents(string: "https://release-assets.githubusercontent.com/github-production-release-asset/1392495730/fixture-resource-uuid")!
        c.queryItems = [
            .init(name: "sp", value: "r"), .init(name: "sv", value: "2018-11-09"),
            .init(name: "sr", value: "b"), .init(name: "spr", value: "https"),
            .init(name: "se", value: "2099-01-01T00:00:00Z"),
            .init(name: "skoid", value: "fixture-object"), .init(name: "sktid", value: "fixture-tenant"),
            .init(name: "skt", value: "2026-12-14T00:00:00Z"), .init(name: "ske", value: "2099-01-01T00:00:00Z"),
            .init(name: "sks", value: "b"), .init(name: "skv", value: "2018-11-09"),
            .init(name: "sig", value: "fixture-only-not-a-signature"), .init(name: "jwt", value: "fixture.only.not.jwt"),
            .init(name: "rscd", value: "attachment; filename=\(filename)"), .init(name: "rsct", value: mime),
            .init(name: "response-content-disposition", value: "attachment; filename=\(filename)"),
            .init(name: "response-content-type", value: mime)
        ]
        return c.url!
    }

    static func run() throws {
        let p = PrivateUpdateURLPolicy.self
        let now = ISO8601DateFormatter().date(from: "2026-12-14T00:00:00Z")!
        let normal = url()
        func changed(_ fields: [String: String], extra: [URLQueryItem] = [], drop: [String] = []) -> URL {
            var c = URLComponents(url: normal, resolvingAgainstBaseURL: false)!
            c.queryItems = c.queryItems!.filter { !drop.contains($0.name) }.map {
                URLQueryItem(name: $0.name, value: fields[$0.name] ?? $0.value)
            } + extra
            return c.url!
        }
        func expect(_ name: String, _ u: URL, _ allowed: Bool, asset: String = "latest.json") {
            precondition(p.allowsSignedAsset(u, assetName: asset, now: now) == allowed, name)
        }
        expect("normal-two-fields", normal, true)
        expect("normal-json-MIME", url(mime: "application/json"), true)
        expect("normal-IPA", url(filename: "OpenMinis.ipa"), true, asset: "OpenMinis.ipa")
        expect("normal-quoted-filename", changed(["response-content-disposition": "attachment; filename=\"latest.json\""]), true)
        expect("normal-form-SAS-disposition", changed(["rscd": "attachment;+filename=latest.json"]), true)
        expect("normal-legacy-no-overrides", changed([:], drop: ["response-content-disposition", "response-content-type"]), true)
        expect("unknown-field", changed([:], extra: [.init(name: "unknown", value: "fixture")]), false)
        expect("duplicate-disposition", changed([:], extra: [.init(name: "response-content-disposition", value: "attachment; filename=latest.json")]), false)
        expect("duplicate-type", changed([:], extra: [.init(name: "response-content-type", value: "application/octet-stream")]), false)
        expect("auth-query", changed([:], extra: [.init(name: "Authorization", value: "Bearer fixture")]), false)
        expect("token-query", changed([:], extra: [.init(name: "access_token", value: "fixture")]), false)
        expect("missing-signature", changed([:], drop: ["sig"]), false)
        expect("empty-signature", changed(["sig": ""]), false)
        expect("non-HTTPS-spr", changed(["spr": "http"]), false)
        expect("expired", changed(["se": "2020-01-01T00:00:00Z"]), false)
        expect("invalid-expiry", changed(["se": "2099"]), false)
        expect("filename-traversal", changed(["response-content-disposition": "attachment; filename=../latest.json"]), false)
        expect("filename-backslash", changed(["response-content-disposition": "attachment; filename=dir\\latest.json"]), false)
        expect("filename-percent", changed(["response-content-disposition": "attachment; filename=%2Flatest.json"]), false)
        expect("filename-control", changed(["response-content-disposition": "attachment; filename=latest.json\r\nAuthorization: fixture"]), false)
        expect("duplicate-filename-parameter", changed(["response-content-disposition": "attachment; filename=latest.json; filename=other.json"]), false)
        expect("disposition-not-attachment", changed(["response-content-disposition": "inline; filename=latest.json"]), false)
        expect("disposition-too-long", changed(["response-content-disposition": "attachment; filename=" + String(repeating: "a", count: 240)]), false)
        expect("filename-mismatch", normal, false, asset: "other.json")
        expect("alias-filename-mismatch", changed(["response-content-disposition": "attachment; filename=other.json"]), false)
        expect("MIME-html", changed(["response-content-type": "text/html"]), false)
        expect("MIME-parameters", changed(["response-content-type": "application/json; charset=utf-8"]), false)
        expect("MIME-control", changed(["response-content-type": "application/octet-stream\r\nAuthorization: fixture"]), false)
        expect("MIME-too-long", changed(["response-content-type": String(repeating: "a", count: 65)]), false)
        expect("alias-MIME-mismatch", changed(["response-content-type": "application/json"]), false)
        expect("IPA-JSON-MIME", url(filename: "OpenMinis.ipa", mime: "application/json"), false, asset: "OpenMinis.ipa")
        for (name, text) in [
            ("wrong-repository", normal.absoluteString.replacingOccurrences(of: "/1392495730/", with: "/99/")),
            ("non-HTTPS", normal.absoluteString.replacingOccurrences(of: "https:", with: "http:")),
            ("foreign-host", normal.absoluteString.replacingOccurrences(of: "release-assets.githubusercontent.com", with: "release-assets.githubusercontent.com.evil")),
            ("userinfo", normal.absoluteString.replacingOccurrences(of: "https://", with: "https://u:p@")),
            ("port", normal.absoluteString.replacingOccurrences(of: "githubusercontent.com/", with: "githubusercontent.com:443/")),
            ("fragment", normal.absoluteString + "#fragment"),
            ("encoded-resource-path", normal.absoluteString.replacingOccurrences(of: "fixture-resource-uuid", with: "%66ixture-resource-uuid")),
            ("nested-resource-path", normal.absoluteString.replacingOccurrences(of: "fixture-resource-uuid", with: "nested/resource")),
            ("encoded-duplicate-type", normal.absoluteString + "&%72esponse-content-type=application%2Foctet-stream")
        ] { expect(name, URL(string: text)!, false) }
        let expired = changed(["se": "2020-01-01T00:00:00Z"])
        precondition(p.allowsSignedAsset(expired, assetName: "latest.json", now: now, requireUnexpired: false), "completion-after-expiry")
        let rejection = p.signedAssetRejection(changed(["response-content-type": "text/html"]), now: now)!
        let line = PrivateUpdateDiagnostics.rejectionText(stage: .assetLocation, http: 302, rejection: rejection)
        precondition(line == "stage=asset-location http=302 event=rejected reason=response-field field=response-content-type")
        let secretName = PrivateUpdateDiagnostics.rejectionText(stage: .assetLocation, http: 302, rejection: .duplicate("fixture-secret-in-query-name"))
        precondition(!secretName.contains("fixture-secret"), "unknown-field-name-redacted")
        print("PRIVATE_UPDATE_RESPONSE_FIELDS_NATIVE_PASS: exact shipping Policy, synthetic URLs only")
    }
}
