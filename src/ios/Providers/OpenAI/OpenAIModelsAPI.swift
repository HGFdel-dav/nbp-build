import Foundation
import CryptoKit
import os.log

private let logger = AppLogger(category: "OpenAIModelsAPI")

private func stripV1Suffix(_ base: String) -> String {
    var s = base
    while s.hasSuffix("/") { s = String(s.dropLast()) }
    if s.hasSuffix("/v1") { s = String(s.dropLast(3)) }
    return s
}

enum OpenAIModelsAPI {

    private static let defaultBaseURL = "https://api.openai.com"

    static func fetchModels(apiKey: String, baseURL: String? = nil, appendV1Suffix: Bool = true, forceRefresh: Bool = false, userAgent: String? = nil) async throws -> [LLMModel] {
        let catalogID = ChatEndpointCatalog.catalogID(base: baseURL, appendV1: appendV1Suffix, key: apiKey, userAgent: userAgent)
        if !forceRefresh, let cached = OpenAIModelsCache.load(credential: catalogID) {
            logger.info("Returning \(cached.count) cached models (API key)")
            return cached
        }

        let isCustomBase = baseURL != nil
        let source = ChatEndpointCatalog.listSource(baseURL ?? defaultBaseURL, appendV1: appendV1Suffix)
        let base = source.appendV1 ? stripV1Suffix(source.base) : source.base
        let v1Path = source.appendV1 ? "/v1" : ""
        guard let plain = URL(string: URLBuilding.join(base, v1Path, "/models")),
              var components = URLComponents(url: plain, resolvingAgainstBaseURL: false) else {
            throw LLMError.providerError(message: "Invalid base URL: \(base)")
        }
        // Ask for a page size so servers that paginate page, and so the parser
        // knows paging is understood. Servers that do not paginate ignore both.
        var queryItems = components.queryItems ?? []
        for (name, value) in [("limit", "100"), ("page_size", "100")]
        where !queryItems.contains(where: { $0.name == name }) {
            queryItems.append(URLQueryItem(name: name, value: value))
        }
        components.queryItems = queryItems
        guard let url = components.url else {
            throw LLMError.providerError(message: "Invalid base URL: \(base)")
        }
        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        if let ua = userAgent { request.setValue(ua, forHTTPHeaderField: "User-Agent") }
        logger.info("Fetching OpenAI models (API key auth, custom base: \(isCustomBase), appendV1: \(appendV1Suffix))")
        let (models, hints) = try await performFetch(request, filterOpenAIOnly: !isCustomBase)
        OpenAIModelsCache.save(models, credential: catalogID, hints: hints)
        ChatEndpointCatalog.publish(hints, id: catalogID, date: Date())
        return models
    }

    // MARK: - [T-codex-model-discovery] Codex OAuth model discovery (issue #319)

