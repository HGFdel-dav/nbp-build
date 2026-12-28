import AVFoundation
import Combine
import Foundation

private let logger = AppLogger(category: "AIChatVM")

// MARK: - Speech Finished Delegate

/// Restarts silent audio keep-alive after TTS finishes speaking,
/// so the background audio session stays active between utterances.
final class SpeechFinishedDelegate: NSObject, AVSpeechSynthesizerDelegate {
    func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didFinish utterance: AVSpeechUtterance) {
        Task { @MainActor in
            let mgr = BackgroundKeepAliveManager.shared
            if mgr.backgroundSpeakEnabled && mgr.isActive {
                mgr.evaluateSilentAudioFromDelegate()
            }
        }
    }
}

// MARK: - Minis URL Capture Broker

/// Shared broker for URLs captured from shell tool stdout via the OSC
/// MinisOpenURL marker (emitted by /usr/local/bin/minis-open). Both
/// `AIChatView` and `ToolLiveSheet` observe `pendingURL`; ToolLiveSheet
/// wins when presented (it's topmost), otherwise AIChatView wins. Whoever
/// handles it calls `consume()` which nils out `pendingURL` so the other
/// observer doesn't fire a second sheet.
@MainActor
final class MinisOpenURLBroker: ObservableObject {
    static let shared = MinisOpenURLBroker()
    @Published var pendingURL: URL?
    /// True while `ToolLiveSheet` is on-screen. When set, `AIChatView`
    /// skips auto-presenting *web* URLs so ToolLiveSheet can show the
    /// preview nested on top of itself instead. `minis://` resource
    /// previews are still dispatched by AIChatView because ToolLiveSheet
    /// cannot host image/markdown/QuickLook sheets.
    @Published var toolSheetVisible: Bool = false
    /// True while the full-screen interactive iSH terminal
    /// (`ISHTerminalView` under `.fullScreenCover`) is on-screen. AIChatView
    /// skips auto-presenting web URLs when this is set so its own
    /// `.sheet(item: $safariURL)` doesn't fight the fullScreenCover (which
    /// would dismiss the terminal before presenting). The terminal has its
    /// own `.sheet(item: $linkPreviewURL)` which takes responsibility.
    @Published var terminalVisible: Bool = false
    private init() {}

    // Ordinary interactive web links still use the terminal’s own preview.
    func offer(_ url: URL) { pendingURL = url }

    // Tool requests are never broadcast with their URLs. A visible, unlocked
    // owner takes the queue. The wake-up signal itself only carries the ID.
    let ownerReady = PassthroughSubject<String, Never>()
    let toolReady = PassthroughSubject<String, Never>()
    func takeToolLink(owner: String) -> URL? {
        guard toolSheetVisible, !terminalVisible, AppLifecycle.isActive,
              AIChatViewModel.activeSessionId == owner, ChatSearchLink.allowed(owner),
              !SessionLockStore.shared.isLocked(owner), var list = deferred[owner],
              let i = list.firstIndex(where: { !$0.float && Self.isWebScheme($0.url.scheme) }) else { return nil }
        let request = list.remove(at: i)
        deferred[owner] = list.isEmpty ? nil : list
        return MinisOpenRouting.live([request], now: Date()).first?.url
    }
    private var deferred: [String: [MinisOpenRouting.Request]] = [:]
    private var discarded = Set<String>()

    // Stop is scoped to this exact VM, not to its filesystem parent. A
    // child tool must never cancel an unrelated job from the same chat.
    private var running: [ObjectIdentifier: [UUID: MinisMarkerBatch]] = [:]

    func begin(_ batch: MinisMarkerBatch, for vm: AIChatViewModel) {
        running[ObjectIdentifier(vm), default: [:]][batch.id] = batch
    }
    func finish(_ batch: MinisMarkerBatch, for vm: AIChatViewModel) {
        let key = ObjectIdentifier(vm)
        running[key]?[batch.id] = nil
        if running[key]?.isEmpty == true { running[key] = nil }
    }
    func hasRunningPreviews(for vm: AIChatViewModel) -> Bool {
        running[ObjectIdentifier(vm)]?.isEmpty == false
    }
    func cancelRunningPreviews(for vm: AIChatViewModel) {
        guard let batches = running[ObjectIdentifier(vm)] else { return }
        for batch in batches.values { cancelRequests(from: batch) }
    }

