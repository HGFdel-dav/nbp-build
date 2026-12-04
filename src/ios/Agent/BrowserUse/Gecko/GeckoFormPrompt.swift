#if MINIS_GECKO_BROWSER
import UIKit
import GeckoView

/// Fixed R select/date/color controls presented ONLY by the current human window.
/// Response ownership remains here: cancel, swipe, old callbacks and late tasks
/// cannot reply to a subsequent prompt. No global top-view lookup or permissions.
@MainActor
final class GeckoFormPrompt: NSObject, UIAdaptivePresentationControllerDelegate {
    private var pending: (id: String, token: UUID, reply: CheckedContinuation<PromptResponse?, Never>)?
    private weak var controller: UIViewController?
    private var permitted: (() -> Bool)?
    private var acceptValue: (() -> PromptResponse?)?
    private weak var confirmItem: UIBarButtonItem?
    private weak var cancelItem: UIBarButtonItem?
    private var activeChoices: [String: Bool] = [:]
    var active: Bool { pending != nil }

    func cancel(id: String? = nil) {
        guard let p = pending, id == nil || id == p.id else { return }
        finish(p.token, nil)
    }
    private func finish(_ token: UUID, _ result: PromptResponse?) {
        guard let p = pending, p.token == token else { return }
        let allowed = permitted?() == true
        pending = nil; permitted = nil; acceptValue = nil; activeChoices.removeAll()
        confirmItem?.target = nil; cancelItem?.target = nil; confirmItem = nil; cancelItem = nil
        let old = controller; controller = nil
        old?.presentationController?.delegate = nil; old?.dismiss(animated: false)
        p.reply.resume(returning: allowed ? result : nil)
    }
    @objc private func confirm(_ sender: UIBarButtonItem) {
        guard sender === confirmItem, let p = pending else { return }
        guard let result = acceptValue?() else {
            (controller as? UINavigationController)?.topViewController?.navigationItem.prompt = "所选值不符合网页范围或步长，请重新选择。"
            return
        }
        finish(p.token, result)
    }
    @objc private func cancelButton(_ sender: UIBarButtonItem) {
        guard sender === cancelItem, let p = pending else { return }
        finish(p.token, nil)
    }
    nonisolated func presentationControllerDidDismiss(_ presentationController: UIPresentationController) {
        Task { @MainActor [weak self] in
            let dismissed = presentationController.presentedViewController
            guard let self, self.controller === dismissed, let p = self.pending else { return }
            self.finish(p.token, nil)
        }
    }
    private func choiceIndex(_ choices: [PromptChoice]) -> [String: Bool]? {
        var index: [String: Bool] = [:], count = 0
        func scan(_ items: [PromptChoice], depth: Int, disabled: Bool) -> Bool {
            guard depth <= 8 else { return false }
            for item in items {
                count += 1; guard count <= 512 else { return false }
                if item.separator { continue }
                if let sub = item.items {
                    if !scan(sub, depth: depth + 1, disabled: disabled || item.disabled) { return false }
                } else {
                    guard !item.id.isEmpty, item.id.count <= 512, index[item.id] == nil else { return false }
                    index[item.id] = disabled || item.disabled
                }
            }
            return true
        }
        return scan(choices, depth: 0, disabled: false) ? index : nil
    }
    func present(_ request: PromptRequest, in view: UIView,
                 permitted: @escaping () -> Bool) async -> PromptResponse? {
        guard pending == nil, !Task.isCancelled, permitted(),
              let window = view.window, window.windowScene?.activationState == .foregroundActive,
              let presenter = window.rootViewController else { return nil }
        var host = presenter
        while let next = host.presentedViewController { host = next }
        guard !(host is UIAlertController), !host.isBeingDismissed, !host.isBeingPresented else { return nil }
        let token = UUID()
        return await withTaskCancellationHandler(operation: {
            guard !Task.isCancelled else { return nil }
            return await withCheckedContinuation { reply in
                self.pending = (request.id, token, reply); self.permitted = permitted
                let content: UIViewController
                switch request {
                case .choice(let r):
                    guard ["single", "menu", "multiple"].contains(r.mode), let index = self.choiceIndex(r.choices) else { self.finish(token, nil); return }
                    self.activeChoices = index
                    let initiallySelected = Self.selectedIDs(r.choices)
                    guard r.mode == "multiple" || initiallySelected.count <= 1 else { self.finish(token, nil); return }
                    content = GeckoChoiceViewController(choices: r.choices, single: r.mode != "multiple", disabledIDs: Set(index.filter { $0.value }.keys)) { [weak self] ids in
                        guard let self, self.pending?.token == token else { return }
                        guard let ids, Set(ids).count == ids.count, r.mode == "multiple" || ids.count <= 1,
                              ids.allSatisfy({ self.activeChoices[$0] == false || (self.activeChoices[$0] == true && initiallySelected.contains($0)) }),
                              (r.mode != "multiple" || initiallySelected.filter({ self.activeChoices[$0] == true }).isSubset(of: Set(ids))) else { self.finish(token, nil); return }
                        self.finish(token, .choices(ids))
                    }
                case .color(let r):
                    guard let color = Self.color(r.value) else { self.finish(token, nil); return }
                    let picker = UIColorPickerViewController(); picker.selectedColor = color; picker.supportsAlpha = false
                    content = picker
                    self.acceptValue = { [weak picker] in
                        guard let picker, let hex = Self.hex(picker.selectedColor) else { return nil }
                        return .color(hex)
                    }
                    self.addButtons(picker, title: "网页颜色")
                case .dateTime(let r):
                    guard let config = GeckoDateConfiguration(inputMode: r.mode, value: r.value,
                        min: r.min, max: r.max, step: r.step) else { self.finish(token, nil); return }
                    let picker = GeckoDateViewController(date: config.initial, pickerMode: config.pickerMode,
                        minDate: config.minimum, maxDate: config.maximum, minuteInterval: config.interval,
                        timeZone: config.timeZone)
                    content = picker
                    self.acceptValue = { [weak picker] in
                        guard let picker, let result = config.result(picker.selectedDate) else { return nil }
                        return .dateTime(result)
                    }
                    self.addButtons(picker, title: "网页日期与时间")
                default: self.finish(token, nil); return
                }
                let nav = UINavigationController(rootViewController: content)
                nav.modalPresentationStyle = .pageSheet; self.controller = nav
                guard permitted(), !Task.isCancelled else { self.finish(token, nil); return }
                host.present(nav, animated: true); nav.presentationController?.delegate = self
            }
        }, onCancel: { [weak self] in Task { @MainActor in self?.finish(token, nil) } })
    }
    private func addButtons(_ view: UIViewController, title: String) {
        view.title = title
        let cancel = UIBarButtonItem(barButtonSystemItem: .cancel, target: self, action: #selector(cancelButton(_:)))
        let confirm = UIBarButtonItem(barButtonSystemItem: .done, target: self, action: #selector(confirm(_:)))
        cancelItem = cancel; confirmItem = confirm
        view.navigationItem.leftBarButtonItem = cancel; view.navigationItem.rightBarButtonItem = confirm
    }
    private static func selectedIDs(_ choices: [PromptChoice]) -> Set<String> {
        var ids = Set<String>()
        for item in choices where !item.separator {
            if let sub = item.items { ids.formUnion(selectedIDs(sub)) }
            else if item.selected { ids.insert(item.id) }
        }
        return ids
    }
    private static func color(_ value: String) -> UIColor? {
        guard value.count == 7, value.first == "#", let n = UInt32(value.dropFirst(), radix: 16) else { return nil }
        return UIColor(red: CGFloat((n >> 16) & 255) / 255, green: CGFloat((n >> 8) & 255) / 255, blue: CGFloat(n & 255) / 255, alpha: 1)
    }
    private static func hex(_ color: UIColor) -> String? {
        var r: CGFloat = 0, g: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 0
        guard color.getRed(&r, green: &g, blue: &b, alpha: &a),
              [r, g, b].allSatisfy({ $0.isFinite && $0 >= 0 && $0 <= 1 }) else { return nil }
        return String(format: "#%02x%02x%02x", Int((r * 255).rounded()), Int((g * 255).rounded()), Int((b * 255).rounded()))
    }
}
#endif
