import Foundation

// MARK: - Zhipu GLM-TTS  [FEAT-261104-04]
//
// POST https://open.bigmodel.cn/api/paas/v4/audio/speech, Bearer auth, body
// {model:"glm-tts", input, voice, response_format}; a non-streaming 200 is the
// audio itself (voice_pack/zhipu/02_文本转语音API.txt). Zhipu instances used to
// fall through to the generic provider, which composed
// `.../api/paas/v4/v1/audio/speech` (404). Only speech synthesis is Zhipu's
// own here: recognition stays exactly as the generic provider sent it.
final class ZhipuVoiceProvider: VoiceProvider {
    override func defaultVoiceOutputModel() -> String { CustomVoiceProtocols.zhipuModel }
    override func defaultVoiceOutputVoice() -> String { CustomVoiceProtocols.zhipuDefaultVoice }

    override func buildVoiceOutputRequest(_ request: VoiceOutputRequest) throws -> URLRequest {
        let urlStr = CustomVoiceProtocols.zhipuSpeechURL(base: effectiveBaseURL())
        guard let url = URL(string: urlStr) else {
            throw VoiceProviderError.parseError("Invalid URL: \(urlStr)")
        }
        var urlRequest = URLRequest(url: url)
        urlRequest.httpMethod = "POST"
        urlRequest.setValue("application/json", forHTTPHeaderField: "Content-Type")
        applyVoiceAuth(&urlRequest)
        let pick = CustomVoiceProtocols.zhipuModelAndVoice(model: request.model, voice: request.voice)
        urlRequest.httpBody = try JSONSerialization.data(withJSONObject: CustomVoiceProtocols.zhipuBody(
            model: pick.model, voice: pick.voice, text: request.input, speed: request.speed))
        return urlRequest
    }

    override func isAuthFailure(status: Int, body: Data?) -> Bool {
        if CustomVoiceProtocols.zhipuFailure(body: body) != nil { return false }
        return super.isAuthFailure(status: status, body: body)
    }

    override func synthesize(_ request: VoiceOutputRequest) async throws -> Data {
        let urlRequest = try buildVoiceOutputRequest(request)
        do {
            return try await executeRequest(urlRequest)   // WAV bytes
        } catch let VoiceProviderError.httpError(status, body) {
            if let message = CustomVoiceProtocols.zhipuFailure(body: body) {
                throw VoiceProviderError.service(message)
            }
            throw VoiceProviderError.httpError(status, body)
        }
    }
}

// MARK: - Fish Audio (OpenAI-compatible layer)  [FEAT-261105-02]
//
// https://api.fish.audio/compat/v1 speaks the OpenAI protocol: Bearer auth,
// POST /audio/speech and /audio/transcriptions. Only the defaults, the
// model/voice pick and the error text are Fish's own; the request shapes are
// the base class's.
final class FishAudioVoiceProvider: VoiceProvider {
    override func defaultVoiceInputModel() -> String  { CustomVoiceProtocols.fishASRModel }
    override func defaultVoiceOutputModel() -> String { CustomVoiceProtocols.fishTTSModel }
    override func defaultVoiceOutputVoice() -> String { "" }

    /// Always the compat base, so the base class's `/v1/audio/...` paths join
    /// to `.../compat/v1/audio/...` (its /v1 de-duplication), never /v1/v1.
    override func effectiveBaseURL() -> String {
        CustomVoiceProtocols.fishCompatBase(super.effectiveBaseURL())
    }

    override func buildVoiceOutputRequest(_ request: VoiceOutputRequest) throws -> URLRequest {
        let urlStr = composedURLString(path: voiceOutputEndpointPath())
        guard let url = URL(string: urlStr) else {
            throw VoiceProviderError.parseError("Invalid URL: \(urlStr)")
        }
        var urlRequest = URLRequest(url: url)
        urlRequest.httpMethod = "POST"
        urlRequest.setValue("application/json", forHTTPHeaderField: "Content-Type")
        applyVoiceAuth(&urlRequest)
        let pick = CustomVoiceProtocols.fishModelAndVoice(model: request.model, voice: request.voice)
        urlRequest.httpBody = try JSONSerialization.data(withJSONObject: CustomVoiceProtocols.fishBody(
            model: pick.model, voice: pick.voice, text: request.input,
            format: CustomVoiceProtocols.fishFormat(request.responseFormat.rawValue), speed: request.speed))
        return urlRequest
    }

    /// 401 gets Fish's own message below; 403 stays "check the API key".
    override func isAuthFailure(status: Int, body: Data?) -> Bool {
        status == 401 ? false : super.isAuthFailure(status: status, body: body)
    }