    func cancelRequests(from batch: MinisMarkerBatch) {
        batch.cancel()
        for key in Array(deferred.keys) {
            deferred[key]?.removeAll { $0.batchID == batch.id }
            if deferred[key]?.isEmpty == true { deferred[key] = nil }
        }
    }

    func offer(_ capture: MinisURLMarker.Capture, owner: String?, batch: MinisMarkerBatch? = nil) {
        guard batch?.wasCancelled != true else { return }
        guard let owner, !owner.isEmpty, !discarded.contains(owner),
              !capture.url.isEmpty, !capture.url.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }),
              let url = URL(string: capture.url.replacingOccurrences(of: " ", with: "%20")),
              Self.isSupportedScheme(url.scheme) else { return }
        let request = MinisOpenRouting.Request(url: url, ownerSessionId: owner,
                                              float: capture.float && ChatFloatingStore.enabled, createdAt: Date(), batchID: batch?.id)
        deferred[owner] = MinisOpenRouting.enqueue(request, into: deferred[owner] ?? [])
        if case .present = MinisOpenRouting.route(owner: owner, active: AIChatViewModel.activeSessionId) {
            if !request.float, Self.isWebScheme(url.scheme), toolSheetVisible { toolReady.send(owner) }
            if deferred[owner] != nil { ownerReady.send(owner) }
        }
    }

    func takeDeferred(for owner: String) -> [MinisOpenRouting.Request] {
        guard AppLifecycle.isActive, AIChatViewModel.activeSessionId == owner,
              ChatSearchLink.allowed(owner), !SessionLockStore.shared.isLocked(owner),
              let list = deferred.removeValue(forKey: owner) else { return [] }
        return MinisOpenRouting.live(list, now: Date())
    }

    func clearFloats() {
        for owner in Array(deferred.keys) {
            deferred[owner]?.removeAll { $0.float }
            if deferred[owner]?.isEmpty == true { deferred[owner] = nil }
        }
    }

    func discard(_ owner: String) {
        deferred[owner] = nil
        discarded.insert(owner)
    }

    func consume() { pendingURL = nil }

    /// Schemes that `minis-open` may emit and that the host knows how to
    /// route. `http`/`https`/`about` → WKWebView preview, `minis` → built-in
    /// file preview via `handleMinisURLTap`.
    nonisolated static func isSupportedScheme(_ scheme: String?) -> Bool {
        guard let s = scheme?.lowercased() else { return false }
        return s == "http" || s == "https" || s == "about" || s == "minis"
    }

    /// True for schemes that render as an in-chat WKWebView (safariURL /
    /// ToolLiveSheet.linkPreviewURL). `minis://` resources render as
    /// full-screen file previews instead and must be dispatched by
    /// AIChatView even when a tool sheet is on top.
    nonisolated static func isWebScheme(_ scheme: String?) -> Bool {
        guard let s = scheme?.lowercased() else { return false }
        return s == "http" || s == "https" || s == "about"
    }
}

enum MinisOpenRouting {
    /// A URL waiting for its chat to come on screen.
    struct Request: Equatable {
        let url: URL
        let ownerSessionId: String
        let float: Bool
        let createdAt: Date
        var batchID: UUID? = nil
    }

    enum Route: Equatable {
        /// Publish it: the chat on screen (or the terminal) takes it.
        case present
        /// Keep it for the chat that emitted it.
        case deferToOwner
    }

    /// A plain (not floating) URL older than this is not opened any more
    /// when its chat comes on screen.
    static let deferredLifetime: TimeInterval = 5 * 60

    /// No owner (the terminal) or the owner on screen: present. Otherwise
    /// the URL waits for its chat - it must never open over another one.
    static func route(owner: String?, active: String?) -> Route {
        guard let owner else { return .present }
        return owner == active ? .present : .deferToOwner
    }

    /// Floating requests kept per chat: a chat shows at most 3 windows.
    static let maxDeferredFloats = 3

    /// The queue of one chat after `request`: a plain URL replaces the plain
    /// one before it (only the latest is worth opening later); floating
    /// requests are kept up to `maxDeferredFloats`, newest last.
    static func enqueue(_ request: Request, into list: [Request]) -> [Request] {
        var out = list
        if request.float {
            while out.filter(\.float).count >= maxDeferredFloats,
                  let oldest = out.firstIndex(where: \.float) {
                out.remove(at: oldest)
            }
        } else {
            out.removeAll { !$0.float }
        }
        out.append(request)
        return out
    }

