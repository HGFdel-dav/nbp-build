import CryptoKit
import Foundation
import UIKit
import ImageIO
import UniformTypeIdentifiers

private let logger = AppLogger(category: "AIChatVM")

// MARK: - Request-level image budget + Minis paths + tool-output offload

extension AIChatViewModel {

    // MARK: - Request-level image budget

    /// One image part scoped for budget planning. Mirrors Android's
    /// ImageBudget.BudgetImage so the cross-platform algorithm is
    /// identical. linuxPath optional — missing means "no offload mirror
    /// yet; spill if dropped".
    private struct BudgetImage {
        let data: Data
        let linuxPath: String?
        let mimeType: String
    }

    /// Result of [planRequestBudget]. `droppedIds` are chronological image
    /// indices, distinct even for identical bytes or repeated attachments.
    private struct RequestBudgetPlan {
        let droppedIds: Set<Int>
        let droppedPaths: [Int: String?]
        /// [T-image-budget-base64] Both are BASE64 byte counts (wire size),
        /// matching the unit the budget is expressed in. Log/diagnostic only.
        let keptBytes: Int
        let elidedBytes: Int
        let droppedCount: Int
        let totalCount: Int
        // Only admitted replacements retain bytes. Failed slots carry a reason,
        // never the original bytes. Both dicts use the same position as elision.
        var replacements: [Int: BudgetImage] = [:]
        var failed: [Int: String] = [:]
        var mutated: Bool { droppedCount > 0 || !replacements.isEmpty || !failed.isEmpty }
    }

    private static func planRequestBudget(
        _ images: [BudgetImage],
        maxBytes: Int = kRequestImageMaxBytes,
        perImageMaxBytes: Int? = nil
    ) -> RequestBudgetPlan {
        guard !images.isEmpty else {
            return RequestBudgetPlan(droppedIds: [], droppedPaths: [:], keptBytes: 0, elidedBytes: 0, droppedCount: 0, totalCount: 0)
        }
        var replacements: [Int: BudgetImage] = [:]
        var failed: [Int: String] = [:]
        let rawLimit = rawBytesForBase64Budget(kPerImageMaxBytes)
        var dropped = Set<Int>()
        var droppedPaths: [Int: String?] = [:]
        var kept = 0
        var elided = 0
        // Walk latest → eldest so most-recent images win the budget.
        let imageCap = min(kPerImageMaxBytes, perImageMaxBytes ?? kPerImageMaxBytes)
        for id in images.indices.reversed() {
            // Validate the very bytes we are about to charge. A tighter retry
            // cap excludes an image, it never recompresses it or discounts it.
            let source = images[id]
            let ready = ModelImageGate.prepare(source.data, maxBytes: rawLimit)
            guard let data = ready.data, let mime = ready.mimeType else {
                failed[id] = ready.reason
                continue
            }
            let img = BudgetImage(data: data, linuxPath: source.linuxPath, mimeType: mime)
            // [T-image-budget-base64] Count Base64, not raw bytes, on the wire.
            let effective = min(estimatedBase64Length(img.data.count), kPerImageMaxBytes)
            if maxBytes > 0, imageCap > 0, effective <= imageCap,
               effective <= maxBytes - kept {
                kept += effective
                if ready.kind == .converted || source.mimeType != mime {
                    replacements[id] = img
                }
            } else {
                dropped.insert(id)
                droppedPaths[id] = img.linuxPath
                elided += effective
            }
        }
        return RequestBudgetPlan(droppedIds: dropped, droppedPaths: droppedPaths, keptBytes: kept, elidedBytes: elided, droppedCount: dropped.count, totalCount: images.count,
                                 replacements: replacements, failed: failed)
    }

    /// Construct the text placeholder a provider emits in place of an
    /// elided image. Same shape as Android's `ImageBudget.elidedImagePlaceholder`.
    static func elidedImagePlaceholder(linuxPath: String?, budget: String = "25MB request budget") -> String {
        if let p = linuxPath {
            return "[image elided to fit \(budget). Original at \(p) — re-fetch with `read_image \(p)` if you need to see it.]"
        }
        return "[image elided to fit \(budget). Original bytes no longer addressable; ask the user to re-attach if needed.]"
    }

    /// Lazily persist `data` under a session's `attachments/spillover/<sha1>.<ext>`
    /// directory and return the iSH-visible `/var/minis/attachments/spillover/...`
    /// path. Idempotent — same bytes hash to the same path. Returns nil
    /// if the write fails; the caller falls back to the no-path
    /// placeholder variant.
    private static func ensureSpillover(_ data: Data, mimeType: String, sessionId: String) -> String? {
        guard !data.isEmpty else { return nil }
        let ext: String
        switch mimeType.lowercased() {
        case "image/jpeg", "image/jpg": ext = "jpg"
        case "image/png":  ext = "png"
        case "image/gif":  ext = "gif"
        case "image/webp": ext = "webp"
        case "image/heic", "image/heif": ext = "heic"
        default: ext = "bin"
        }
        // SHA-1 hex digest via CryptoKit.Insecure (SHA-1 is fine here —
        // we're keying a cache by content, not signing anything).
        let digest = Insecure.SHA1.hash(data: data)
        let sha = digest.map { String(format: "%02x", $0) }.joined()
        let attachmentsRoot = minisPersistentBase
            .appendingPathComponent(sessionId, isDirectory: true)
            .appendingPathComponent("attachments", isDirectory: true)
            .appendingPathComponent("spillover", isDirectory: true)
        do {
            try FileManager.default.createDirectory(at: attachmentsRoot, withIntermediateDirectories: true)
        } catch {
            return nil
        }
        let file = attachmentsRoot.appendingPathComponent("\(sha).\(ext)")
        if !FileManager.default.fileExists(atPath: file.path) {
            do {
                try data.write(to: file)
            } catch {
                return nil
            }
        }
        return "/var/minis/attachments/spillover/\(sha).\(ext)"
    }