    /// Codex OAuth model discovery, with the same three-tier degradation the
    /// other providers use:
    ///
    ///   1. the Codex backend's own model endpoint — authoritative, reflects
    ///      what THIS account may actually use;
    ///   2. models.dev, for the ids we know of but could not fetch;
    ///   3. the compiled-in `allOpenAICodexOAuth` list, so an offline first run
    ///      still shows something usable.
    ///
    /// The old behaviour was tier 3 only, with a comment saying OAuth "cannot
    /// call /v1/models". That is true of `/v1/models`, but Codex publishes a
    /// separate endpoint that does work with an OAuth token — so a model the
    /// account gained (or lost) was invisible until someone edited the list.
    ///
    /// - Parameters:
    ///   - instanceId: provider instance, used to fetch a fresh token + account id.
    ///   - forceRefresh: a manual "Refresh" must really re-fetch, so it bypasses
    ///     the cache rather than returning what is already on screen.
    static func fetchModelsOAuth(instanceId: String, forceRefresh: Bool = false) async throws -> [LLMModel] {
        // Resolved once so the catch blocks can build the same cache key
        // without another main-actor hop (and without it being nil there).
        var resolvedAccountId: String?

        // Tier 1 — the authoritative endpoint.
        do {
            let token = try await CodexOAuthManager.shared.validAccessToken(instanceId: instanceId)
            let accountId = await MainActor.run { CodexOAuthManager.shared.accountId(instanceId: instanceId) }
            resolvedAccountId = accountId
            // Cache is keyed on token + account + client version: switching
            // accounts must not reuse the other account's catalog, and a client
            // version bump can change what the backend offers.
            let cacheKey = "codex-oauth|\(accountId ?? "-")|\(OpenAIProvider.codexClientVersion)|\(token)"

            if !forceRefresh, let cached = OpenAIModelsCache.load(credential: cacheKey) {
                logger.info("Codex discovery: returning \(cached.count) cached models")
                return cached
            }

            let fresh = try await fetchCodexBackendModels(token: token, accountId: accountId)
            if !fresh.isEmpty {
                // Fill only the gaps the endpoint left. `ModelsDevAPI.enrichModels`
                // treats models.dev as the source of truth and OVERWRITES
                // modality / context / output / reasoning — correct when the
                // input is our static list, wrong here, where the endpoint is
                // the authority and models.dev may be months stale about a model
                // that only appeared today. So enrich a copy and keep whichever
                // fields the endpoint actually stated.
                let discovered = mergeKeepingAuthoritative(fresh: fresh,
                                                           enriched: ModelsDevAPI.enrichModels(fresh))
                // [T-codex-image-models-survive-discovery] Re-append the image
                // generators. `/backend-api/codex/models` lists CHAT models
                // only — the image models reach the same account over a
                // different path entirely (the `image_generation` tool on
                // `/codex/responses`, see ModelUseOffloadBridge's
                // `isCodexImage` branch), so the endpoint has no reason to
                // mention them and does not.
                //
                // Without this, a successful tier-1 refresh REPLACED the list
                // and silently dropped gpt-image-2 and the 2.5 variants from
                // the picker — verified on device: an instance refreshed this
                // way came back with 11 chat models and no image model at all.
                // Tiers 2 and 3 were never affected, since they are built from
                // `allOpenAICodexOAuth`, which contains them.
                let models = appendBuiltInImageModels(to: discovered)
                OpenAIModelsCache.save(models, credential: cacheKey)
                // Second copy under a token-independent key so an offline
                // refresh can still serve this catalog after the token rotates.
                OpenAIModelsCache.save(models, credential: lastKnownGoodKey(instanceId: instanceId, accountId: resolvedAccountId))
                logger.info("Codex discovery: \(models.count) models from backend")
                return models
            }
            // 200 with nothing usable — fall through rather than show an empty
            // picker, but do NOT treat it as an auth problem.
            logger.warning("Codex discovery: endpoint returned no usable models — falling back")
        } catch let error as LLMError {
            // [T-codex-model-discovery] An auth failure is reported as one.
            // Silently degrading to a stale/built-in list here would show the
            // user a healthy-looking catalog for an account that can no longer
            // call anything — the failure has to surface at refresh time.
            if case .invalidAPIKey = error { throw error }
            logger.warning("Codex discovery failed (\(error.localizedDescription)) — falling back")
            if let cached = OpenAIModelsCache.load(credential: lastKnownGoodKey(instanceId: instanceId, accountId: resolvedAccountId)) {
                logger.info("Codex discovery: serving \(cached.count) previously cached models")
                return cached
            }
        } catch {
            logger.warning("Codex discovery failed (\(error.localizedDescription)) — falling back")
            if let cached = OpenAIModelsCache.load(credential: lastKnownGoodKey(instanceId: instanceId, accountId: resolvedAccountId)) {
                logger.info("Codex discovery: serving \(cached.count) previously cached models")
                return cached
            }
        }

        // Tiers 2 + 3 — models.dev metadata over the built-in ids. `enrichModels`
        // is exactly tier 2: it fills each built-in id from the models.dev
        // registry and leaves it as-is when there is no match.
        let enriched = ModelsDevAPI.enrichModels(LLMModel.allOpenAICodexOAuth)
        logger.info("Codex discovery: using built-in list (\(enriched.count) models, models.dev enriched)")
        return enriched
    }