    /// What is still worth opening at `now`.
    static func live(_ list: [Request], now: Date) -> [Request] {
        list.filter { $0.float || now.timeIntervalSince($0.createdAt) <= deferredLifetime }
    }
}
// END MinisOpenRouting

// MARK: - Minis URL Marker Parser

/// Recognises the OSC 1337 `MinisOpenURL` escape sequence emitted by the
/// rootfs shim at `/usr/local/bin/minis-open` (see default_mount). The shim
/// replaces `xdg-open`, `sensible-browser`, etc. Whenever an in-sandbox
/// command tries to open a URL, it prints:
///
///     ESC ] 1337 ; MinisOpenURL = <url> BEL
///
/// which this parser strips from the displayed shell output and returns
/// as a list of URLs to present in the in-app WKWebView preview.
enum MinisURLMarker {
    /// ESC ] 1337 ; MinisOpenURL = ... BEL
    /// Also accepts ST (ESC \) as terminator for robustness.
    /// [FEAT-261108-03] `minis-open --float` emits the key `MinisOpenFloat`.
    static let pattern = "\u{1B}\\]1337;MinisOpen(URL|Float)=([^\u{07}\u{1B}]*)(?:\u{07}|\u{1B}\\\\)"

    /// One captured URL and whether it asked for a floating window.
    struct Capture: Hashable, Sendable {
        let url: String
        let float: Bool
    }

    /// Returns (cleaned text with markers removed, captured URL strings).
    static func extract(from text: String) -> (cleaned: String, urls: [String]) {
        let (cleaned, captures) = extractCaptures(from: text)
        return (cleaned, captures.map(\.url))
    }

    /// Returns (cleaned text with markers removed, captured URLs with their
    /// float flag).
    static func extractCaptures(from text: String) -> (cleaned: String, captures: [Capture]) {
        guard text.contains("MinisOpenURL=") || text.contains("MinisOpenFloat="),
              let regex = try? NSRegularExpression(pattern: pattern) else {
            return (text, [])
        }
        let ns = text as NSString
        let range = NSRange(location: 0, length: ns.length)
        let matches = regex.matches(in: text, range: range)
        guard !matches.isEmpty else { return (text, []) }

        var urls: [Capture] = []
        var cleaned = ""
        var cursor = 0
        for m in matches {
            if m.range.location > cursor {
                cleaned += ns.substring(with: NSRange(location: cursor, length: m.range.location - cursor))
            }
            if m.numberOfRanges >= 3 {
                let keyRange = m.range(at: 1), urlRange = m.range(at: 2)
                if urlRange.location != NSNotFound {
                    let isFloat = keyRange.location != NSNotFound && ns.substring(with: keyRange) == "Float"
                    urls.append(Capture(url: ns.substring(with: urlRange), float: isFloat))
                }
            }
            cursor = m.range.location + m.range.length
        }
        if cursor < ns.length {
            cleaned += ns.substring(with: NSRange(location: cursor, length: ns.length - cursor))
        }
        return (cleaned, urls)
    }
}

// Stream delivery and completion can race before the first main-thread UI
// update. Credit each occurrence once; intentional repeats are not collapsed.
final class MinisMarkerBatch: @unchecked Sendable {
    let id = UUID()
    private let lock = NSLock()
    private var streamed: [MinisURLMarker.Capture: Int] = [:]
    private var closed = false
    private var cancelled = false
    var wasCancelled: Bool {
        lock.lock(); defer { lock.unlock() }
        return cancelled
    }
    func cancel() {
        lock.lock(); defer { lock.unlock() }
        cancelled = true
        closed = true
        streamed.removeAll()
    }

    func record(_ captures: [MinisURLMarker.Capture]) -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard !closed else { return false }
        for marker in captures { streamed[marker, default: 0] += 1 }
        return true
    }
    func remaining(_ captures: [MinisURLMarker.Capture]) -> [MinisURLMarker.Capture] {
        lock.lock(); defer { lock.unlock() }
        guard !closed else { return [] }
        closed = true
        return captures.filter { marker in
            guard let credit = streamed[marker], credit > 0 else { return true }
            streamed[marker] = credit - 1
            return false
        }
    }
}