    /// Apply the request-level image budget to a fully-resolved agent
    /// history before passing it to a provider. Images that don't fit
    /// within the request limits (newest preferred) are replaced with
    /// text placeholders that point the model back to the linuxPath
    /// where the bytes are still readable via `read_image`. Returns the
    /// budgeted history; same instance when nothing was elided.
    func applyRequestImageBudget(
        _ messages: [AgentMessage],
        maxBytes: Int? = nil,
        perImageMaxBytes: Int? = nil
    ) -> [AgentMessage] {
        // Collect every image part in chronological order so the planner
        // can reverse-walk and protect the most recent images.
        struct Ref { let msgIdx: Int; let partIdx: Int; let image: BudgetImage }
        var refs: [Ref] = []
        for (mi, msg) in messages.enumerated() {
            for (pi, part) in msg.parts.enumerated() {
                switch part {
                case .imageData(let data, let mimeType, let lp):
                    refs.append(Ref(msgIdx: mi, partIdx: pi, image: BudgetImage(data: data, linuxPath: lp, mimeType: mimeType)))
                case .toolResult(_, _, _, _, let imgData, let imgMime, _, let lp, _):
                    if let d = imgData {
                        refs.append(Ref(msgIdx: mi, partIdx: pi, image: BudgetImage(data: d, linuxPath: lp, mimeType: imgMime ?? "")))
                    }
                default: break
                }
            }
        }
        guard !refs.isEmpty else { return messages }
        let total = min(Self.kRequestImageMaxBytes, max(0, maxBytes ?? Self.kRequestImageMaxBytes))
        let plan = Self.planRequestBudget(refs.map { $0.image }, maxBytes: total,
                                          perImageMaxBytes: perImageMaxBytes)
        guard plan.mutated else { return messages }
        let standard = total == Self.kRequestImageMaxBytes && perImageMaxBytes == nil
        let label = ContextSizeMeter.imageBudgetLabel(.init(totalBytes: total, perImageBytes: perImageMaxBytes))
        let budgetLabel = standard ? "25MB request budget" : "the lowered \(label) request budget"

        // Keep references to originals for spillover, not to a lossy JPEG.
        // Failed parts keep their existing path but are never re-sent as bytes.
        var resolved: [Int: String?] = [:]
        let sid = sessionId ?? "unknown"
        for (id, ref) in refs.enumerated() {
            guard plan.droppedIds.contains(id) else { continue }
            if let existing = ref.image.linuxPath {
                resolved[id] = existing
            } else {
                resolved[id] = Self.ensureSpillover(ref.image.data, mimeType: ref.image.mimeType, sessionId: sid)
            }
        }

        // Build new messages with dropped image parts replaced.
        var mutated = messages
        let grouped = Dictionary(grouping: refs.enumerated(), by: { $0.element.msgIdx })
        for (mi, group) in grouped {
            var newParts = mutated[mi].parts
            for (id, ref) in group {
                let original = newParts[ref.partIdx]
                if let image = plan.replacements[id] {
                    switch original {
                    case .imageData:
                        newParts[ref.partIdx] = .imageData(data: image.data, mimeType: image.mimeType,
                                                         linuxPath: image.linuxPath)
                    case .toolResult(let call, let name, let content, let isError, _, _, let pageURL, let lp, let readback):
                        newParts[ref.partIdx] = .toolResult(
                            id: call, name: name, content: content, isError: isError,
                            imageData: image.data, imageMimeType: image.mimeType,
                            pageURL: pageURL, imageLinuxPath: lp, isOffloadReadback: readback)
                    default: break
                    }
                    continue
                }
                let placeholder: String
                if let reason = plan.failed[id] {
                    placeholder = ModelImageGate.failurePlaceholder(reason: reason, linuxPath: ref.image.linuxPath)
                } else if plan.droppedIds.contains(id) {
                    let path: String? = resolved[id] ?? nil
                    placeholder = Self.elidedImagePlaceholder(linuxPath: path, budget: budgetLabel)
                } else {
                    continue
                }
                switch original {
                case .imageData:
                    newParts[ref.partIdx] = .text(placeholder)
                case .toolResult(let id, let name, let content, let isError, _, _, let pageURL, let imgLinuxPath, let isReadback):
                    let newContent = content.isEmpty ? placeholder : "\(content)\n\(placeholder)"
                    newParts[ref.partIdx] = .toolResult(
                        id: id, name: name, content: newContent,
                        isError: isError, imageData: nil, imageMimeType: nil,
                        // [T-offload-readback-loop] Carry the flag across the rebuild.
                        pageURL: pageURL, imageLinuxPath: imgLinuxPath,
                        isOffloadReadback: isReadback
                    )
                default: break
                }
            }
            mutated[mi].parts = newParts
        }

        logger.info("[ImageBudget] request-level: dropped=\(plan.droppedCount)/\(plan.totalCount) keptBytes=\(plan.keptBytes) elidedBytes=\(plan.elidedBytes) (base64 wire bytes, budget=\(total))")

        logger.info("[ImageGate] replaced=\(plan.replacements.count) failed=\(plan.failed.count)")
        guard plan.droppedCount > 0 else { return mutated }
        // Surface to the user via Toast (already-existing infrastructure).
        let droppedCount = plan.droppedCount
        if standard {
            transientNotice = AppLocalizedFormat("Older %lld image(s) elided from request to fit 25MB budget", droppedCount)
        } else {
            transientNotice = Self.imageReductionNotice(count: droppedCount, label: label)
        }

        return mutated
    }

