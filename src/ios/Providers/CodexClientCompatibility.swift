import Foundation
import CryptoKit

/// Internal supported wire profiles behind the ORIGINAL Codex switch, no new UI.
/// The released interactive profile is pinned to openai/codex rust-v0.177.4,
/// commit 50c90d2e9294930c2a5ee77eb106498f1e2a096e. The old capture stays intact.
enum CodexClientCompatibility {
    enum Profile: String, Codable, Sendable { case legacy, interactive, tui }
    static let interactiveMode = "codex_interactive"
    static let clientVersion = "0.177.4"
    static let originator = "codex_cli_rs"

    static func modeAfterToggle(wasEnabled: Bool, mode: String?, enabled: Bool) -> String? {
        // Preserve an old working switch even if it is closed before its first
        // post-update request could create a verified receipt.
        if wasEnabled, mode == nil { return "legacy" }
        guard enabled else { return mode }
        if mode == "legacy" { return mode }
        return interactiveMode
    }

    static func initial(scope: String?, mode: String?, preserveExistingLegacy: Bool = false) -> Profile {
        if let scope, let saved = History.shared.profile(for: scope) { return saved }
        // Only grandfather an already-enabled, pre-update switch. New enables
        // default to the released interactive profile; confirmed sites win.
        if preserveExistingLegacy, mode == nil || mode == "legacy" { return .legacy }
        return .interactive
    }

    static func alternative(_ profile: Profile, status: Int, body: String,
                            attempts: Int, emittedEvents: Bool, enabled: Bool) -> Profile? {
        guard enabled, !emittedEvents, attempts == 0,
              ProviderClientAdmissionRejection.matches(status: status, body: body) else { return nil }
        guard let data = body.data(using: .utf8),
              let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let error = root["error"] as? [String: Any] else { return nil }
        let required = error["required_originator"] as? String
        // Only known official wire profiles. Never use arbitrary server text
        // as a header, and never turn a generic Batch denial into exec.
        if required == "codex-tui", profile != .tui { return .tui }
        if required == originator, profile != .interactive { return .interactive }
        if required == CodexClientMask.originator, profile != .legacy { return .legacy }
        if required != nil { return nil }
        let message = (error["message"] as? String ?? "").lowercased()
        // This stable admission notice explicitly lists the supported TUI;
        // the user's Keyruo CLI->TUI success supplies the controlled lead.
        let allowsTUI = message.contains("codex-tui") || message.contains("codex desktop/tui")
        if allowsTUI, profile != .tui { return .tui }
        if profile == .legacy { return .interactive }
        return nil
    }

    static func validVersion(_ version: String) -> Bool {
        guard version.utf8.count <= 24 else { return false }
        let pieces = version.split(separator: ".", omittingEmptySubsequences: false)
        return pieces.count == 3 && pieces.allSatisfy {
            !$0.isEmpty && $0.utf8.allSatisfy { (48...57).contains($0) } && Int($0).map { $0 <= 999_999 } == true
        }
    }
    static func isOlder(_ version: String, than other: String) -> Bool {
        guard validVersion(version), validVersion(other) else { return false }
        let left = version.split(separator: ".").map { Int($0)! }
        let right = other.split(separator: ".").map { Int($0)! }
        for i in 0..<3 { if left[i] != right[i] { return left[i] < right[i] } }
        return false
    }
    static func originator(for profile: Profile) -> String { profile == .tui ? "codex-tui" : originator }
    static func userAgent(version: String = clientVersion, osVersion: String, profile: Profile = .interactive) -> String {
        // Same wire form, without fictional Ubuntu/x86_64/security claims.
        // Public OS metadata must not introduce non-ASCII or control headers.
        let os = osVersion.unicodeScalars.prefix(96).map { (32...126).contains($0.value) ? String($0) : "_" }.joined()
        let wireVersion = validVersion(version) ? version : clientVersion
        return "\(originator(for: profile))/\(wireVersion) (iOS \(os); arm64)"
    }

    struct Context {
        let capture: CodexClientMask.Context
        let sessionId: String
        let cacheKey: String
        let turnId: String

        init(providerId: String, body: [String: Any], session: String?, turnId: String? = nil) {
            capture = CodexClientMask.context(providerId: providerId, body: body)
            self.turnId = turnId ?? capture.turnId
            let existing = (body["prompt_cache_key"] as? String).flatMap { $0.isEmpty ? nil : $0 }
            if let session, !session.isEmpty { sessionId = session.lowercased() }
            else if let existing { sessionId = CodexClientMask.uuidShaped(existing) ? existing.lowercased() : CodexClientMask.derivedUUID(from: "thread:" + existing) }
            else { sessionId = UUID().uuidString.lowercased() } // one standalone request, not every request of a provider
            cacheKey = existing ?? sessionId
        }

