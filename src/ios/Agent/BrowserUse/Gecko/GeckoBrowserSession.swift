#if MINIS_GECKO_BROWSER
import Foundation
import UIKit
import GeckoView

@MainActor
final class GeckoBrowserSession: NSObject, NavigationDelegate, ProgressDelegate, ContentDelegate, PromptDelegate {
    let native: GeckoSession
    let view: GeckoView
    let automation: GeckoAutomationBridge
    private(set) var url = ""
    private(set) var title = ""
    private(set) var loading = false
    private(set) var back = false
    private(set) var forward = false
    private(set) var terminated = false
    private(set) var lastError: Error?
    var changed: (() -> Void)?
    var popup: ((String, String, Bool) -> GeckoBrowserSession?)?
    var closeRequested: (() -> Void)?
    var externalDownload: ((ExternalResponseInfo) -> Void)?
    var downloadProgress: ((String, Int64) -> Bool)?
    var downloadComplete: ((String, Bool) -> Void)?
    private var closed = false
    private var navigation: CheckedContinuation<Void, Error>?
    private var navigationID = UUID()
    private var deadline: Task<Void, Never>?
    private var foregroundObserver: NSObjectProtocol?
    private var backgroundObserver: NSObjectProtocol?

    init(windowID: String? = nil, size: CGSize = CGSize(width: 390, height: 844)) {
        let native = GeckoSession(settings: GeckoSessionSettings(websiteMode: .mobile, pageZoom: .default,
            language: LanguageSetting(codes: ["zh-CN", "en"])))
        self.native = native
        self.view = GeckoView(frame: CGRect(origin: .zero, size: size))
        self.automation = GeckoAutomationBridge(session: native)
        super.init()
        native.navigationDelegate = self; native.progressDelegate = self; native.contentDelegate = self
        native.promptDelegate = self
        native.open(windowId: windowID); view.session = native
        if !native.isOpen() || native.engineView == nil {
            terminated = true; lastError = GeckoAutomationBridge.failure("Gecko native session could not open.")
        }
        native.setActive(!terminated); native.setFocused(false); native.setAddonTabActive(true)
        foregroundObserver = NotificationCenter.default.addObserver(forName: UIApplication.didBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in self?.setForeground(true) }
        }
        backgroundObserver = NotificationCenter.default.addObserver(forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in self?.setForeground(false) }
        }
    }
    private func accepts(_ candidate: GeckoSession) -> Bool { !closed && !terminated && candidate === native }
    static func allows(_ raw: String) -> Bool {
        guard let url = URL(string: raw), let host = url.host, !host.isEmpty,
              url.user == nil, url.password == nil else { return raw == "about:blank" }
        return ["http", "https"].contains(url.scheme?.lowercased() ?? "")
    }
    func setForeground(_ active: Bool) {
        guard !closed else { return }
        native.setActive(active && !terminated)
        if !active { native.setFocused(false); view.endEditing(true) }
    }
    private func complete(_ result: Result<Void, Error>) {
        deadline?.cancel(); deadline = nil
        guard let continuation = navigation else { return }
        navigation = nil
        continuation.resume(with: result)
    }
    func navigate(_ raw: String) async throws {
        guard !closed, !terminated, Self.allows(raw) else { throw GeckoAutomationBridge.failure("Invalid or closed browser target.") }
        try await GeckoAutomationBridge.install()
        complete(.failure(CancellationError())); automation.invalidate("Document navigation changed.")
        let id = UUID(); navigationID = id
        return try await withTaskCancellationHandler(operation: {
            try Task.checkCancellation()
            try await withCheckedThrowingContinuation { continuation in
                navigation = continuation; loading = true; changed?()
                deadline = Task { @MainActor [weak self] in
                    do { try await Task.sleep(nanoseconds: 30_000_000_000) } catch { return }
                    guard let self, self.navigationID == id else { return }
                    self.native.stop(); self.loading = false
                    self.complete(.failure(GeckoAutomationBridge.failure("Gecko navigation timed out; not retried."))); self.changed?()
                }
                native.load(raw)
            }
        }, onCancel: { [weak self] in Task { @MainActor in
            guard let self, self.navigationID == id else { return }
            self.stop(); self.complete(.failure(CancellationError()))
        } })
    }
    func load(_ raw: String) { Task { @MainActor [weak self] in do { try await self?.navigate(raw) } catch { self?.changed?() } } }
    func stop() { native.stop(); loading = false; complete(.failure(CancellationError())); changed?() }
    func goBack() { if back { automation.invalidate("History changed."); native.goBack() } }
    func goForward() { if forward { automation.invalidate("History changed."); native.goForward() } }
    func reload() { automation.invalidate("Reload changed."); native.reload() }
    func close() {
        guard !closed else { return }; closed = true
        complete(.failure(CancellationError())); automation.close(); view.session = nil
        native.stop(); native.setFocused(false); native.setActive(false); native.close()
        if let foregroundObserver { NotificationCenter.default.removeObserver(foregroundObserver) }
        if let backgroundObserver { NotificationCenter.default.removeObserver(backgroundObserver) }
        changed = nil; popup = nil; closeRequested = nil; externalDownload = nil
    }
    func snapshot(fullPage: Bool) async throws -> UIImage {
        guard !closed, !terminated else { throw GeckoAutomationBridge.failure("Browser process ended.") }
        let original = view.frame
        if fullPage {
            let height = try await automation.evaluate("return Math.min(32768, Math.max(document.documentElement.scrollHeight, innerHeight));")
            if let n = height as? NSNumber { view.frame.size.height = CGFloat(max(1, min(32768, n.doubleValue))) }
        }
        defer { view.frame = original; view.setNeedsLayout(); view.layoutIfNeeded() }
        view.setNeedsLayout(); view.layoutIfNeeded()
        guard view.bounds.width > 0, view.bounds.height > 0 else { throw GeckoAutomationBridge.failure("Browser viewport has no area.") }
        let format = UIGraphicsImageRendererFormat(); format.scale = 1
        let renderer = UIGraphicsImageRenderer(bounds: view.bounds, format: format)
        var drawn = false
        let image = renderer.image { _ in drawn = view.drawHierarchy(in: view.bounds, afterScreenUpdates: true) }
        guard drawn else { throw GeckoAutomationBridge.failure("The current Gecko surface could not be captured; no substitute engine image was returned.") }
        return image
    }
    func onLocationChange(session: GeckoSession, url: String?, permissions: [ContentPermission]) {
        guard accepts(session) else { return }; self.url = url ?? ""; changed?()
    }
    func onCanGoBack(session: GeckoSession, canGoBack: Bool) { guard accepts(session) else { return }; back = canGoBack; changed?() }
    func onCanGoForward(session: GeckoSession, canGoForward: Bool) { guard accepts(session) else { return }; forward = canGoForward; changed?() }
    func onLoadRequest(session: GeckoSession, request: LoadRequest) async -> AllowOrDeny {
        guard accepts(session), Self.allows(request.uri) else { return .deny }
        return .allow // onNewSession binds popups to this pool and preserves native opener.
    }
    func onPreNavigation(session: GeckoSession, request: LoadRequest) async -> AllowOrDeny {
        accepts(session) && Self.allows(request.uri) ? .allow : .deny
    }
    func onNewSession(session: GeckoSession, uri: String, windowId: String, target: LoadRequestTarget) async -> GeckoSession? {
        guard accepts(session), Self.allows(uri) else { return nil }
        let background: Bool
        switch target { case .background: background = true; default: background = false }
        return popup?(uri, windowId, background)?.native
    }
    func onLoadError(session: GeckoSession, error: WebRequestError) -> String? {
        guard accepts(session) else { return nil }; loading = false
        self.lastError = GeckoAutomationBridge.failure("Gecko page load failed; TLS validation was not disabled.")
        complete(.failure(lastError!)); changed?(); return nil
    }
    func onPageStart(session: GeckoSession, url: String) {
        guard accepts(session) else { return }; automation.invalidate("Page document replaced.")
        self.url = url; lastError = nil; loading = true; changed?()
    }
    func onPageStop(session: GeckoSession, success: Bool) {
        guard accepts(session) else { return }; loading = false
        if !success { lastError = GeckoAutomationBridge.failure("Gecko page failed.") }
        complete(success ? .success(()) : .failure(lastError!)); changed?()
    }
    func onPrompt(session: GeckoSession, request: PromptRequest) async -> PromptResponse? {
        guard accepts(session) else { return nil }
        switch request {
        case .alert: return .button(0)
        case .button: return nil // default cancel, never auto-accept payments/prompts
        case .beforeUnload: return .beforeUnload(allowed: false)
        case .folderUpload: return .folderUpload(allowed: false)
        default: return nil // no password, file or permission fabrication
        }
    }
    func onReloadCancelled(session: GeckoSession) {
        guard accepts(session) else { return }; loading = false
        complete(.failure(GeckoAutomationBridge.failure("Page cancelled this navigation."))); changed?()
    }
    func onProgressChange(session: GeckoSession, progress: Int) {}
    func onTitleChange(session: GeckoSession, title: String) { guard accepts(session) else { return }; self.title = String(title.prefix(512)); changed?() }
    func onCrash(session: GeckoSession) { failProcess(session) }
    func onKill(session: GeckoSession) { failProcess(session) }
    private func failProcess(_ session: GeckoSession) {
        guard accepts(session) else { return }; terminated = true; loading = false
        automation.invalidate("Browser content process ended.")
        lastError = GeckoAutomationBridge.failure("Browser process ended; re-navigate explicitly to rebuild.")
        complete(.failure(lastError!)); changed?()
    }
    func onCloseRequest(session: GeckoSession) { if accepts(session) { closeRequested?() } }
    func onExternalResponseProgress(session: GeckoSession, localFilePath: String, bytesReceived: Int64) -> Bool {
        accepts(session) && (downloadProgress?(localFilePath, bytesReceived) ?? false)
    }
    func onExternalResponseComplete(session: GeckoSession, localFilePath: String, succeeded: Bool) {
        guard accepts(session) else { return }; downloadComplete?(localFilePath, succeeded)
    }
    func onExternalResponse(session: GeckoSession, response: ExternalResponseInfo) async -> Bool {
        guard accepts(session) else { response.cancel(); return true }
        if let externalDownload { externalDownload(response) } else { response.cancel() }
        return true
    }
}
#endif