    /// The images `messages` carries as bytes, measured as the planner does
    /// (base64, clamped to the per-image cap). Run on an already budgeted
    /// request, it is what the provider just refused.
    static func sentImageStats(_ messages: [AgentMessage]) -> ContextSizeMeter.SentImages {
        var stats = ContextSizeMeter.SentImages(count: 0, bytes: 0, largestBytes: 0)
        func add(_ data: Data) {
            let size = min(estimatedBase64Length(data.count), kPerImageMaxBytes)
            guard size > 0 else { return }
            stats.count += 1
            stats.bytes += size
            stats.largestBytes = max(stats.largestBytes, size)
        }
        for msg in messages {
            for part in msg.parts {
                switch part {
                case .imageData(let data, _, _): add(data)
                case .toolResult(_, _, _, _, let imgData, _, _, _, _): if let d = imgData { add(d) }
                default: break
                }
            }
        }
        return stats
    }

    static func imageReductionNotice(count: Int, label: String) -> String {
        let preference = UserDefaults.standard.string(forKey: "appLanguage")?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let language = preference.isEmpty ? (Locale.preferredLanguages.first ?? "en") : preference
        let locale = Locale(identifier: language)
        if locale.languageCode == "zh" {
            let traditional = locale.scriptCode == "Hant" ||
                (locale.scriptCode == nil && ["TW", "HK", "MO"].contains(locale.regionCode ?? ""))
            if traditional {
                return "本次請求省略了 \(count) 張圖片（上限：\(label)），原圖保留在聊天中。"
            }
            return "本次请求省略了 \(count) 张图片（上限：\(label)），原图保留在聊天中。"
        }
        if count == 1 {
            return "This request omitted 1 image (limit: \(label)). The original remains in the chat."
        }
        return "This request omitted \(count) images (limit: \(label)). The originals remain in the chat."
    }

    /// Single-shot resize + JPEG encode at the given edge/quality. Always
    /// re-encodes (does NOT short-circuit when the input is already small)
    /// so the caller's ladder can compare candidates at consistent settings.
    static func jpegEncode(_ data: Data, maxLongEdge: CGFloat, quality: CGFloat) -> Data? {
        guard let image = UIImage(data: data), let cgImage = image.cgImage else { return nil }
        let pixelW = CGFloat(cgImage.width)
        let pixelH = CGFloat(cgImage.height)
        let longest = max(pixelW, pixelH)
        let targetW: CGFloat
        let targetH: CGFloat
        if longest > maxLongEdge {
            let scale = maxLongEdge / longest
            targetW = pixelW * scale
            targetH = pixelH * scale
        } else {
            targetW = pixelW
            targetH = pixelH
        }
        let newSize = CGSize(width: targetW, height: targetH)
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1.0
        let renderer = UIGraphicsImageRenderer(size: newSize, format: format)
        let resized = renderer.image { _ in image.draw(in: CGRect(origin: .zero, size: newSize)) }
        return resized.jpegData(compressionQuality: quality)
    }

    /// Rewrite known provider error messages into friendlier guidance. The
    /// raw Anthropic 413 text is `"Downloaded image content cannot exceed
    /// 30MB"` — we keep the agent-visible record (`raw`) for diagnosis but
    /// surface a localized hint to the user. T-imgsize-13b7d81c.
    static func friendlyErrorMessage(_ raw: String) -> String {
        let lower = raw.lowercased()
        if lower.contains("image content cannot exceed")
            || lower.contains("image_too_large")
            || (lower.contains("413") && lower.contains("image")) {
            return AppLocalized("Image too large for the provider. The pre-send compressor already shrank it as far as it could; try removing one or more attachments and resending.") + "\n\n" + raw
        }
        // [T-file-write-large-content-timeout] GH#223. A request that dies with
        // a timeout / TLS drop while the model is emitting a big file_write
        // argument surfaces only as "Network error: request timed out", which
        // reads as a connectivity fault and sends users off checking their
        // proxy. The real cause is usually the sheer length of the generated
        // argument, so point at that too — without claiming it as the only
        // cause, since a genuinely bad network produces the same string.
        if lower.contains("timed out") || lower.contains("timeout")
            || lower.contains("request timed out") || lower.contains("secure connection")
            || lower.contains("ssl") || lower.contains("tls") {
            return raw + "\n\n" + AppLocalized("If this happened while writing a large file, the request likely died mid-generation rather than the network being down: the whole file is generated as tool arguments before the write starts. Ask for the file in smaller appended chunks, or have it generated by a short script instead.")
        }
        return raw
    }