        var metadataJSON: String {
            let fields: [String: Any] = [
                "installation_id": capture.installationId,
                "session_id": sessionId, "thread_id": sessionId,
                "turn_id": turnId, "root_turn_id": turnId,
                "window_id": "\(sessionId):0", "window_number": 0,
                "context_window_id": CodexClientMask.derivedUUID(from: "ctx:" + sessionId),
                "request_kind": "turn", "thread_source": "user",
                "turn_started_at_unix_ms": capture.startedAtMillis,
                "model": capture.model,
            ]
            guard let data = try? JSONSerialization.data(withJSONObject: fields, options: [.sortedKeys]),
                  let text = String(data: data, encoding: .utf8) else { return "{}" }
            return text
        }
        func headers(streaming: Bool, osVersion: String, version: String = CodexClientCompatibility.clientVersion,
                     profile: Profile = .interactive) -> [String: String] {
            ["User-Agent": CodexClientCompatibility.userAgent(version: version, osVersion: osVersion, profile: profile),
             "originator": CodexClientCompatibility.originator(for: profile),
             "session-id": cacheKey, "thread-id": sessionId,
             "x-client-request-id": capture.turnId,
             "x-codex-installation-id": capture.installationId,
             "x-codex-window-id": "\(sessionId):0",
             "x-codex-turn-metadata": metadataJSON,
             "Accept": streaming ? "text/event-stream" : "application/json"]
        }
        func apply(to original: [String: Any]) -> [String: Any] {
            var body = original
            body["client_metadata"] = [
                "session_id": sessionId, "thread_id": sessionId,
                "turn_id": turnId, "root_turn_id": turnId,
                "x-codex-installation-id": capture.installationId,
                "x-codex-window-id": "\(sessionId):0",
                "x-codex-turn-metadata": metadataJSON,
            ]
            body["prompt_cache_key"] = cacheKey
            // Do not replace the user's input, tools, instructions or model.
            return body
        }
    }

    /// A real complete text/tool response is required before remembering a profile.
    /// A 200 header, reasoning-only, refusal, incomplete stream or late error is not proof.
    static func completedResponse(_ response: [String: Any]) -> Bool {
        guard response["status"] as? String == "completed",
              response["error"] == nil || response["error"] is NSNull,
              let items = response["output"] as? [[String: Any]], !items.isEmpty else { return false }
        var validContent = false
        var callIDs = Set<String>()
        for item in items {
            if let status = item["status"] as? String, status != "completed" { return false }
            switch item["type"] as? String {
            case "message":
                guard let parts = item["content"] as? [[String: Any]] else { return false }
                for part in parts {
                    if part["type"] as? String == "refusal" { return false }
                    if part["type"] as? String == "output_text", let text = part["text"] as? String,
                       !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { validContent = true }
                }
            case "function_call":
                guard let id = item["call_id"] as? String, !id.isEmpty, callIDs.insert(id).inserted,
                      let name = item["name"] as? String, !name.isEmpty,
                      let args = item["arguments"] as? String, let data = args.data(using: .utf8),
                      (try? JSONSerialization.jsonObject(with: data)) is [String: Any] else { return false }
                validContent = true
            case "reasoning": break
            default: return false
            }
        }
        return validContent
    }

    struct StreamProof {
        private var terminal: [String: Any]?
        private var rejected = false
        mutating func observe(_ line: String) {
            // Only the final envelope needs parsing; do not parse every delta.
            guard line.hasPrefix("data:"), line.utf8.count <= 262_144,
                  line.contains("response.completed") || line.contains("response.failed")
                    || line.contains("response.incomplete") || line.contains("\"error\"") else { return }
            let json = line.dropFirst(5).trimmingCharacters(in: .whitespaces)
            guard let data = json.data(using: .utf8),
                  let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { rejected = true; return }
            switch root["type"] as? String {
            case "response.completed": terminal = root["response"] as? [String: Any]
            case "response.failed", "response.incomplete", "error": rejected = true
            default: break
            }
        }
        var isComplete: Bool { !rejected && terminal.map(CodexClientCompatibility.completedResponse) == true }
    }

