import Foundation

/// Walks a paginated model list to completion and hands back the rows of every
/// page. A response is only treated as complete when the API says so; a page
/// that advertises another cursor but gives us nothing to follow is an error,
/// not a short list. Callers only replace the visible list after this returns.
///
/// [T-model-refresh-count-is-not-completeness] Providers may return 2 models
/// today and 20 tomorrow; neither count means anything on its own.
struct ModelPage<Item> {
    let items: [Item]
    /// Cursor for the next page, nil on the last page.
    let next: URL?
    /// True when the response said more pages exist, even if no usable cursor
    /// could be built. A missing cursor then fails the whole refresh instead of
    /// quietly accepting page 1.
    let advertisedNext: Bool
}

enum ModelPagination {
    static let maxPages = 100

    /// - Parameter fetch: requests one page and returns its items plus cursor.
    static func collect<Item>(start: URL,
                              fetch: (URL) async throws -> ModelPage<Item>) async throws -> [Item] {
        var url = start
        var items: [Item] = []
        var visited = Set<String>()
        for _ in 0..<maxPages {
            visited.insert(url.absoluteString)
            let page = try await fetch(url)
            if page.advertisedNext {
                if page.items.isEmpty {
                    throw LLMError.providerError(message: "Model list ended early: the response advertised another page but contained no models")
                }
                guard let next = page.next else {
                    throw LLMError.providerError(message: "Model list is incomplete: the response advertised another page but gave no cursor")
                }
                let key = next.absoluteString
                if visited.contains(key) {
                    throw LLMError.providerError(message: "Model list pagination looped at \(key)")
                }
                url = next
                items.append(contentsOf: page.items)
                continue
            }
            items.append(contentsOf: page.items)
            return items
        }
        throw LLMError.providerError(message: "Model list exceeded \(maxPages) pages")
    }

    static func absolute(_ raw: Any?, relativeTo base: URL) -> URL? {
        guard let s = raw as? String else { return nil }
        let t = s.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !t.isEmpty else { return nil }
        return URL(string: t, relativeTo: base)?.absoluteURL
    }
}

/// OpenAI-compatible relays may paginate even though OpenAI's /models does not.
/// Keep this Foundation-only helper beside ModelPagination so offline tests use
/// the production decision and URL builder, without networking or app stubs.
/// [T-openai-model-pagination-explicit-end] A last_id describes this page; it
/// only becomes a continuation cursor when has_more/hasMore explicitly says so.
enum OpenAIModelPagination {
    static func page<Item>(items: [Item], json: [String: Any], base: URL,
                           pagingEnabled: Bool, cursorParameter: String = "after") -> ModelPage<Item> {
        let hasMore = (json["has_more"] as? Bool) ?? (json["hasMore"] as? Bool)
        guard pagingEnabled, hasMore != false else {
            return ModelPage(items: items, next: nil, advertisedNext: false)
        }
        // Explicit next fields work even without a has_more flag. Skip null or
        // blank fields rather than letting them mask a later usable cursor.
        var cursor = ["next_cursor", "next_page_token", "next"]
            .compactMap { nonemptyString(json[$0]) }.first
        if cursor == nil, hasMore == true {
            cursor = nonemptyString(json["last_id"])
        }
        let next = nextPageURL(base: base, cursor: cursor, cursorParameter: cursorParameter)
        // A supplied but unsafe Anthropic cursor must fail closed, not truncate.
        let rejectedCursor = cursorParameter == "after_id" && cursor != nil && next == nil
        // true + no usable cursor MUST reach collect's incomplete-list error.
        return ModelPage(items: items, next: next, advertisedNext: hasMore == true || next != nil || rejectedCursor)
    }

    private static func nonemptyString(_ raw: Any?) -> String? {
        guard let value = raw as? String else { return nil }
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    /// Preserve compatible-relay URL/token handling: only cursor parameters
    /// change; page size and other query items stay intact for token cursors.
    private static func nextPageURL(base: URL, cursor raw: String?, cursorParameter: String) -> URL? {
        guard cursorParameter == "after" || cursorParameter == "after_id" else { return nil }
        if let absolute = ModelPagination.absolute(raw, relativeTo: base),
           absolute.absoluteString != base.absoluteString,
           URLComponents(url: absolute, resolvingAgainstBaseURL: false)?.query != nil {
            if cursorParameter == "after_id" {
                guard let first = URLComponents(url: base, resolvingAgainstBaseURL: false),
                      let next = URLComponents(url: absolute, resolvingAgainstBaseURL: false),
                      first.scheme == next.scheme, first.host == next.host, first.port == next.port,
                      first.percentEncodedPath == next.percentEncodedPath,
                      next.user == nil, next.password == nil, next.fragment == nil else { return nil }
            }
            return absolute
        }
        guard let token = raw,
              var components = URLComponents(url: base, resolvingAgainstBaseURL: false) else { return nil }
        let cursorNames = cursorParameter == "after_id"
            ? ["after_id", "before_id", "page", "offset", "page_token", "cursor"]
            : ["after", "before", "page", "offset", "page_token", "cursor"]
        var items = components.queryItems ?? []
        if let index = items.firstIndex(where: { cursorNames.contains($0.name) }) {
            items[index].value = token
        } else {
            items.append(URLQueryItem(name: cursorParameter, value: token))
        }
        components.queryItems = items
        return components.url
    }
}