    override func synthesize(_ request: VoiceOutputRequest) async throws -> Data {
        do {
            return try await super.synthesize(request)
        } catch let VoiceProviderError.httpError(status, body) {
            if let message = CustomVoiceProtocols.fishFailure(status: status, body: body, synthesis: true) {
                throw VoiceProviderError.service(message)
            }
            throw VoiceProviderError.httpError(status, body)
        }
    }

    override func transcribe(_ request: VoiceInputRequest) async throws -> VoiceInputResponse {
        do {
            return try await super.transcribe(request)
        } catch let VoiceProviderError.httpError(status, body) {
            if let message = CustomVoiceProtocols.fishFailure(status: status, body: body, synthesis: false) {
                throw VoiceProviderError.service(message)
            }
            throw VoiceProviderError.httpError(status, body)
        }
    }
}

// BEGIN CustomVoiceProtocols: official Zhipu and Fish Audio subset
enum CustomVoiceProtocols {
    /// "<Vendor> voice error <code>: <reason>" - what the read-aloud capsule
    /// and Quick Test show.
    static func failure(_ vendor: String, _ code: String, _ reason: String) -> String {
        AppLocalized("\(vendor) voice error \(code): \(reason)",
                     comment: "Speech synthesis failed with the vendor's own error code; the last part says why")
    }

    static var reasonVoiceNotFound: String {
        AppLocalized("The voice ID does not exist in this account. Check the ID you entered.",
                     comment: "Vendor TTS error: unknown voice id")
    }
    static var reasonVoiceDenied: String {
        AppLocalized("This account is not allowed to use this voice.", comment: "Vendor TTS error: voice not authorised")
    }
    static var reasonConcurrency: String {
        AppLocalized("Too many requests at once for this plan. Try again shortly.", comment: "Vendor TTS error: concurrency limit")
    }
    static var reasonBalance: String {
        AppLocalized("Not enough balance or credits on the account.", comment: "Vendor TTS error: out of credit")
    }
    static var reasonBadKey: String {
        AppLocalized("The API key is invalid.", comment: "Vendor TTS error: key rejected")
    }

    // MARK: Zhipu

    static let zhipuModel = "glm-tts"
    static let zhipuDefaultVoice = "tongtong"

    /// Origin of the configured chat base (`/api/paas/v4`, `/api/coding/paas/v4`
    /// ...) plus the documented path.
    static func zhipuSpeechURL(base: String) -> String {
        let origin: String
        if let parts = URLComponents(string: base), let scheme = parts.scheme, let host = parts.host, !host.isEmpty {
            origin = "\(scheme)://\(host)" + (parts.port.map { ":\($0)" } ?? "")
        } else {
            origin = "https://open.bigmodel.cn"
        }
        return origin + "/api/paas/v4/audio/speech"
    }

    /// `model` is always "glm-tts" (the only documented value). The voice
    /// field takes system and cloned voices alike, and cloned ids have no
    /// documented shape (only the example "voice_clone_20240315_143052_001"),
    /// so an entry id that is not the model is sent as the voice verbatim.
    static func zhipuModelAndVoice(model: String?, voice: String?) -> (model: String, voice: String) {
        let entry = model?.trimmingCharacters(in: .whitespaces) ?? ""
        if entry.isEmpty || entry.lowercased().hasPrefix(zhipuModel) {
            let v = voice?.trimmingCharacters(in: .whitespaces) ?? ""
            return (zhipuModel, (v.isEmpty || v == entry) ? zhipuDefaultVoice : v)
        }
        return (zhipuModel, entry)
    }

    /// The documented example body (voice_pack/zhipu/02_文本转语音API.txt):
    /// wav, since a bare pcm answer carries no sample rate for the player.
    static func zhipuBody(model: String, voice: String, text: String, speed: Float?) -> [String: Any] {
        var body: [String: Any] = ["model": model, "input": text, "voice": voice, "response_format": "wav"]
        if let speed { body["speed"] = speed }
        return body
    }

    /// `{"error":{"code","message"}}`, e.g. 1214 "音色id不存在"
    /// (voice_pack/zhipu/01_GLM-TTS指南.txt).
    static func zhipuFailure(body: Data?) -> String? {
        guard let body,
              let obj = try? JSONSerialization.jsonObject(with: body) as? [String: Any],
              let error = obj["error"] as? [String: Any] else { return nil }
        let code = (error["code"] as? String) ?? (error["code"] as? Int).map(String.init) ?? ""
        guard !code.isEmpty else { return nil }
        let message = (error["message"] as? String) ?? ""
        return failure("Zhipu", code, code == "1214" ? reasonVoiceNotFound : (message.isEmpty ? code : message))
    }

    // MARK: Fish Audio  [FEAT-261105-02]
    //
    // The OpenAI-protocol compatibility layer (voice_pack/fishaudio/
    // 25_compat_openai.txt, compat_capabilities.txt). Every Fish voice - library,
    // cloned or designed - is one opaque id that goes in `voice`, so there is no
    // id shape to recognise: an entry id is either a model name or a voice id.