    /// Combine endpoint truth with models.dev metadata.
    ///
    /// Field-by-field: a value the ENDPOINT stated wins; everything it left nil
    /// is taken from the enriched copy. This is the "do not let stale
    /// enrichment overwrite fresh authoritative metadata" rule from the issue,
    /// and it is why we cannot simply return `enrichModels(fresh)`.
    private static func mergeKeepingAuthoritative(fresh: [LLMModel], enriched: [LLMModel]) -> [LLMModel] {
        let byId = Dictionary(enriched.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        return fresh.map { authoritative in
            guard var merged = byId[authoritative.id] else { return authoritative }
            if authoritative.contextWindow != nil { merged.contextWindow = authoritative.contextWindow }
            if authoritative.maxOutputTokens != nil { merged.maxOutputTokens = authoritative.maxOutputTokens }
            if authoritative.supportsReasoning != nil { merged.supportsReasoning = authoritative.supportsReasoning }
            if authoritative.modalityOverride != nil { merged.modalityOverride = authoritative.modalityOverride }
            // Mutate in place rather than rebuilding: `LLMModel` also carries
            // effort-tier fields that only models.dev knows about, and a
            // re-`init` with the arguments we happen to remember would silently
            // drop them. `displayName` needs no handling — `enrichModels` never
            // replaces it, so `merged` already carries the endpoint's own name.
            return merged
        }
    }

    /// [T-codex-image-models-survive-discovery] Add the built-in Codex image
    /// generators to a discovered list, unless the endpoint already named one.
    ///
    /// Kept as an explicit, named step rather than folded into the merge: these
    /// models are not "metadata the endpoint forgot", they are a different
    /// capability that travels a different route, and a future reader needs to
    /// see that they are deliberately union'd in rather than wonder why the
    /// authoritative list is being topped up.
    ///
    /// The `contains` guard means that if Codex ever does start listing them,
    /// the endpoint's own entry wins and nothing is duplicated.
    private static func appendBuiltInImageModels(to discovered: [LLMModel]) -> [LLMModel] {
        let known = Set(discovered.map(\.id))
        let images = ModelsDevAPI.enrichModels(
            LLMModel.allOpenAICodexOAuth.filter {
                LLMModel.allCodexOAuthImageModelIDs.contains($0.id) && !known.contains($0.id)
            })
        guard !images.isEmpty else { return discovered }
        logger.info("Codex discovery: re-appended \(images.count) built-in image model(s)")
        return discovered + images
    }

    /// Stable per-instance key for the "last successful fetch" copy, so an
    /// offline refresh can still serve the previous catalog after the access
    /// token has rotated (the token is part of the primary key and therefore
    /// changes on every refresh).
    private static func lastKnownGoodKey(instanceId: String, accountId: String?) -> String {
        "codex-oauth-last|\(instanceId)|\(accountId ?? "-")"
    }

    /// GET the Codex backend's model catalogue.
    ///
    /// Headers mirror `OpenAIProvider`'s Codex request path EXACTLY — same
    /// `Version`, same `codex_cli_rs` originator and User-Agent. The reporter's
    /// probe used `originator: omp`, which is that tool's identity, not ours;
    /// sending a different fingerprint for discovery than for inference would
    /// be both dishonest and a good way to have the two disagree about which
    /// models are allowed.
    private static func fetchCodexBackendModels(token: String, accountId: String?) async throws -> [LLMModel] {
        let version = OpenAIProvider.codexClientVersion
        guard let url = URL(string: "https://chatgpt.com/backend-api/codex/models?client_version=\(version)") else {
            throw LLMError.providerError(message: "Invalid Codex models URL")
        }
        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        request.setValue(version, forHTTPHeaderField: "Version")
        request.setValue("responses=experimental", forHTTPHeaderField: "Openai-Beta")
        request.setValue("codex_cli_rs/\(version) (iOS; arm64)", forHTTPHeaderField: "User-Agent")
        request.setValue("codex_cli_rs", forHTTPHeaderField: "Originator")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        if let accountId { request.setValue(accountId, forHTTPHeaderField: "Chatgpt-Account-Id") }

        let (data, response) = try await URLSession.shared.data(for: request)
        let status = (response as? HTTPURLResponse)?.statusCode ?? -1
        guard (200..<300).contains(status) else {
            let body = String(data: data, encoding: .utf8) ?? ""
            if status == 401 || status == 403 {
                throw LLMError.invalidAPIKey(
                    detail: "Codex models HTTP \(status): \(String(body.prefix(200)))")
            }
            throw LLMError.providerError(
                message: "Codex model discovery failed (HTTP \(status)): \(body.prefix(300))")
        }
        let models = parseCodexModels(data)
        // [T-codex-ultrafast-echo] Record only entries actually offered by the
        // signed-in Codex catalogue; never derive entitlement from a generic
        // API-key model list. Replace on every successful discovery so a
        // withdrawn capability is not retained.
        let root = try? JSONSerialization.jsonObject(with: data)
        let items = codexCatalogItems(root)
        let ultrafastIds = items.filter {
            isListedInCodexCatalog($0) && SpeedTierSettings.catalogDeclaresUltrafast($0)
        }.compactMap { ($0["slug"] as? String) ?? ($0["id"] as? String) }
        SpeedTierSettings.recordCatalogUltrafast(modelIds: ultrafastIds)
        logger.info("Codex discovery: catalogue declares ultrafast for \(ultrafastIds.count) model(s)")
        return models
    }

    static let hiddenCodexVisibilities: Set<String> = ["hide", "hidden", "internal", "none"]

    static func isListedInCodexCatalog(_ item: [String: Any]) -> Bool {
        if let visibility = (item["visibility"] as? String)?.lowercased(),
           hiddenCodexVisibilities.contains(visibility) {
            return false
        }
        for flag in ["is_visible", "visible", "enabled", "available"] {
            if let value = item[flag] as? Bool, !value { return false }
        }
        return true
    }

    private static func codexCatalogItems(_ root: Any?) -> [[String: Any]] {
        if let array = root as? [[String: Any]] { return array }
        if let object = root as? [String: Any] {
            return (object["models"] as? [[String: Any]])
                ?? (object["data"] as? [[String: Any]])
                ?? []
        }
        return []
    }

    /// Map the Codex catalogue onto `LLMModel`.
    ///
    /// Tolerant of shape: the payload has been seen as a bare array and as an
    /// object wrapping `models`/`data`, and this endpoint is undocumented, so a
    /// key appearing or moving must degrade to "fewer fields", never to a throw.
    static func parseCodexModels(_ data: Data) -> [LLMModel] {
        let root = try? JSONSerialization.jsonObject(with: data)
        let items: [[String: Any]]
        if let arr = root as? [[String: Any]] {
            items = arr
        } else if let obj = root as? [String: Any] {
            items = (obj["models"] as? [[String: Any]])
                ?? (obj["data"] as? [[String: Any]])
                ?? []
        } else {
            items = []
        }

        return items.compactMap { item -> LLMModel? in
            guard let id = (item["id"] as? String) ?? (item["slug"] as? String) ?? (item["model"] as? String),
                  !id.isEmpty else { return nil }

            guard isListedInCodexCatalog(item) else { return nil }

            let display = (item["display_name"] as? String)
                ?? (item["displayName"] as? String)
                ?? (item["name"] as? String)
                ?? id
            var model = LLMModel(id: id, displayName: display, provider: "OpenAI")

            // Only the fields the endpoint actually states. Anything absent is
            // left nil so the models.dev pass below can supply it.
            if let ctx = (item["context_window"] as? Int)
                ?? (item["contextWindow"] as? Int)
                ?? ((item["limit"] as? [String: Any])?["context"] as? Int) {
                model.contextWindow = ctx
            }
            if let out = (item["max_output_tokens"] as? Int)
                ?? (item["maxOutputTokens"] as? Int)
                ?? ((item["limit"] as? [String: Any])?["output"] as? Int) {
                model.maxOutputTokens = out
            }
            if let reasoning = (item["supports_reasoning"] as? Bool)
                ?? (item["reasoning"] as? Bool) {
                model.supportsReasoning = reasoning
            }
            return model
        }
    }

    private static func performFetch(_ request: URLRequest, filterOpenAIOnly: Bool = true) async throws -> ([LLMModel], [String: String]) {
        guard let start = request.url else {
            throw LLMError.providerError(message: "Missing models URL")
        }
        // Keep the existing caller opt-in, but a requested page size does not
        // prove paging exists: the response must explicitly advertise it.
        // Neither a row count nor last_id alone is a completeness signal.
        let askedForPaging = URLComponents(url: start, resolvingAgainstBaseURL: false)?
            .queryItems?.contains { $0.name == "limit" || $0.name == "page_size" } ?? false

        let modelsArray = try await ModelPagination.collect(start: start) { url in
            var pageRequest = request
            pageRequest.url = url
            let (data, response) = try await URLSession.shared.data(for: pageRequest)
            let http = response as? HTTPURLResponse
            let statusCode = http?.statusCode ?? -1
            guard (200..<300).contains(statusCode) else {
                let body = String(data: data, encoding: .utf8) ?? ""
                logger.error("OpenAI models API error — status \(statusCode)")
                if statusCode == 401 || statusCode == 403 {
                    throw LLMError.invalidAPIKey(detail: "OpenAI HTTP \(statusCode): \(String(body.prefix(200)))")
                }
                throw LLMError.providerError(message: "Failed to fetch OpenAI models (HTTP \(statusCode)): \(body.prefix(500))")
            }
            let json = try JSONSerialization.jsonObject(with: data) as? [String: Any] ?? [:]
            guard let rows = json["data"] as? [[String: Any]] else {
                throw LLMError.decodingError(underlying: NSError(domain: "OpenAIModelsAPI", code: -1,
                    userInfo: [NSLocalizedDescriptionKey: "Missing data array in response"]))
            }
            return OpenAIModelPagination.page(items: rows, json: json, base: url,
                                              pagingEnabled: askedForPaging)
        }

        // For official OpenAI endpoints, filter to chat-capable models only.
        // For custom/third-party endpoints, return all models as-is (their IDs won't match OpenAI prefixes).
        let chatPrefixes = ["gpt-", "o1", "o3", "o4-", "codex-", "chatgpt-"]
        let excludeSuffixes = ["-instruct", "-realtime", "-audio", "-transcribe", "-tts", "-embedding"]

        let models = modelsArray.compactMap { item -> LLMModel? in
            guard let id = item["id"] as? String else { return nil }

            if filterOpenAIOnly {
                let isChatModel = chatPrefixes.contains { id.hasPrefix($0) }
                guard isChatModel else { return nil }

                let isExcluded = excludeSuffixes.contains { id.hasSuffix($0) }
                guard !isExcluded else { return nil }

                // Skip fine-tuned models
                guard !id.contains(":ft-") else { return nil }
            }

            let displayName = (item["name"] as? String) ?? modelDisplayName(from: id)

            // Parse modalities. Two wire shapes are supported:
            //   - OpenRouter: nested under `architecture.input_modalities` /
            //     `.output_modalities`, suffixed (`image_input`).
            //   - Groq / other OpenAI-compatible: TOP-LEVEL `input_modalities` /
            //     `output_modalities`, bare. Groq additionally uses voice-specific
            //     output values `transcription` (ASR) and `speech` (TTS).
            // models.dev returns bare forms too. normalizeModality folds the
            // shapes together. When the API DOES report modalities we honour them
            // verbatim — crucially NOT seeding text — so a pure-audio ASR model
            // (Whisper: input=[audio], output=[transcription]) resolves to exactly
            // `.audioInput` and is recognised as a voice model. Only when the API
            // says nothing do we fall back to the text default (load-bearing: a
            // bare default of nil would let text-only endpoints inherit the
            // provider-level `.vision` capability and emit image blocks DeepSeek
            // rejects — see note below).
            let inputArr = (item["input_modalities"] as? [String])
                ?? ((item["architecture"] as? [String: Any])?["input_modalities"] as? [String])
            let outputArr = (item["output_modalities"] as? [String])
                ?? ((item["architecture"] as? [String: Any])?["output_modalities"] as? [String])

            var modality: ModelModality = (inputArr == nil && outputArr == nil) ? [.textInput, .textOutput] : []
            if let inputs = inputArr {
                let bare = Set(inputs.map(Self.normalizeModality))
                if bare.contains("text")  { modality.insert(.textInput) }
                if bare.contains("image") { modality.insert(.imageInput) }
                if bare.contains("pdf")   { modality.insert(.pdfInput) }
                if bare.contains("audio") { modality.insert(.audioInput) }
                if bare.contains("video") { modality.insert(.videoInput) }
            }
            if let outputs = outputArr {
                let bare = Set(outputs.map(Self.normalizeModality))
                if bare.contains("text")          { modality.insert(.textOutput) }
                if bare.contains("transcription") { modality.insert(.textOutput) }   // ASR → text out
                if bare.contains("image")         { modality.insert(.imageOutput) }
                if bare.contains("audio")         { modality.insert(.audioOutput) }
                if bare.contains("speech")        { modality.insert(.audioOutput) }  // TTS → audio out
                if bare.contains("video")         { modality.insert(.videoOutput) }
            }

            // Always record the modality we computed, even when it's plain
            // text. Leaving this nil falls through to the provider-level
            // default (`knownCapabilities["OpenAI"] = .vision`), which then
            // misclassifies text-only OpenAI-compatible endpoints (DeepSeek
            // V4, Mistral, etc.) as vision-capable. The sanitize sites in
            // OpenAIAgentProvider (lines 744 / 900 / 968) then keep emitting
            // `image_url` content blocks into history, which DeepSeek
            // rejects with `unknown variant 'image_url'`. Always-write means
            // text-only endpoints stay text-only, while real OpenAI vision
            // models still get `.imageInput` from the architecture block
            // above (or from models.dev / pattern inference downstream).
            return LLMModel(id: id, displayName: displayName, provider: "OpenAI", modalityOverride: modality)
        }

        let enriched = ModelsDevAPI.enrichModels(models)
        logger.info("Fetched \(modelsArray.count) total models, \(enriched.count) returned (filterOpenAIOnly: \(filterOpenAIOnly))")
        return (enriched, ChatEndpointCatalog.declarations(modelsArray))
    }

    /// Strip `_input` / `_output` suffix and lowercase. Provider APIs are inconsistent —
    /// OpenAI returns `image_input` / `text_output` while models.dev returns bare `image`
    /// / `text`. Mirrors Android's `String.normalizeModalityName`.
    static func normalizeModality(_ raw: String) -> String {
        var s = raw.lowercased()
        if s.hasSuffix("_input") { s = String(s.dropLast("_input".count)) }
        if s.hasSuffix("_output") { s = String(s.dropLast("_output".count)) }
        return s
    }
}

// MARK: - Cache

private enum OpenAIModelsCache {

