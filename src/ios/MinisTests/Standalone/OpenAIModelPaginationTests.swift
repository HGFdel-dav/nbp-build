// Compile with the real Providers/ModelPagination.swift, NOT a copied helper.
// scripts/test_openai_model_pagination_20261212.py --swift-only
import Foundation

// The production app's error type depends on the app. Only its error envelope
// is stubbed; all pagination decisions and collect guards are production code.
enum LLMError: Error {
    case providerError(message: String)
}

@main
struct OpenAIModelPaginationTests {
    static let start = URL(string: "https://offline.invalid/v1/models?limit=100&page_size=100")!
    static var checks = 0

    static func expect(_ condition: Bool, _ name: String) {
        checks += 1
        precondition(condition, name)
    }

    static func page(_ raw: String, items: [String] = ["omin2/gpt-5.2"],
                     base: URL = start, enabled: Bool = true) -> ModelPage<String> {
        let json = try! JSONSerialization.jsonObject(with: Data(raw.utf8)) as! [String: Any]
        return OpenAIModelPagination.page(items: items, json: json, base: base, pagingEnabled: enabled)
    }

    static func after(_ url: URL?) -> String? {
        guard let url else { return nil }
        return URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?
            .first { $0.name == "after" }?.value
    }

    static func main() async throws {
        let ids = (0..<32).map { "relay/model-\($0)" } + ["omin2/gpt-5.2"]
        for flag in ["has_more", "hasMore"] {
            for cursor in ["last_id", "next_cursor", "next_page_token", "next"] {
                let terminal = page("{\"\(flag)\":false,\"\(cursor)\":\"omin2/gpt-5.2\"}", items: ids)
                expect(!terminal.advertisedNext && terminal.next == nil && terminal.items == ids,
                       "explicit false overrides every cursor with 33 slash ids")
            }
        }
        for raw in ["{}", "{\"last_id\":\"omin2/gpt-5.2\"}",
                    "{\"has_more\":null,\"last_id\":\"tail\"}", "{\"next\":null}",
                    "{\"next_cursor\":\"  \",\"next_page_token\":\"\"}"] {
            expect(!page(raw).advertisedNext, "nonpaginated or blank cursor stops")
        }
        for raw in ["{\"has_more\":true,\"last_id\":\"omin2/gpt-5.2\"}",
                    "{\"hasMore\":true,\"last_id\":\"omin2/gpt-5.2\"}"] {
            let p = page(raw)
            expect(p.advertisedNext && after(p.next) == "omin2/gpt-5.2", "true uses last_id, slash stays token")
            expect(p.next?.path == start.path, "slash id does not change request path")
            expect(URLComponents(url: p.next!, resolvingAgainstBaseURL: false)?.queryItems?
                .contains(URLQueryItem(name: "limit", value: "100")) == true, "page size retained")
        }
        for key in ["next_cursor", "next_page_token", "next"] {
            let p = page("{\"last_id\":\"tail\",\"\(key)\":\"actual-next\"}")
            expect(p.advertisedNext && after(p.next) == "actual-next", "explicit next works without has_more")
        }
        expect(after(page("{\"next_cursor\":null,\"next_page_token\":\"\",\"next\":\"valid\"}").next) == "valid",
               "null/blank fields do not shadow a later cursor")
        expect(after(page("{\"has_more\":true,\"last_id\":\"old\",\"next\":\"new\"}").next) == "new",
               "explicit next takes precedence over last_id")
        let absolute = "https://offline.invalid/v1/models?cursor=x&limit=100"
        expect(page("{\"next\":\"\(absolute)\"}").next?.absoluteString == absolute, "explicit URL retained")
        expect(page("{\"next\":\"?cursor=y&limit=100\"}").next?.query == "cursor=y&limit=100", "relative URL retained")
        expect(!page("{\"has_more\":true,\"last_id\":\"x\"}", enabled: false).advertisedNext, "paging gate retained")
        let existing = URL(string: start.absoluteString + "&cursor=old")!
        let replaced = page("{\"next\":\"new\"}", base: existing).next!
        expect(URLComponents(url: replaced, resolvingAgainstBaseURL: false)?.queryItems?
            .filter { $0.name == "cursor" }.map(\.value) == ["new"], "existing cursor updated")
        var calls = 0
        let one = try await ModelPagination.collect(start: start) { url in
            calls += 1
            return page("{\"has_more\":false,\"last_id\":\"omin2/gpt-5.2\"}", items: ids, base: url)
        }
        expect(one == ids && calls == 1, "33 ids: no unnecessary request")
        calls = 0
        let two = try await ModelPagination.collect(start: start) { url in
            calls += 1
            return calls == 1 ? page("{\"has_more\":true,\"last_id\":\"omin2/gpt-5.2\"}", base: url)
                : page("{\"has_more\":false,\"last_id\":\"relay/final\"}", items: ["relay/final"], base: url)
        }
        expect(two == ["omin2/gpt-5.2", "relay/final"] && calls == 2, "two pages collected in order")
        for raw in ["{\"has_more\":true}", "{\"has_more\":true,\"last_id\":null}",
                    "{\"has_more\":true,\"last_id\":\"\"}", "{\"hasMore\":true,\"next\":\"  \"}"] {
            do {
                _ = try await ModelPagination.collect(start: start) { url in page(raw, base: url) }
                preconditionFailure("true without cursor must fail")
            } catch LLMError.providerError(let message) {
                expect(message.contains("gave no cursor"), "missing cursor fails whole refresh")
            }
        }
        do {
            _ = try await ModelPagination.collect(start: start) { url in
                page("{\"has_more\":true,\"last_id\":\"x\"}", items: [], base: url)
            }
            preconditionFailure("empty continuation must fail")
        } catch LLMError.providerError(let message) {
            expect(message.contains("contained no models"), "empty continuation rejected")
        }
        calls = 0
        do {
            _ = try await ModelPagination.collect(start: start) { url in
                calls += 1
                return page("{\"has_more\":true,\"last_id\":\"same\"}", base: url)
            }
            preconditionFailure("repeat cursor must fail")
        } catch LLMError.providerError(let message) {
            expect(message.contains("looped") && calls == 2, "loop guard retained")
        }
        for cancel in [false, true] {
            calls = 0
            do {
                _ = try await ModelPagination.collect(start: start) { url in
                    calls += 1
                    if calls == 2 {
                        if cancel { throw CancellationError() }
                        throw LLMError.providerError(message: "offline page two HTTP/decode failure")
                    }
                    return page("{\"next_cursor\":\"p2\"}", base: url)
                }
                preconditionFailure("must not return partial page one")
            } catch is CancellationError {
                expect(cancel && calls == 2, "cancellation propagated without partial success")
            } catch LLMError.providerError(let message) {
                expect(!cancel && calls == 2 && message.contains("page two"), "page-two exception propagated")
            }
        }
        calls = 0
        do {
            _ = try await ModelPagination.collect(start: start) { url in
                calls += 1
                return page("{\"next\":\"page-\(calls)\"}", base: url)
            }
            preconditionFailure("page cap must fail")
        } catch LLMError.providerError(let message) {
            expect(message.contains("exceeded 100 pages") && calls == 100, "page cap retained")
        }
        let empty: [String] = try await ModelPagination.collect(start: start) { url in
            page("{}", items: [], base: url)
        }
        expect(empty.isEmpty, "ordinary empty nonpaginated list is valid")
        print("PASS native production pagination: \(checks) checks (no network)")
    }
}
