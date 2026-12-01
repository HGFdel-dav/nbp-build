#if MINIS_GECKO_BROWSER
import Foundation
import GeckoView

@MainActor
final class GeckoAutomationBridge: AddonMessageDelegate, AddonPortDelegate {
    static let extensionID = "browser-automation@openminis.local"
    static let nativeApp = "minis-browser"
    static let wire = "minis-gecko-browser-v1"
    private static var installation: Task<Void, Error>?
    private weak var session: GeckoSession?
    private var port: AddonPort?
    private var document: String?
    private var generation: UInt64 = 0
    private var closed = false
    private struct Pending {
        let document: String
        let generation: UInt64
        let continuation: CheckedContinuation<Any?, Error>
        var timeout: Task<Void, Never>?
    }
    private var pending: [String: Pending] = [:]

    init(session: GeckoSession) {
        self.session = session
        session.setAddonMessageDelegate(self, extensionID: Self.extensionID, nativeApp: Self.nativeApp)
    }
    static func install() async throws {
        if let task = installation { return try await task.value }
        let task = Task { @MainActor in
            guard let root = Bundle.main.url(forResource: "BrowserAutomation", withExtension: nil),
                  root.isFileURL else { throw failure("Bundled browser automation extension is missing.") }
            _ = try await AddonRuntime.shared.ensureBuiltIn(location: root.absoluteString + "/", id: extensionID)
        }
        installation = task
        do { try await task.value } catch { installation = nil; throw error }
    }
    static func failure(_ message: String) -> NSError {
        NSError(domain: "MinisGecko", code: 1, userInfo: [NSLocalizedDescriptionKey: message])
    }
    private func accepts(_ sender: AddonMessageSender) -> Bool {
        guard !closed, let session else { return false }
        return sender.session === session && sender.sessionIdentifier == ObjectIdentifier(session) &&
            sender.extensionID == Self.extensionID && sender.isTopLevel && sender.environment == .contentScript &&
            sender.url.flatMap(URL.init(string:)).map { ["http", "https"].contains($0.scheme?.lowercased() ?? "") } == true
    }
    func addonPortDidConnect(_ candidate: AddonPort) {
        guard candidate.name == Self.nativeApp, accepts(candidate.sender) else { candidate.disconnect(); return }
        invalidate("Document connection changed.")
        port = candidate; candidate.delegate = self
    }
    func addonMessage(_ message: Any, nativeApp: String, sender: AddonMessageSender) async throws -> Any? {
        // No one-shot arbitrary page messages or alternate recipient fallback.
        guard nativeApp == Self.nativeApp, accepts(sender) else { throw Self.failure("Wrong browser recipient.") }
        throw Self.failure("A bound document port is required.")
    }
    func addonPort(_ candidate: AddonPort, didReceive message: Any) {
        guard candidate === port, accepts(candidate.sender), let payload = message as? [String: Any],
              payload["protocol"] as? String == Self.wire else { return }
        if payload["type"] as? String == "hello" {
            guard document == nil, let id = payload["document_id"] as? String, !id.isEmpty, id.count <= 128,
                  let rawURL = payload["url"] as? String, let url = URL(string: rawURL),
                  ["http", "https"].contains(url.scheme?.lowercased() ?? ""),
                  let senderURL = candidate.sender.url.flatMap(URL.init(string:)),
                  url.scheme == senderURL.scheme, url.host == senderURL.host, url.port == senderURL.port else {
                candidate.disconnect(); return
            }
            document = id; return
        }
        guard let id = payload["id"] as? String, let item = pending[id],
              item.document == document, payload["document_id"] as? String == item.document,
              item.generation == generation, let ok = payload["ok"] as? Bool else { return }
        pending.removeValue(forKey: id); item.timeout?.cancel()
        if ok { item.continuation.resume(returning: payload["result"]) }
        else {
            let error = payload["error"] as? [String: Any]
            let receipt = payload["result"] as? [String: Any]
            let applied = (receipt?["applied"] as? [Any])?.count
            let partial = receipt?["mutations_may_have_occurred"] as? Bool ?? false
            let suffix = applied.map { "; writes confirmed=\($0), mutations may have occurred=\(partial). Not retried." } ?? ""
            item.continuation.resume(throwing: Self.failure((error?["message"] as? String ?? "Browser operation failed.") + suffix))
        }
    }
    func addonPortDidDisconnect(_ candidate: AddonPort) {
        guard candidate === port else { return }
        invalidate("Browser document disconnected.")
    }
    func invalidate(_ reason: String) {
        generation &+= 1; document = nil
        let old = port; port = nil; old?.delegate = nil; old?.disconnect()
        let work = pending; pending.removeAll()
        for (_, item) in work { item.timeout?.cancel(); item.continuation.resume(throwing: Self.failure(reason)) }
    }
    func close() {
        guard !closed else { return }; invalidate("Browser closed."); closed = true
        session?.setAddonMessageDelegate(nil, extensionID: Self.extensionID, nativeApp: Self.nativeApp)
    }
    private func cancel(_ id: String, error: Error) {
        guard let item = pending.removeValue(forKey: id) else { return }
        port?.postMessage(["protocol": Self.wire, "id": id, "document_id": item.document, "action": "cancel"])
        item.timeout?.cancel(); item.continuation.resume(throwing: error)
    }
    func request(_ action: String, args: [String: Any], timeout: TimeInterval = 30) async throws -> Any? {
        try await Self.install()
        let waitingGeneration = document == nil ? nil : generation
        let deadline = Date().addingTimeInterval(min(timeout, 10))
        while !closed && document == nil && Date() < deadline {
            try Task.checkCancellation(); try await Task.sleep(nanoseconds: 50_000_000)
        }
        guard !closed, waitingGeneration == nil || waitingGeneration == generation, let document, let port else {
            throw Self.failure("Current document automation did not connect; no other tab was used.")
        }
        let id = UUID().uuidString
        return try await withTaskCancellationHandler(operation: {
            try Task.checkCancellation()
            return try await withCheckedThrowingContinuation { continuation in
                let timer = Task { @MainActor [weak self] in
                    do { try await Task.sleep(nanoseconds: UInt64(max(1, min(timeout, 60)) * 1_000_000_000)) }
                    catch { return }
                    self?.cancel(id, error: Self.failure("Browser command timed out; it was not replayed."))
                }
                pending[id] = Pending(document: document, generation: generation, continuation: continuation, timeout: timer)
                port.postMessage(["protocol": Self.wire, "id": id, "document_id": document, "action": action, "args": args])
            }
        }, onCancel: { [weak self] in Task { @MainActor in self?.cancel(id, error: CancellationError()) } })
    }
    func evaluate(_ script: String, timeout: TimeInterval = 10) async throws -> Any? {
        let result = try await request("evaluate", args: ["script": script], timeout: timeout)
        guard let envelope = result as? [String: Any], envelope["realm"] as? String == "gecko-content-script" else {
            throw Self.failure("Invalid Gecko script realm receipt.")
        }
        return envelope["value"]
    }
}
#endif