    private static let imageLimitPrefix = "provider.imageLimit."

    /// Per-site image limit learned from a real provider error. A provider that
    /// has never returned the 4-image 400 keeps its existing allowance, even if
    /// its API shape is OpenAI-compatible; only the instance that actually
    /// rejected the request gets the 4-image cap.
    static func requestImageLimit(for entryId: String?) -> Int? {
        guard let entryId else { return nil }
        let value = UserDefaults.standard.integer(forKey: imageLimitPrefix + entryId)
        return value > 0 ? value : nil
    }

    /// Remember a provider's explicit image-count rejection. Only the exact
    /// "at most N image(s)" family is recorded; other 400s are unrelated.
    static func noteImageLimitError(_ error: Error, entryId: String?) {
        guard let entryId else { return }
        let text = (error as? LocalizedError)?.errorDescription ?? String(describing: error)
        guard let limit = ProviderErrorDigest.imageLimit(in: text) else { return }
        UserDefaults.standard.set(limit, forKey: imageLimitPrefix + entryId)
    }

    /// A request-only copy with the oldest images over `keep` replaced by text.
    /// History is untouched, so the chat still shows every attachment.
    static func limitedMessages(_ messages: [AgentMessage], entryId: String?) -> [AgentMessage] {
        guard let keep = requestImageLimit(for: entryId), keep > 0 else { return messages }
        var refs: [(message: Int, part: Int)] = []
        for (messageIndex, message) in messages.enumerated() {
            for (partIndex, part) in message.parts.enumerated() {
                switch part {
                case .imageData:
                    refs.append((messageIndex, partIndex))
                case .toolResult(_, _, _, _, let data, _, _, _, _):
                    if data != nil { refs.append((messageIndex, partIndex)) }
                default:
                    break
                }
            }
        }
        let dropCount = max(0, refs.count - keep)
        guard dropCount > 0 else { return messages }
        var result = messages
        for ref in refs.prefix(dropCount) {
            var message = result[ref.message]
            let part = message.parts[ref.part]
            switch part {
            case .imageData:
                message.parts[ref.part] = .text("[图片已从请求上下文省略；聊天记录仍保留]")
            case .toolResult(let id, let name, let content, let isError,
                             _, let mime, let pageURL, let linuxPath, let isOffloadReadback):
                message.parts[ref.part] = .toolResult(
                    id: id, name: name,
                    content: content + "\n[图片已从请求上下文省略；聊天记录仍保留]",
                    isError: isError, imageData: nil, imageMimeType: mime,
                    pageURL: pageURL, imageLinuxPath: linuxPath,
                    isOffloadReadback: isOffloadReadback)
            default:
                break
            }
            result[ref.message] = message
        }
        return result
    }

    /// Persistent storage directory for a specific session's workspace.
    nonisolated static func minisWorkspacePersistentDir(for sid: String) -> URL {
        minisPersistentBase.appendingPathComponent(sid, isDirectory: true)
            .appendingPathComponent("workspace", isDirectory: true)
    }

    /// Persistent storage directory for a specific session's browser snapshots.
    nonisolated static func minisBrowserPersistentDir(for sid: String) -> URL {
        minisPersistentBase.appendingPathComponent(sid, isDirectory: true)
            .appendingPathComponent("browser", isDirectory: true)
    }

    /// App Group container root for FileProvider-visible directories.
    /// Everything under this path is exposed to iOS Files via the replicated
    /// FileProvider extension. Keep ONLY user-facing subdirs (shared, skills,
    /// memory) here — anything else leaks into "On My iPhone → Minis".
    nonisolated static var minisAppGroupRoot: URL {
        SharedContainerStore.containerDirectory
            .appendingPathComponent("MinisFileProvider", isDirectory: true)
    }