    private struct Entry: Codable {
        let models: [LLMModel]
        let date: Date
        var hints: [String: String]? = nil
    }

    private static let ttl: TimeInterval = 7 * 24 * 3600

    private static var cacheDir: URL {
        FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("com.openminis.app.openai-models-cache", isDirectory: true)
    }

    private static func cacheKey(for credential: String) -> String {
        let digest = SHA256.hash(data: Data(credential.utf8))
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    private static func cacheFile(for credential: String) -> URL {
        cacheDir.appendingPathComponent(cacheKey(for: credential) + ".json")
    }

    static func readHints(_ id: String) -> (date: Date, values: [String:String])? {
        struct IndexOnly: Decodable { let date: Date; let hints: [String:String]? }
        guard let data = try? Data(contentsOf: cacheFile(for: id), options: .mappedIfSafe),
              let entry = try? JSONDecoder().decode(IndexOnly.self, from: data),
              (0..<ttl).contains(Date().timeIntervalSince(entry.date)), let hints = entry.hints else { return nil }
        return (entry.date, hints)
    }

    static func load(credential: String) -> [LLMModel]? {
        let file = cacheFile(for: credential)
        guard let data = try? Data(contentsOf: file),
              let entry = try? JSONDecoder().decode(Entry.self, from: data),
              (0..<ttl).contains(Date().timeIntervalSince(entry.date)) else {
            return nil
        }
        if let hints = entry.hints {
            ChatEndpointCatalog.publish(hints, id: credential, date: entry.date)
        }
        return entry.models
    }

    static func save(_ models: [LLMModel], credential: String, hints: [String: String]? = nil) {
        let entry = Entry(models: models, date: Date(), hints: hints)
        guard let data = try? JSONEncoder().encode(entry) else { return }
        try? FileManager.default.createDirectory(at: cacheDir, withIntermediateDirectories: true)
        try? data.write(to: cacheFile(for: credential), options: .atomic)
    }
}

// Only endpoint capabilities explicitly supplied by THIS model's directory.
// Never infer them from a model name, a different publisher or a URL in metadata.
enum ChatEndpointCatalog {
    static func declarations(_ rows: [[String:Any]]) -> [String:String] {
        var results = [String:String]()
        var visited = Set<String>()
        for row in rows {
            guard let id = row["id"] as? String, !id.isEmpty else { continue }
            var found = Set<String>()
            var conflict = false
            for field in ["supported_endpoints", "supported_endpoint_types", "supported_endpoint", "supported_api", "supported_apis"] {
                guard let raw = row[field] else { continue }
                let labels: [String]
                if let label = raw as? String { labels = [label] }
                else if let array = raw as? [String] { labels = array }
                else { conflict = true; break }
                var known = Set<String>()
                for label in labels {
                    switch label.lowercased().trimmingCharacters(in: .whitespacesAndNewlines) {
                    case "responses", "responses_api", "responses api", "/responses", "/v1/responses", "v1/responses", "openai-response", "openai-responses":
                        known.insert("responses")
                    case "chat_completions", "chatcompletions", "chat completions", "chat/completions", "/chat/completions", "/v1/chat/completions", "v1/chat/completions", "openai-chat":
                        known.insert("chatCompletions")
                    case "openai" where field == "supported_endpoint_types": known.insert("chatCompletions")
                    default: continue
                    }
                }
                if known.isEmpty || (!found.isEmpty && known != found) { conflict = true; break }
                found = known
            }
            let value: String? = conflict ? nil : (found.count == 2 ? "both" : found.first)
            if visited.insert(id).inserted { results[id] = value }
            else if results[id] != value { results[id] = nil }
        }
        return results
    }

