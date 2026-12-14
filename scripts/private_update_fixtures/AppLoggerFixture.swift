// HOST FIXTURE ONLY: records the AppLogger API without CrashReporter or device I/O.
import Foundation
struct AppLogger {
    let category: String
    init(category: String) { self.category = category }
    nonisolated(unsafe) private static var lines: [String] = []
    private static let lock = NSLock()
    static var messages: [String] { lock.lock(); defer { lock.unlock() }; return lines }
    private func log(_ message: String) { Self.lock.lock(); Self.lines.append(message); Self.lock.unlock() }
    func info(_ message: String) { log(message) }
    func warning(_ message: String) { log(message) }
    func error(_ message: String) { log(message) }
}