    /// App Group subdirectory for private metadata that must NOT be exposed
    /// to iOS Files (mounted-folders.json, FileProvider extension logs, etc).
    /// Sibling of `minisAppGroupRoot` inside the same App Group container.
    nonisolated static var minisConfigRoot: URL {
        let url = SharedContainerStore.containerDirectory
            .appendingPathComponent("MinisConfig", isDirectory: true)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    /// Persistent storage directory for memory (shared across all sessions).
    /// Stored in the App Group container so the FileProvider extension can access it.
    nonisolated static var minisMemoryPersistentDir: URL {
        minisAppGroupRoot.appendingPathComponent("memory", isDirectory: true)
    }

    /// Folder memory is kept outside the globally shared FileProvider memory root.
    /// Hashing the stable folder id prevents path traversal and survives renames.
    nonisolated static func minisFolderMemoryPersistentDir(for folderId: String) -> URL {
        let key = SHA256.hash(data: Data(folderId.utf8)).map { String(format: "%02x", $0) }.joined()
        return minisConfigRoot.appendingPathComponent("folder-memory", isDirectory: true)
            .appendingPathComponent(key, isDirectory: true)
    }

    /// Persistent storage directory for skills (shared across all sessions).
    /// Stored in the App Group container so the FileProvider extension can access it.
    nonisolated static var minisSkillsPersistentDir: URL {
        minisAppGroupRoot.appendingPathComponent("skills", isDirectory: true)
    }

    /// Persistent storage directory for shared files (shared across all sessions).
    /// Stored in the App Group container so the FileProvider extension can access it.
    nonisolated static var minisSharedPersistentDir: URL {
        minisAppGroupRoot.appendingPathComponent("shared", isDirectory: true)
    }

    /// Persistent storage directory for MCP server configs (servers.json,
    /// daemon log). Deliberately under MinisConfig, NOT minisAppGroupRoot:
    /// servers.json carries credentials (Authorization headers, API keys) and
    /// must never surface in iOS Files via the FileProvider extension.
    nonisolated static var minisMcpServersPersistentDir: URL {
        minisConfigRoot.appendingPathComponent("mcp-servers", isDirectory: true)
    }

    /// Resolve a `minis://` URL to a host filesystem URL.
    /// Shared resolution logic used by Markdown link handlers and the browser's WKURLSchemeHandler.
    ///
    /// [T-minisurl-wrong-active-session] `sessionId` scopes the per-session
    /// hosts (attachments/workspace/…) to the session that OWNS the reference.
    /// Callers running inside an agent loop MUST pass their own session id —
    /// the `activeSessionId` fallback tracks the session whose UI is
    /// frontmost, which is the wrong scope whenever another session is
    /// processing concurrently in the background.
    nonisolated static func resolveMinisURL(_ url: URL, sessionId: String? = nil) -> URL? {
        guard url.scheme == "minis", let host = url.host else { return nil }
        // Tolerate double-encoded links (%25E6…) alongside the correct
        // single-encoded form. [T-fix-double-encoding]
        let subPaths = MinisURLPathDecoding.subPathCandidates(for: url)
        let fm = FileManager.default
        if host == "memory", let sid = sessionId ?? activeSessionId {
            guard let root = MinisFsRouter.shared.memoryDirectory(for: sid) else { return nil }
            for subPath in subPaths {
                let target = root.appendingPathComponent(subPath).resolvingSymlinksInPath().standardizedFileURL
                let base = root.resolvingSymlinksInPath().standardizedFileURL.path
                if target.path.hasPrefix(base + "/"), fm.fileExists(atPath: target.path) { return target }
            }
            return nil // a folder miss must not fall through to global memory
        }

        // Primary: resolve via the owning session (explicit), else frontmost
        if let sid = sessionId ?? activeSessionId {
            for subPath in subPaths {
                let candidate = minisPersistentBase
                    .appendingPathComponent(sid, isDirectory: true)
                    .appendingPathComponent(host, isDirectory: true)
                    .appendingPathComponent(subPath)
                if fm.fileExists(atPath: candidate.path) { return candidate }
            }
        }

        // Global directories (skills, memory, shared)
        let globalDirs: [(String, URL)] = [
            ("skills", minisSkillsPersistentDir),
            ("memory", minisMemoryPersistentDir),
            ("shared", minisSharedPersistentDir),
        ]
        for (subdir, dir) in globalDirs where host == subdir {
            for subPath in subPaths {
                let candidate = dir.appendingPathComponent(subPath)
                if fm.fileExists(atPath: candidate.path) { return candidate }
            }
        }

        // Scan all sessions
        if let sessions = try? fm.contentsOfDirectory(atPath: minisPersistentBase.path) {
            for sid in sessions {
                for subPath in subPaths {
                    let candidate = minisPersistentBase
                        .appendingPathComponent(sid, isDirectory: true)
                        .appendingPathComponent(host, isDirectory: true)
                        .appendingPathComponent(subPath)
                    if fm.fileExists(atPath: candidate.path) { return candidate }
                }
            }
        }
        return nil
    }

    struct OffloadResult {
        let linuxPath: String
    }

    /// Save large tool output to persistent storage.
    /// With bind mounts, writing to persistent storage is automatically visible to iSH.
    func offloadToolOutput(_ output: String, toolName: String, toolId: String) -> OffloadResult {
        let fm = FileManager.default
        let sid = sessionId ?? "unknown"

        // Write to persistent storage (bind-mounted, so iSH sees it automatically)
        let persistDir = Self.minisOffloadsPersistentDir(for: sid)
        try? fm.createDirectory(at: persistDir, withIntermediateDirectories: true)

        let timestamp = Int(Date().timeIntervalSince1970)
        let sanitizedName = toolName.replacingOccurrences(of: "/", with: "_")
        let fileName = "\(sanitizedName)_\(timestamp)_\(toolId.prefix(8)).txt"
        let persistPath = persistDir.appendingPathComponent(fileName)
        try? output.write(to: persistPath, atomically: true, encoding: .utf8)

        let linuxPath = "\(Self.minisOffloadsLinuxDir)/\(fileName)"
        return OffloadResult(linuxPath: linuxPath)
    }

}

// BEGIN ModelImageGate
/// [T-image-gate] The one rule every image follows before a model sees it:
/// JPEG or PNG only, long edge <= 2000 px, within the per-image byte cap,
/// pixels upright, MIME taken from the bytes. Used by the request stage
/// (AIChatViewModel.applyRequestImageBudget - every provider, every request,
/// including history rebuilt after a restart), by the tool paths
/// (browser_use / read_image / takeover) and therefore by what they store.
///
/// An image that already follows the rule is passed through as its ORIGINAL
/// bytes, never re-encoded: history images are part of every request, and
/// re-encoding them would change bytes the provider has cached (JPEG
/// re-encoding is not idempotent - jpegEncode(jpegEncode(x)) != jpegEncode(x)).
/// Converted output always follows the rule itself, so gate(gate(x)) ==
/// gate(x).
///
/// Decoding is sampled (CGImageSourceCreateThumbnailAtIndex with a max pixel
/// size), never a full-size UIImage decode, so a 60-megapixel PNG does not
/// need a 240 MB bitmap. Results are cached by content (sha256 + gate version),
/// so one image is processed once however many requests carry it.
enum ModelImageGate {
    /// Bump when the output for a given input changes (cache key).
    static let version = 2
    static let maxLongEdge = 2000
    static let jpegQuality: CGFloat = 0.85