    static let fishTTSModel = "fish-audio/s2.1-pro-free"
    static let fishASRModel = "fish-audio/transcribe-1"
    /// The OpenAI names the layer accepts as aliases for fish-audio/s2.1-pro
    /// (and, for ASR, fish-audio/transcribe-1). Any other non-Fish name is a 400.
    static let fishModelAliases: Set<String> = [
        "tts-1", "tts-1-hd", "gpt-4o-mini-tts",
        "whisper-1", "gpt-4o-transcribe", "gpt-4o-mini-transcribe",
    ]

    /// Whether an entry id names a model rather than a voice.
    static func fishIsModelId(_ id: String) -> Bool {
        let lower = id.trimmingCharacters(in: .whitespaces).lowercased()
        return lower.hasPrefix("fish-audio/") || fishModelAliases.contains(lower)
    }

    /// `model` and `voice` for a speech request. Read-aloud sends the entry id
    /// as both: a model entry speaks the model's default voice (`""`, as in
    /// the docs - never the model name, which is a 400); any other entry id is
    /// a pasted voice id, read by the free default model.
    static func fishModelAndVoice(model: String?, voice: String?) -> (model: String, voice: String) {
        let entry = model?.trimmingCharacters(in: .whitespaces) ?? ""
        if !entry.isEmpty, !fishIsModelId(entry) { return (fishTTSModel, entry) }
        let v = voice?.trimmingCharacters(in: .whitespaces) ?? ""
        let pickedVoice = (v.isEmpty || fishIsModelId(v)) ? "" : v
        return (entry.isEmpty ? fishTTSModel : entry, pickedVoice)
    }

    /// The compatibility base (`…/compat/v1`, `…/compat/api/v1`,
    /// `…/compat/openai/v1`) as configured. A base without `/compat` (the user
    /// typed just `https://api.fish.audio`, the native API host) is pointed at
    /// `/compat/v1` on the same host, since the native API has no
    /// /audio/speech; a bare `/compat` gets its `/v1`.
    static func fishCompatBase(_ base: String) -> String {
        var b = base.trimmingCharacters(in: .whitespaces)
        while b.hasSuffix("/") { b.removeLast() }
        if b.lowercased().contains("/compat") {
            return b.lowercased().hasSuffix("/compat") ? b + "/v1" : b
        }
        guard let parts = URLComponents(string: b), let scheme = parts.scheme,
              let host = parts.host, !host.isEmpty else { return "https://api.fish.audio/compat/v1" }
        return "\(scheme)://\(host)" + (parts.port.map { ":\($0)" } ?? "") + "/compat/v1"
    }

    /// mp3 | wav | opus | pcm | pcm16 are served; aac is refused with a 400, so
    /// it becomes mp3. mp3 is what every cloud caller asks for: a WAV answer
    /// carries a placeholder header (sizes 4294967076 / 4294967040).
    static func fishFormat(_ requested: String) -> String {
        ["mp3", "wav", "opus"].contains(requested) ? requested : "mp3"
    }

    static func fishBody(model: String, voice: String, text: String, format: String, speed: Float?) -> [String: Any] {
        var body: [String: Any] = ["model": model, "input": text, "voice": voice, "response_format": format]
        if let speed { body["speed"] = speed }
        return body
    }

    /// Errors are the OpenAI envelope `{"error":{"code":<int>,"message","type"}}`
    /// (25_compat_openai.txt "Error handling"); the status codes mean what
    /// 29_errors.txt says. Named reasons for the codes a user can act on;
    /// nil keeps the existing handling (403, 404, 5xx, ...).
    /// `synthesis` = a speech request: its 400 is almost always the voice id.
    static func fishFailure(status: Int, body: Data?, synthesis: Bool) -> String? {
        let reason: String
        switch status {
        case 400 where synthesis:
            reason = AppLocalized("The voice ID is invalid. Check the ID you entered; preset names such as nova cannot be used.",
                                  comment: "Fish Audio TTS error 400: unknown voice id")
        case 401:
            reason = reasonBadKey
        case 402:
            reason = AppLocalized("This model has no credit on the account. Use fish-audio/s2.1-pro-free, or add API credit on fish.audio.",
                                  comment: "Fish Audio error 402; keep fish-audio/s2.1-pro-free as is")
        case 429:
            reason = AppLocalized("Too many requests at once (the Starter tier allows 5). Try again shortly.",
                                  comment: "Fish Audio error 429: concurrency limit")
        default:
            return nil
        }
        return failure("Fish Audio", "\(status)", reason)
    }

}
// END CustomVoiceProtocols
