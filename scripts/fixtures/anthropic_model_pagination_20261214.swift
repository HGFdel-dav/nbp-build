// Foundation-only harness; compiled with the REAL ModelPagination.swift.
// No copied pagination implementation, network, credentials, UIKit or device.
import Foundation

enum LLMError: Error { case providerError(message: String) }

@main
struct AnthropicModelPaginationTests {
    static func main() async throws { try await run() }

    nonisolated static func run() async throws {
        let start = URL(string: "http://127.0.0.1:3425/v1/models?limit=512")!
        let ids = (0..<32).map { "magpie/model-\($0)" } + ["penguin-go/gemini-omni-1.2-flash"]
        var checks = 0
        func check(_ good: Bool, _ message: String) {
            checks += 1
            precondition(good, message)
        }
        func page(_ json: [String: Any], _ rows: [String] = [], _ url: URL? = nil) -> ModelPage<String> {
            OpenAIModelPagination.page(items: rows, json: json, base: url ?? start,
                                      pagingEnabled: true, cursorParameter: "after_id")
        }
        func query(_ url: URL?) -> [String: String] {
            guard let url else { return [:] }
            let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
            return Dictionary(items.map { ($0.name, $0.value ?? "") }, uniquingKeysWith: { first, _ in first })
        }
        for flag in ["has_more", "hasMore"] {
            for cursor in ["last_id", "next_cursor", "next_page_token", "next"] {
                let p = page([flag: false, cursor: ids.last!], ids)
                check(p.items == ids && !p.advertisedNext && p.next == nil, "terminal overrides every cursor")
            }
            let p = page([flag: true, "last_id": ids.last!], ids)
            check(p.advertisedNext, "true means continuation")
            check(p.next?.path == start.path && query(p.next) == ["limit": "512", "after_id": ids.last!],
                  "slash ID stays cursor and query is retained")
        }
        for raw: [String: Any] in [[:], ["has_more": NSNull()], ["hasMore": NSNull()]] {
            var json = raw; json["last_id"] = ids.last!
            let p = page(json, ids)
            check(!p.advertisedNext && p.next == nil, "tail without true flag is not next")
        }
        check(!page(["has_more": false, "hasMore": true, "next": "wrong"], ids).advertisedNext,
              "snake false takes precedence")
        for cursor in ["after_id", "before_id", "page", "offset", "page_token", "cursor"] {
            let url = URL(string: start.absoluteString + "&" + cursor + "=old")!
            let p = page(["next": "new"], ids, url)
            check(query(p.next) == ["limit": "512", cursor: "new"], "existing cursor replaced without duplicate")
        }
        for name in ["next_cursor", "next_page_token", "next"] {
            let p = page([name: "actual", "last_id": "old"], ids)
            check(p.advertisedNext && query(p.next)["after_id"] == "actual", "explicit cursor precedence")
        }
        for raw in ["?cursor=x", start.absoluteString + "&cursor=x"] {
            let p = page(["next": raw], ids)
            check(p.advertisedNext && query(p.next)["cursor"] == "x", "same endpoint next URL retained")
        }
        for bad in ["https://evil.invalid/v1/models?x=y", "http://127.0.0.1:9999/v1/models?x=y",
                    "http://127.0.0.1:3425/other?x=y", "http://user@127.0.0.1:3425/v1/models?x=y",
                    start.absoluteString + "&x=y#frag"] {
            let p = page(["next": bad], ids)
            check(p.advertisedNext && p.next == nil, "unsafe next does not leak auth or truncate list")
        }
        for json: [String: Any] in [["has_more": true], ["has_more": true, "last_id": NSNull()],
                                  ["has_more": true, "last_id": ""], ["has_more": true, "last_id": "  "]] {
            check(page(json, ids).advertisedNext && page(json, ids).next == nil, "missing cursor remains failure")
        }
        var calls = [URL]()
        let terminal = try await ModelPagination.collect(start: start) { url in
            calls.append(url); return page(["has_more": false, "last_id": ids.last!], ids, url)
        }
        check(terminal == ids && calls.count == 1, "Magpie terminal tail causes no extra request")
        calls.removeAll()
        let twoPages = try await ModelPagination.collect(start: start) { url in
            calls.append(url)
            return page(["has_more": calls.count == 1, "last_id": ids.last!], ids, url)
        }
        check(twoPages == ids + ids && calls.count == 2, "all real pages returned exactly once")
        check(query(calls[1])["after_id"] == ids.last!, "second request uses Anthropic cursor")
        calls.removeAll()
        do {
            _ = try await ModelPagination.collect(start: start) { url in
                calls.append(url); return page(["next": "repeat"], ids, url)
            }
            check(false, "loop must throw")
        } catch { check(calls.count == 2, "repeated cursor rejected before third request") }
        do {
            _ = try await ModelPagination.collect(start: start) { url in page(["has_more": true], ids, url) }
            check(false, "missing cursor must throw")
        } catch { check(true, "missing cursor rejected") }
        do {
            _ = try await ModelPagination.collect(start: start) { url in page(["next": "more"], [], url) }
            check(false, "empty continuation must throw")
        } catch { check(true, "empty continuation rejected") }
        calls.removeAll()
        do {
            _ = try await ModelPagination.collect(start: start) { url in
                calls.append(url); return page(["next": String(calls.count)], ids, url)
            }
            check(false, "page cap must throw")
        } catch { check(calls.count == 100, "hard page budget retained") }
        var visible = ["existing/manual-model"]
        calls.removeAll()
        do {
            visible = try await ModelPagination.collect(start: start) { url in
                calls.append(url)
                if calls.count == 2 { throw LLMError.providerError(message: "offline page two failed") }
                return page(["next": "two"], ids, url)
            }
            check(false, "second page failure must throw")
        } catch { check(visible == ["existing/manual-model"] && calls.count == 2, "no partial replacement on failure") }
        do {
            visible = try await ModelPagination.collect(start: start) { _ -> ModelPage<String> in throw CancellationError() }
            check(false, "cancellation must propagate")
        } catch is CancellationError { check(visible == ["existing/manual-model"], "cancelled collection gives no partial list") }
        let empty = try await ModelPagination.collect(start: start) { url in page(["has_more": false], [], url) }
        check(empty.isEmpty, "explicit complete empty list is valid")
        print("PASS_ANTHROPIC_PRODUCTION_HELPER checks=\(checks); not URLSession/UI/device proof")
    }
}