    /// Image container, from the magic bytes.
    enum Format: String {
        case jpeg, png, gif, webp, heic, bmp, tiff, unknown
    }

    struct Result: Sendable {
        enum Kind: String, Sendable { case original, converted, failed }
        let kind: Kind
        /// Bytes for the model; nil when `kind == .failed`.
        let data: Data?
        /// "image/jpeg" or "image/png"; nil when failed.
        let mimeType: String?
        /// Why the image was converted or could not be sent; "" for original.
        let reason: String
        let width: Int
        let height: Int
    }

    struct Stats: Equatable {
        var hits = 0, misses = 0, original = 0, converted = 0, failed = 0
    }

    // MARK: - Entry point

    /// The model-ready form of `data`. `maxBytes` is the raw byte cap for one
    /// image (callers pass the raw equivalent of kPerImageMaxBytes).
    static func prepare(_ data: Data, maxBytes: Int) -> Result {
        let key = "v\(version)|\(maxBytes)|\(sha256Hex(data))" as NSString
        if let hit = cache.object(forKey: key) {
            count { $0.hits += 1 }
            return hit.result(input: data)
        }
        let result = autoreleasepool { compute(data, maxBytes: maxBytes) }
        cache.setObject(ResultBox(result), forKey: key, cost: result.kind == .converted ? result.data?.count ?? 0 : 0)
        count {
            $0.misses += 1
            switch result.kind {
            case .original: $0.original += 1
            case .converted: $0.converted += 1
            case .failed: $0.failed += 1
            }
        }
        return result
    }

    /// Text sent instead of an image the gate could not turn into a valid
    /// one, so the model knows an image was there and where to find it.
    static func failurePlaceholder(reason: String, linuxPath: String?) -> String {
        if let p = linuxPath {
            return "[image not sent: \(reason). Original at \(p) — re-fetch with `read_image \(p)` if you need to see it.]"
        }
        return "[image not sent: \(reason).]"
    }

    static func sniffFormat(_ data: Data) -> Format {
        let b = [UInt8](data.prefix(12))
        guard b.count >= 4 else { return .unknown }
        if b[0] == 0xFF, b[1] == 0xD8, b[2] == 0xFF { return .jpeg }
        if b[0] == 0x89, b[1] == 0x50, b[2] == 0x4E, b[3] == 0x47 { return .png }
        if b[0] == 0x47, b[1] == 0x49, b[2] == 0x46, b[3] == 0x38 { return .gif }
        if b[0] == 0x42, b[1] == 0x4D { return .bmp }
        if (b[0] == 0x49 && b[1] == 0x49 && b[2] == 0x2A && b[3] == 0x00)
            || (b[0] == 0x4D && b[1] == 0x4D && b[2] == 0x00 && b[3] == 0x2A) { return .tiff }
        if b.count >= 12 {
            let tag4 = String(bytes: b[8..<12], encoding: .ascii) ?? ""
            if b[0] == 0x52, b[1] == 0x49, b[2] == 0x46, b[3] == 0x46, tag4 == "WEBP" { return .webp }
            let box = String(bytes: b[4..<8], encoding: .ascii) ?? ""
            if box == "ftyp", ["heic", "heix", "hevc", "hevx", "mif1", "msf1", "heim", "heis"].contains(tag4) { return .heic }
        }
        return .unknown
    }

    // MARK: - Stats (tests and diagnostics)