    static func initial(verified: ProviderChatAPIFormat?, url: ProviderChatAPIFormat?,
                        declaration: String?, preference: ProviderChatAPIMode) -> ProviderChatAPIFormat {
        // A deliberate change invalidates the verified records. Never write the
        // correction back into the provider-wide preference or another model.
        if let verified { return verified }
        if preference == .responses { return .responses }
        if preference == .chatCompletions { return .chatCompletions }
        return url ?? (declaration == "responses" ? .responses : .chatCompletions)
    }

    static func endpoint(_ raw: String) -> ProviderChatAPIFormat? {
        guard let url = URLComponents(string: raw), url.host?.isEmpty == false,
              url.user == nil, url.password == nil,
              url.scheme?.lowercased() == "https" || (url.scheme?.lowercased() == "http" && ["localhost", "127.0.0.1", "::1", "[::1]"].contains(url.host ?? "")) else { return nil }
        let path = url.percentEncodedPath.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        if path == "responses" || path.hasSuffix("/responses") { return .responses }
        if path == "chat/completions" || path.hasSuffix("/chat/completions") { return .chatCompletions }
        return nil
    }

    static func listSource(_ raw: String, appendV1: Bool) -> (base: String, appendV1: Bool) {
        guard let format = endpoint(raw), var url = URLComponents(string: raw) else { return (raw, appendV1) }
        var path = url.percentEncodedPath
        while path.hasSuffix("/") { path.removeLast() }
        let suffix = format == .responses ? "/responses" : "/chat/completions"
        url.percentEncodedPath = String(path.dropLast(suffix.count))
        return (url.string ?? raw, false)
    }

