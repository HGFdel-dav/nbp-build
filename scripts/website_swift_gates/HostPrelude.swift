// Only app storage and render-boundary services are doubles. Never a ZIP/path/model implementation.
#if canImport(UIKit)
import UIKit
#else
final class UIImage {}
#endif
import UniformTypeIdentifiers

enum MiniSightPetFile {
    static let directory = FileManager.default.temporaryDirectory.appendingPathComponent("website-host-" + UUID().uuidString)
}
struct HostSkeleton { let animated: Bool }
enum HostProbe {
    nonisolated(unsafe) static var actions: [String] = []
    nonisolated(unsafe) static var layers: [String] = []
    nonisolated(unsafe) static var commits = 0
}
