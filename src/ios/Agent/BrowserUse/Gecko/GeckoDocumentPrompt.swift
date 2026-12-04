#if MINIS_GECKO_BROWSER
import UIKit
import GeckoView
import UniformTypeIdentifiers

/// Adapted from R's FilePickerDocumentPicker + FilePickerStaging: user-selected
/// regular files only, copied into this App's temporary directory. No folder or
/// blanket sandbox extension and no access to another App's login data.
@MainActor
final class GeckoDocumentPrompt: NSObject, UIDocumentPickerDelegate, UIAdaptivePresentationControllerDelegate {
    private var pending: CheckedContinuation<PromptResponse?, Never>?
    private weak var controller: UIDocumentPickerViewController?
    private var requestID: String?
    private var permitted: (() -> Bool)?
    private var generation = UUID()
    private var multiple = false
    private var stagingSelection = false
    private var completedDirectories: [URL] = []
    func present(_ request: FilePickerPromptRequest, in view: UIView,
                 permitted: @escaping () -> Bool) async -> PromptResponse? {
        guard pending == nil, !Task.isCancelled, permitted(), ["single", "multiple"].contains(request.mode), request.capture == 0,
              let window = view.window, window.windowScene?.activationState == .foregroundActive,
              var presenter = window.rootViewController else { return nil }
        while let next = presenter.presentedViewController { presenter = next }
        guard !(presenter is UIAlertController), !presenter.isBeingDismissed else { return nil }
        generation = UUID(); let token = generation
        return await withTaskCancellationHandler(operation: {
            guard !Task.isCancelled else { return nil }
            return await withCheckedContinuation { continuation in
                self.pending = continuation; self.requestID = request.id; self.permitted = permitted
                self.multiple = request.mode == "multiple"
                let types = request.mimeTypes.compactMap { UTType(mimeType: $0) }
                let picker = UIDocumentPickerViewController(forOpeningContentTypes: types.isEmpty ? [.item] : types, asCopy: false)
                self.controller = picker; picker.delegate = self; picker.allowsMultipleSelection = self.multiple
                presenter.present(picker, animated: true); picker.presentationController?.delegate = self
            }
        }, onCancel: { [weak self] in Task { @MainActor in if self?.generation == token { self?.cancel() } } })
    }
    func cancel(id: String? = nil) {
        guard id == nil || requestID == id else { return }
        finish(nil)
    }
    private func finish(_ response: PromptResponse?) {
        guard let continuation = pending else { return }
        let allowed = permitted?() == true
        pending = nil; requestID = nil; permitted = nil; generation = UUID(); stagingSelection = false
        let old = controller; controller = nil
        old?.delegate = nil; old?.presentationController?.delegate = nil; old?.dismiss(animated: false)
        continuation.resume(returning: allowed ? response : nil)
    }
    func discardStagedFiles() {
        let dirs = completedDirectories; completedDirectories.removeAll()
        Task.detached { for directory in dirs { try? FileManager.default.removeItem(at: directory) } }
    }
    nonisolated func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) {
        Task { @MainActor [weak self] in guard self?.controller === controller else { return }; self?.finish(nil) }
    }
    nonisolated func presentationControllerDidDismiss(_ presentationController: UIPresentationController) {
        Task { @MainActor [weak self] in
            guard let self, self.pending != nil, !self.stagingSelection,
                  self.controller === presentationController.presentedViewController else { return }
            self.finish(nil)
        }
    }
    nonisolated func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
        Task { @MainActor [weak self] in self?.stageSelection(controller, urls: urls) }
    }
    private func stageSelection(_ controller: UIDocumentPickerViewController, urls: [URL]) {
        guard self.controller === controller, pending != nil, !stagingSelection else { return }
        guard permitted?() == true else { finish(nil); return }
        stagingSelection = true
        guard !urls.isEmpty, urls.count <= (multiple ? 16 : 1) else { finish(nil); return }
        let selected = urls
        let token = generation
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("MinisGeckoUpload-" + UUID().uuidString, isDirectory: true)
        Task { [weak self] in
            let paths = await Task.detached(priority: .userInitiated) { () -> [String]? in
                let fm = FileManager.default
                do {
                    try fm.createDirectory(at: directory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
                    var total: Int64 = 0, results: [String] = []
                    for (index, url) in selected.enumerated() {
                        let access = url.startAccessingSecurityScopedResource()
                        defer { if access { url.stopAccessingSecurityScopedResource() } }
                        let values = try url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey])
                        guard values.isRegularFile == true, values.isSymbolicLink != true, let size = values.fileSize else { throw CocoaError(.fileReadNoPermission) }
                        guard size >= 0, Int64(size) <= 64 * 1024 * 1024 - total else { throw CocoaError(.fileReadTooLarge) }
                        total += Int64(size)
                        let leaf = url.lastPathComponent.replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: ":", with: "_")
                        let destination = directory.appendingPathComponent("\(index)-" + String(leaf.prefix(160)))
                        try fm.copyItem(at: url, to: destination)
                        let copied = try destination.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey])
                        guard copied.isRegularFile == true, copied.fileSize == size else { throw CocoaError(.fileReadCorruptFile) }
                        try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: destination.path)
                        results.append(destination.path)
                    }
                    return results
                } catch { try? fm.removeItem(at: directory); return nil }
            }.value
            guard let self, self.generation == token, self.pending != nil else {
                try? FileManager.default.removeItem(at: directory); return
            }
            guard self.permitted?() == true else {
                try? FileManager.default.removeItem(at: directory); self.finish(nil); return
            }
            guard let paths else { self.finish(nil); return }
            self.completedDirectories.append(directory)
            self.finish(.files(["files": paths]))
        }
    }
}
#endif
