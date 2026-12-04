#if MINIS_GECKO_BROWSER
import UIKit
import GeckoView

// Adapted from fixed R PromptPresenter/PromptAlertController: same typed replies,
// limited to the owning visible window. No other chat's global top controller.
@MainActor
final class GeckoPromptCoordinator {
    private final class Alert: UIAlertController {
        var onDismissed: (() -> Void)?
        override func viewDidDisappear(_ animated: Bool) {
            super.viewDidDisappear(animated)
            let done = onDismissed; onDismissed = nil; done?()
        }
    }
    private var pending: (id: String, token: UUID, reply: CheckedContinuation<PromptResponse?, Never>)?
    private weak var controller: Alert?
    private var permitted: (() -> Bool)?
    private let documents = GeckoDocumentPrompt()
    private let forms = GeckoFormPrompt()
    private var formActive = false
    private var documentActive = false
    func discardStagedFiles() { documents.discardStagedFiles() }
    func cancel(id: String? = nil) {
        documents.cancel(id: id); forms.cancel(id: id)
        guard let value = pending, id == nil || value.id == id else { return }
        finish(token: value.token, response: nil)
    }
    private func finish(token: UUID, response: PromptResponse?) {
        guard let value = pending, value.token == token else { return }
        let accepted = permitted?() == true
        pending = nil; permitted = nil
        let old = controller; controller = nil; old?.onDismissed = nil
        old?.dismiss(animated: false)
        value.reply.resume(returning: accepted ? response : nil)
    }
    func present(_ request: PromptRequest, in view: UIView,
                 permitted: @escaping () -> Bool) async -> PromptResponse? {
        guard !documentActive, !formActive, pending == nil else { return nil }
        switch request {
        case .choice, .color, .dateTime:
            formActive = true; defer { formActive = false }
            return await forms.present(request, in: view, permitted: permitted)
        default: break
        }
        if case .file(let file) = request {
            documentActive = true; defer { documentActive = false }
            return await documents.present(file, in: view, permitted: permitted)
        }
        guard !Task.isCancelled, pending == nil, permitted(),
              let window = view.window, let scene = window.windowScene,
              scene.activationState == .foregroundActive,
              var presenter = window.rootViewController else { return nil }
        while let next = presenter.presentedViewController { presenter = next }
        guard !(presenter is UIAlertController), !presenter.isBeingDismissed else { return nil }
        let token = UUID()
        return await withTaskCancellationHandler(operation: {
            guard !Task.isCancelled else { return nil }
            return await withCheckedContinuation { continuation in
                self.pending = (request.id, token, continuation); self.permitted = permitted
                let alert = Alert(title: nil, message: nil, preferredStyle: .alert)
                self.controller = alert
                alert.onDismissed = { [weak self] in self?.finish(token: token, response: nil) }
                func add(_ title: String, _ style: UIAlertAction.Style = .default,
                         _ response: @escaping () -> PromptResponse?) {
                    alert.addAction(UIAlertAction(title: title, style: style) { [weak self] _ in
                        self?.finish(token: token, response: response())
                    })
                }
                switch request {
                case .alert(let r):
                    alert.title = String(r.title.prefix(256)); alert.message = String(r.message.prefix(4096))
                    add("好") { .button(0) }
                case .button(let r):
                    alert.title = String(r.title.prefix(256)); alert.message = String(r.message.prefix(4096))
                    let labels = ["ok":"确定", "cancel":"取消", "yes":"是", "no":"否"]
                    for index in 0..<min(3, r.buttonTitles.count) {
                        let key = r.buttonTitles[index]
                        let custom = r.customButtonTitles.indices.contains(index) ? r.customButtonTitles[index] : ""
                        let title = key == "custom" ? custom : (labels[key] ?? "")
                        if !title.isEmpty { add(String(title.prefix(128)), key == "cancel" ? .cancel : .default) { .button(index) } }
                    }
                    if alert.actions.isEmpty { add("取消", .cancel) { nil } }
                case .text(let r):
                    alert.title = String(r.title.prefix(256)); alert.message = String(r.message.prefix(4096))
                    alert.addTextField { $0.text = String(r.value.prefix(4096)) }
                    add("取消", .cancel) { nil }
                    add("确定") { [weak alert] in .text(alert?.textFields?.first?.text ?? "") }
                case .auth(let r):
                    alert.title = URL(string: r.uri)?.host.map { "登录 \($0)" } ?? "网页身份验证"
                    alert.message = r.level == 2 ? "由你确认后才会把所填信息交给该网页。" : "此验证连接可能不加密，请谨慎填写。"
                    if r.mode != "password" { alert.addTextField { $0.placeholder = "用户名"; $0.autocapitalizationType = .none } }
                    alert.addTextField { $0.placeholder = "密码"; $0.isSecureTextEntry = true }
                    add("取消", .cancel) { nil }
                    add("登录") { [weak alert] in
                        let fields = alert?.textFields ?? []
                        return .auth(username: r.mode == "password" ? r.username : (fields.first?.text ?? ""), password: fields.last?.text ?? "")
                    }
                case .beforeUnload:
                    alert.title = "离开网页？"; alert.message = "尚未保存的内容可能丢失。"
                    add("留在此页", .cancel) { .beforeUnload(allowed: false) }
                    add("离开", .destructive) { .beforeUnload(allowed: true) }
                default:
                    // Folder/capture/share permission is not fabricated.
                    self.finish(token: token, response: nil); return
                }
                guard permitted(), !Task.isCancelled else { self.finish(token: token, response: nil); return }
                presenter.present(alert, animated: true)
            }
        }, onCancel: { [weak self] in Task { @MainActor in self?.finish(token: token, response: nil) } })
    }
}
#endif