    static var stats: Stats {
        lock.lock(); defer { lock.unlock() }
        return _stats
    }

    /// Clears the cache and the counters (tests only).
    static func resetForTesting() {
        cache.removeAllObjects()
        lock.lock(); _stats = Stats(); lock.unlock()
    }

    // MARK: - Implementation

    /// A cached verdict. For an original the bytes are NOT kept (the caller
    /// holds them, and the cache must not keep history images alive); only
    /// converted output is stored, and costed by its size.
    private final class ResultBox: NSObject {
        let stored: Result
        init(_ r: Result) {
            stored = r.kind == .original
                ? Result(kind: .original, data: nil, mimeType: r.mimeType, reason: r.reason, width: r.width, height: r.height)
                : r
        }
        func result(input: Data) -> Result {
            stored.kind == .original
                ? Result(kind: .original, data: input, mimeType: stored.mimeType, reason: "", width: stored.width, height: stored.height)
                : stored
        }
    }

    private static let cache: NSCache<NSString, ResultBox> = {
        let c = NSCache<NSString, ResultBox>()
        c.countLimit = 1024
        c.totalCostLimit = 24 * 1024 * 1024
        return c
    }()
    private static let lock = NSLock()
    nonisolated(unsafe) private static var _stats = Stats()

    private static func count(_ f: (inout Stats) -> Void) {
        lock.lock(); f(&_stats); lock.unlock()
    }