    static func catalogID(base: String?, appendV1: Bool, key: String, userAgent: String? = nil) -> String {
        let address = base ?? "https://api.openai.com"
        return ProviderResponsesCompatibility.scope(["model-endpoints-v1", address, String(appendV1), userAgent ?? "", key])
    }

    // Cache a small index, not a second model list. Never retain the key or URL.
    private final class Index: @unchecked Sendable {
        let lock = NSLock()
        var rows = [String:(Date, [String:String])]()
    }
    private static let index = Index()
    static let didChange = Notification.Name("MinisEndpointDirectoryChanged")
    static func publish(_ hints: [String:String], id: String, date: Date) {
        index.lock.lock()
        if let prior = index.rows[id], prior.0 >= date { index.lock.unlock(); return }
        if index.rows.count >= 48, let oldest = index.rows.min(by: { $0.value.0 < $1.value.0 })?.key {
            index.rows[oldest] = nil
        }
        index.rows[id] = (date, hints)
        index.lock.unlock()
        DispatchQueue.main.async { NotificationCenter.default.post(name: didChange, object: nil) }
    }
    static func hints(id: String) -> [String:String] {
        index.lock.lock(); let row = index.rows[id]; index.lock.unlock()
        if let row { return (0..<604800.0).contains(Date().timeIntervalSince(row.0)) ? row.1 : [:] }
        guard !Thread.isMainThread else {
            DispatchQueue.global(qos: .utility).async { _ = hints(id: id) }
            return [:]
        }
        // On a cold launch read only the optional index, not all model structs.
        guard let entry = OpenAIModelsCache.readHints(id) else { return [:] }
        publish(entry.values, id: id, date: entry.date)
        index.lock.lock(); defer { index.lock.unlock() }
        return index.rows[id]?.1 ?? [:]
    }
    static func hint(model: String, base: String, appendV1: Bool, key: String, userAgent: String? = nil) -> String? {
        hints(id: catalogID(base: base, appendV1: appendV1, key: key, userAgent: userAgent))[model]
    }
}
