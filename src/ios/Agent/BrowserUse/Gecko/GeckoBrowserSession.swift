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
    // A terminated/closed instance is never reusable. Only an explicit manager navigation
    // may replace it; do not resurrect a dead native session or replay an interaction.
    var isClosed: Bool { closed }
    var canReuse: Bool { !closed && !terminated && native.isOpen() }
    var promptObserved: ((String, String, String?, String) -> Void)?
    var humanInteractionAllowed: (() -> Bool)?
    var schedulingNotice: String = "图形调度状态尚未确认"
    private let promptCoordinator = GeckoPromptCoordinator()
    private var gpuObserver: NSObjectProtocol?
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
        gpuObserver = NotificationCenter.default.addObserver(forName: Notification.Name("Minis.Gecko.GPUActivity"), object: nil, queue: .main) { [weak self] note in
            let state = note.userInfo?["state"] as? String ?? "unknown"
            Task { @MainActor in
                guard let self, !self.closed else { return }
                self.updateSchedulingNotice(state)
            }
        }
        updateSchedulingNotice(MGBGPUActivitySummary())
        foregroundObserver = NotificationCenter.default.addObserver(forName: UIApplication.didBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in self?.setForeground(true) }
        }
        backgroundObserver = NotificationCenter.default.addObserver(forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in self?.setForeground(false) }
        }
    }
    private func updateSchedulingNotice(_ state: String) {
        let labels = ["foreground-granted":"活跃图形进程的前台申请已获准", "background-released":"图形前台角色已释放", "requesting":"图形前台角色申请中", "not-requested":"尚无活跃图形角色申请"]
        schedulingNotice = labels[state] ?? "图形调度受限，按普通角色继续"
        changed?()
    }
    private func accepts(_ candidate: GeckoSession) -> Bool { !closed && !terminated && candidate === native }
    static func allows(_ raw: String) -> Bool {
        guard let url = URL(string: raw), let host = url.host, !host.isEmpty,
              url.user == nil, url.password == nil else { return raw == "about:blank" }
        return ["http", "https"].contains(url.scheme?.lowercased() ?? "")
    }
    func setForeground(_ active: Bool) {
        guard !closed else { return }
        if !active { promptCoordinator.cancel() }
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
        complete(.failure(CancellationError())); automation.invalidate("Document navigation changed.")
        let id = UUID(); navigationID = id
        try await GeckoAutomationBridge.install()
        try Task.checkCancellation()
        guard canReuse, navigationID == id else { throw CancellationError() }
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
    func stop() { navigationID = UUID(); promptCoordinator.cancel(); native.stop(); loading = false; complete(.failure(CancellationError())); changed?() }
    func goBack() { if back { automation.invalidate("History changed."); native.goBack() } }
    func goForward() { if forward { automation.invalidate("History changed."); native.goForward() } }
    func reload() { automation.invalidate("Reload changed."); native.reload() }
    func close() {
        guard !closed else { return }; closed = true; navigationID = UUID()
        complete(.failure(CancellationError())); automation.close(); view.session = nil
        native.stop(); native.setFocused(false); native.setActive(false); native.close()
        if let foregroundObserver { NotificationCenter.default.removeObserver(foregroundObserver) }
        if let backgroundObserver { NotificationCenter.default.removeObserver(backgroundObserver) }
        if let gpuObserver { NotificationCenter.default.removeObserver(gpuObserver) }
        promptCoordinator.cancel(); promptCoordinator.discardStagedFiles(); promptObserved = nil; humanInteractionAllowed = nil
        downloadProgress = nil; downloadComplete = nil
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
        guard accepts(session) else { return }; promptCoordinator.cancel(); automation.invalidate("Page document replaced.")
        self.url = url; lastError = nil; loading = true; changed?()
    }
    func onPageStop(session: GeckoSession, success: Bool) {
        guard accepts(session) else { return }; loading = false
        if !success { lastError = GeckoAutomationBridge.failure("Gecko page failed.") }
        complete(success ? .success(()) : .failure(lastError!)); changed?()
    }
    func onPrompt(session: GeckoSession, request: PromptRequest) async -> PromptResponse? {
        guard accepts(session) else { return nil }
        if humanInteractionAllowed?() == true {
            let response = await promptCoordinator.present(request, in: view) { [weak self] in
                guard let self else { return false }
                return self.accepts(session) && self.humanInteractionAllowed?() == true
            }
            return accepts(session) ? response : nil
        }
        switch request {
        case .alert(let r):
            promptObserved?("alert", String(r.message.prefix(4096)), nil, "(dismissed)"); return .button(0)
        case .button(let r):
            promptObserved?("confirm", String(r.message.prefix(4096)), nil, "false"); return nil
        case .text(let r):
            promptObserved?("prompt", String(r.message.prefix(4096)), String(r.value.prefix(4096)), "null"); return nil
        case .beforeUnload:
            promptObserved?("alert", "网页请求离开确认，助手没有自动同意。", nil, "false"); return .beforeUnload(allowed: false)
        case .folderUpload: return .folderUpload(allowed: false)
        default:
            // Do not record HTTP-auth password/default credentials or file paths.
            promptObserved?("alert", "网页请求人工输入或权限，未自动授权。", nil, "cancelled"); return nil
        }
    }
    func onPromptUpdate(session: GeckoSession, request: PromptRequest) {
        if accepts(session) { promptCoordinator.cancel(id: request.id) } // stale choices are not accepted
    }
    func onPromptDismiss(session: GeckoSession, promptId: String) {
        if accepts(session) { promptCoordinator.cancel(id: promptId) }
    }
    func humanPresentationChanged() {
        if humanInteractionAllowed?() != true { promptCoordinator.cancel() }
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
        guard accepts(session) else { return }; terminated = true; loading = false; navigationID = UUID()
        promptCoordinator.cancel()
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
