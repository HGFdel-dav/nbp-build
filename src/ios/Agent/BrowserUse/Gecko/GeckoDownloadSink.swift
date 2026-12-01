#if MINIS_GECKO_BROWSER
import Foundation
import GeckoView

@MainActor
final class GeckoDownloadSink {
    struct Work {
        let response: ExternalResponseInfo
        let destination: URL
        let centerID: UUID
        let progress: Progress
    }
    private var works: [String: Work] = [:]
    var active: Bool { !works.isEmpty }
    func begin(_ response: ExternalResponseInfo, sessionID: String?) {
        do {
            let total = response.contentLength ?? -1
            guard total <= 64 * 1024 * 1024,
                  !works.keys.contains(response.localFilePath), let sessionID else {
                response.cancel(); return
            }
            let source = URL(fileURLWithPath: response.localFilePath).resolvingSymlinksInPath()
            let home = URL(fileURLWithPath: NSHomeDirectory()).resolvingSymlinksInPath()
            guard source.path.hasPrefix(home.path + "/"), !source.hasDirectoryPath else { response.cancel(); return }
            let root = try GeckoBrowserActions.outputRoot(sessionID: sessionID, folder: "workspace")
            var name = GeckoBrowserActions.safeFilename(response.filename ?? source.lastPathComponent)
            if FileManager.default.fileExists(atPath: root.appendingPathComponent(name).path) { name = UUID().uuidString + "-" + name }
            let destination = root.appendingPathComponent(name)
            let progress = Progress(totalUnitCount: max(1, total))
            let id = BrowserDownloadCenter.shared.began(sessionId: sessionID, filename: name, progress: progress,
                onCancel: { [weak self] in self?.cancel(response.localFilePath) })
            works[response.localFilePath] = Work(response: response, destination: destination, centerID: id, progress: progress)
        } catch { response.cancel() }
    }
    func progressed(_ path: String, bytes: Int64) -> Bool {
        guard let work = works[path] else { return false }
        guard bytes >= 0, bytes <= 64 * 1024 * 1024 else { cancel(path); return false }
        work.progress.completedUnitCount = bytes
        return true
    }
    func complete(_ path: String, succeeded: Bool) {
        guard let work = works.removeValue(forKey: path) else { return }
        guard succeeded else { BrowserDownloadCenter.shared.failed(id: work.centerID, reason: "Gecko download failed or was cancelled."); return }
        do {
            let source = URL(fileURLWithPath: path).resolvingSymlinksInPath()
            let own = URL(fileURLWithPath: NSHomeDirectory()).resolvingSymlinksInPath()
            let values = try source.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey, .isSymbolicLinkKey])
            guard source.path.hasPrefix(own.path + "/"), values.isRegularFile == true,
                  values.isSymbolicLink != true, let count = values.fileSize, count <= 64 * 1024 * 1024,
                  !FileManager.default.fileExists(atPath: work.destination.path) else {
                throw GeckoAutomationBridge.failure("Download path/size/read-back refused.")
            }
            try FileManager.default.copyItem(at: source, to: work.destination)
            let size = try work.destination.resourceValues(forKeys: [.fileSizeKey]).fileSize
            guard size == count else { throw GeckoAutomationBridge.failure("Download read-back size mismatch.") }
            work.progress.completedUnitCount = Int64(count)
            BrowserDownloadCenter.shared.finished(id: work.centerID, sizeText: "\(count) bytes")
        } catch { BrowserDownloadCenter.shared.failed(id: work.centerID, reason: "Could not publish the Gecko download to its bound chat workspace.") }
    }
    private func cancel(_ path: String) {
        guard let work = works.removeValue(forKey: path) else { return }
        work.response.cancel()
        BrowserDownloadCenter.shared.failed(id: work.centerID, reason: "Cancelled; not restarted.")
    }
    func close() { for path in Array(works.keys) { cancel(path) } }
}
#endif