    /// One logical request owns its profile, IDs and bounded correction. It is
    /// never stored on a shared provider, so concurrent chats cannot overwrite it.
    final class Request: @unchecked Sendable {
        let scope: String?
        private let lock = NSLock()
        private var selected: Profile
        private var selectedVersion: String
        private var context: Context?
        private var corrections = 0
        init(scope: String?, mode: String?, preserveExistingLegacy: Bool = false) {
            self.scope = scope
            if let saved = scope.flatMap({ CodexClientCompatibility.History.shared.receipt(for: $0) }) {
                selected = saved.profile; selectedVersion = saved.version
            } else {
                selected = CodexClientCompatibility.initial(scope: nil, mode: mode,
                    preserveExistingLegacy: preserveExistingLegacy)
                selectedVersion = selected == .legacy ? CodexClientMask.clientVersion : CodexClientCompatibility.clientVersion
            }
        }
        var profile: Profile { lock.lock(); defer { lock.unlock() }; return selected }
        var version: String { lock.lock(); defer { lock.unlock() }; return selectedVersion }
        var attempts: Int { lock.lock(); defer { lock.unlock() }; return corrections }
        func prepare(providerId: String, body: [String: Any], session: String?, turnId: String? = nil) -> (Profile, Context) {
            lock.lock(); defer { lock.unlock() }
            let value = context ?? Context(providerId: providerId, body: body, session: session, turnId: turnId)
            context = value
            return (selected, value)
        }
        func correct(status: Int, body: String, allowed: Bool) -> Bool {
            lock.lock(); defer { lock.unlock() }
            // Known client-type evidence is stronger than guessing from an old
            // version string: match that profile and update its version together.
            if let next = CodexClientCompatibility.alternative(selected, status: status, body: body,
                attempts: corrections, emittedEvents: false, enabled: allowed) {
                selected = next
                selectedVersion = next == .legacy ? CodexClientMask.clientVersion : CodexClientCompatibility.clientVersion
                corrections += 1; return true
            }
            // Do not update a known-good version just because an App update
            // brings another one. Only an explicit admission refusal may do it.
            if allowed, corrections == 0, selected != .legacy,
               ProviderClientAdmissionRejection.matches(status: status, body: body),
               CodexClientCompatibility.isOlder(selectedVersion, than: CodexClientCompatibility.clientVersion) {
                selectedVersion = CodexClientCompatibility.clientVersion
                corrections += 1; return true
            }
            return false
        }
        @discardableResult
        func remember(complete: Bool, allowed: Bool) -> Bool {
            guard let scope else { return false }
            lock.lock(); let profile = selected; let version = selectedVersion; lock.unlock()
            return CodexClientCompatibility.History.shared.remember(profile, scope: scope, complete: complete,
                cancelled: !allowed, version: version)
        }
    }

    final class History: @unchecked Sendable {
        static let shared = History()
        private let lock = NSLock()
        private let defaults: UserDefaults
        private let key = "codexClientMask.verifiedProfiles.v1"
        init(defaults: UserDefaults = .standard) { self.defaults = defaults }
        private func validScope(_ scope: String) -> Bool {
            scope.utf8.count == 64 && scope.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
        }
        struct Receipt: Sendable { let profile: Profile; let version: String }
        private static func decode(_ raw: String) -> Receipt? {
            if raw == Profile.legacy.rawValue { return Receipt(profile: .legacy, version: CodexClientMask.clientVersion) }
            // The unversioned v1 format was introduced with 0.177.4. Keep that
            // version on later upgrades rather than silently rewriting it.
            if raw == Profile.interactive.rawValue { return Receipt(profile: .interactive, version: "0.177.4") }
            let fields = raw.split(separator: "@", omittingEmptySubsequences: false)
            guard fields.count == 2, let profile = Profile(rawValue: String(fields[0])),
                  CodexClientCompatibility.validVersion(String(fields[1])),
                  profile != .legacy || String(fields[1]) == CodexClientMask.clientVersion else { return nil }
            return Receipt(profile: profile, version: String(fields[1]))
        }
        private func rows() -> [String: String] {
            guard let data = defaults.data(forKey: key), data.count <= 48_000,
                  let values = try? JSONDecoder().decode([String: String].self, from: data),
                  values.count <= 256, values.allSatisfy({ validScope($0.key) && Self.decode($0.value) != nil }) else { return [:] }
            return values
        }
        func receipt(for scope: String) -> Receipt? {
            guard validScope(scope) else { return nil }
            lock.lock(); defer { lock.unlock() }
            return rows()[scope].flatMap(Self.decode)
        }
        func profile(for scope: String) -> Profile? { receipt(for: scope)?.profile }
        @discardableResult
        func remember(_ profile: Profile, scope: String, complete: Bool, cancelled: Bool,
                      version: String? = nil) -> Bool {
            guard complete, !cancelled, validScope(scope) else { return false }
            let selectedVersion = version ?? (profile == .legacy ? CodexClientMask.clientVersion : CodexClientCompatibility.clientVersion)
            guard let receipt = Self.decode(profile.rawValue + "@" + selectedVersion), receipt.profile == profile else { return false }
            lock.lock(); defer { lock.unlock() }
            var values = rows(); values[scope] = profile.rawValue + "@" + selectedVersion
            while values.count > 256, let first = values.keys.sorted().first(where: { $0 != scope }) { values.removeValue(forKey: first) }
            guard let data = try? JSONEncoder().encode(values) else { return false }
            defaults.set(data, forKey: key)
            return defaults.data(forKey: key) == data
        }
    }
}