    private static func sha256Hex(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    private static func failed(_ reason: String, _ w: Int = 0, _ h: Int = 0) -> Result {
        Result(kind: .failed, data: nil, mimeType: nil, reason: reason, width: w, height: h)
    }

    private static func compute(_ data: Data, maxBytes: Int) -> Result {
        guard !data.isEmpty else { return failed("the image file is empty (0 bytes)") }
        guard maxBytes > 0 else { return failed("no image bytes available") }
        let format = sniffFormat(data)
        let sourceOptions = [kCGImageSourceShouldCache: false] as CFDictionary
        guard let src = CGImageSourceCreateWithData(data as CFData, sourceOptions),
              CGImageSourceGetCount(src) > 0,
              let identifier = CGImageSourceGetType(src),
              UTType(identifier as String)?.conforms(to: .image) == true else {
            return failed("the bytes are not a readable image")
        }
        // HEIC may keep its main picture at another index; GIF: the first frame.
        let index = format == .gif ? 0 : CGImageSourceGetPrimaryImageIndex(src)
        guard index < CGImageSourceGetCount(src),
              let props = CGImageSourceCopyPropertiesAtIndex(src, index, nil) as? [CFString: Any],
              let w = props[kCGImagePropertyPixelWidth] as? Int, let h = props[kCGImagePropertyPixelHeight] as? Int,
              w > 0, h > 0 else {
            return failed("the image has no readable size")
        }
        guard CGImageSourceGetStatusAtIndex(src, index) == .statusComplete else {
            return failed("the image data is truncated or corrupt", w, h)
        }
        let orientation = props[kCGImagePropertyOrientation] as? Int ?? 1
        let hasAlpha = props[kCGImagePropertyHasAlpha] as? Bool ?? false

        var reasons: [String] = []
        if format != .jpeg && format != .png { reasons.append("format \(format.rawValue)") }
        if max(w, h) > maxLongEdge { reasons.append("\(w)x\(h) over \(maxLongEdge) px") }
        if data.count > maxBytes { reasons.append("\(data.count) bytes over \(maxBytes)") }
        if orientation != 1 { reasons.append("EXIF orientation \(orientation)") }
        // ImageIO reads the header of a cut-off file and reports it complete,
        // so check the container's end marker before trusting the bytes as is.
        if (format == .jpeg || format == .png) && !hasEndMarker(data, format) { reasons.append("no \(format.rawValue) end marker") }
        if reasons.isEmpty {
            return Result(kind: .original, data: data, mimeType: format == .png ? "image/png" : "image/jpeg",
                          reason: "", width: w, height: h)
        }

        // Keep transparency as PNG when the source can carry it; else JPEG.
        let keepAlpha = hasAlpha && format != .jpeg
        let full = min(maxLongEdge, max(w, h))
        let ladder: [(edge: Int, quality: CGFloat)] = [
            (full, jpegQuality), (min(full, 1600), 0.8), (min(full, 1280), 0.75),
            (min(full, 1024), 0.7), (min(full, 800), 0.6), (min(full, 640), 0.5),
        ]
        var lastThumb: CGImage?
        var lastEdge = 0
        for step in ladder {
            if lastEdge != step.edge { lastThumb = nil }
            guard let thumb = lastThumb
                    ?? decode(src, index: index, format: format, width: w, height: h, orientation: orientation, maxPixelSize: step.edge) else {
                return failed("the image could not be decoded", w, h)
            }
            lastEdge = step.edge
            lastThumb = thumb
            if keepAlpha, step.quality == jpegQuality, let png = encode(thumb, type: "public.png", quality: nil),
               png.count <= maxBytes {
                return Result(kind: .converted, data: png, mimeType: "image/png", reason: reasons.joined(separator: ", "),
                              width: thumb.width, height: thumb.height)
            }
            let opaque = keepAlpha || thumb.alphaInfo.hasAlpha ? flattenedOnWhite(thumb) ?? thumb : thumb
            if let jpeg = encode(opaque, type: "public.jpeg", quality: step.quality), jpeg.count <= maxBytes {
                return Result(kind: .converted, data: jpeg, mimeType: "image/jpeg", reason: reasons.joined(separator: ", "),
                              width: thumb.width, height: thumb.height)
            }
        }
        return failed("the image could not be compressed under \(maxBytes) bytes", w, h)
    }

    /// Sampled decode to at most `maxPixelSize` on the long edge, upright.
    ///
    /// JPEG / HEIC: ImageIO's thumbnail path subsamples while decoding.
    /// PNG / TIFF: the thumbnail path still decodes the full bitmap first
    /// (~113 MB peak for a 60 MP PNG), so an un-rotated one is decoded with
    /// kCGImageSourceSubsampleFactor (the largest power of two that keeps at
    /// least 90% of the target edge; ~29 MB for the same PNG) and scaled down
    /// only if it is still over the target.
    private static func decode(_ src: CGImageSource, index: Int, format: Format, width w: Int, height h: Int,
                               orientation: Int, maxPixelSize edge: Int) -> CGImage? {
        var factor = 1
        if format == .png || format == .tiff {
            while factor < 8, Double(max(w, h)) / Double(factor * 2) >= 0.9 * Double(edge) { factor *= 2 }
        }
        if orientation == 1 {
            if factor > 1, let sub = CGImageSourceCreateImageAtIndex(
                src, index, [kCGImageSourceSubsampleFactor: factor, kCGImageSourceShouldCacheImmediately: true] as CFDictionary) {
                return max(sub.width, sub.height) <= edge ? sub : scaled(sub, toLongEdge: edge)
            }
        }
        return thumbnail(src, index: index, maxPixelSize: edge, subsample: factor)
    }

    private static func scaled(_ image: CGImage, toLongEdge edge: Int) -> CGImage? {
        let scale = Double(edge) / Double(max(image.width, image.height))
        let w = max(1, Int((Double(image.width) * scale).rounded())), h = max(1, Int((Double(image.height) * scale).rounded()))
        guard let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0,
                                  space: CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB(),
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        ctx.interpolationQuality = .high
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
        return ctx.makeImage()
    }

    /// JPEG: an EOI marker (FF D9) in the last 4 KB (trailers after it are
    /// legal); PNG: the IEND chunk in the last 12 bytes.
    private static func hasEndMarker(_ data: Data, _ format: Format) -> Bool {
        switch format {
        case .jpeg:
            let tail = [UInt8](data.suffix(4096))
            return zip(tail, tail.dropFirst()).contains { $0 == 0xFF && $1 == 0xD9 }
        case .png:
            return data.suffix(12).elementsEqual([0, 0, 0, 0, 0x49, 0x45, 0x4e, 0x44, 0xae, 0x42, 0x60, 0x82])
        default:
            return true
        }
    }

    /// ImageIO's thumbnail path: decodes straight to at most `maxPixelSize`
    /// on the long edge, applying the EXIF orientation.
    private static func thumbnail(_ src: CGImageSource, index: Int, maxPixelSize: Int, subsample: Int) -> CGImage? {
        var options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixelSize,
            kCGImageSourceShouldCacheImmediately: true,
        ]
        // Keep ImageIO's orientation transform, including mirrored EXIF values.
        if subsample > 1 { options[kCGImageSourceSubsampleFactor] = subsample }
        return CGImageSourceCreateThumbnailAtIndex(src, index, options as CFDictionary)
    }

    /// `type`: a UTI ("public.jpeg" / "public.png").
    private static func encode(_ image: CGImage, type: String, quality: CGFloat?) -> Data? {
        let out = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(out, type as CFString, 1, nil) else { return nil }
        var props: [CFString: Any] = [:]
        if let quality { props[kCGImageDestinationLossyCompressionQuality] = quality }
        CGImageDestinationAddImage(dest, image, props as CFDictionary)
        guard CGImageDestinationFinalize(dest) else { return nil }
        return out as Data
    }

    /// JPEG has no alpha: composite transparent pixels onto white (what a
    /// viewer shows) instead of letting the encoder turn them black.
    private static func flattenedOnWhite(_ image: CGImage) -> CGImage? {
        guard let ctx = CGContext(data: nil, width: image.width, height: image.height, bitsPerComponent: 8,
                                  bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB(),
                                  bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return nil }
        let rect = CGRect(x: 0, y: 0, width: image.width, height: image.height)
        ctx.setFillColor(red: 1, green: 1, blue: 1, alpha: 1)
        ctx.fill(rect)
        ctx.draw(image, in: rect)
        return ctx.makeImage()
    }
}

private extension CGImageAlphaInfo {
    var hasAlpha: Bool {
        switch self {
        case .none, .noneSkipFirst, .noneSkipLast: return false
        default: return true
        }
    }
}
// END ModelImageGate
