// A disposable, device-local mirror of normalized subscription data only.
// No URLRequest/response, HTTP headers, credential or identity digest is encoded.
// Same instance + other login must be a miss, including across process launches.
import Foundation
import CryptoKit

struct SubscriptionQuotaArchive: Sendable {
    struct Row: Codable, Sendable {
        let savedAt: Date
        let snapshot: UpstreamQuotaSnapshot?
        let lastFullRefresh: Date?
        let record: QuotaRefreshRecord?

        func accepts(_ route: SubscriptionQuotaRoute, now: Date) -> Bool {
            guard savedAt <= now, now.timeIntervalSince(savedAt) <= 7 * 86_400,
                  (lastFullRefresh ?? .distantPast) <= now else { return false }
            if let r = record {
                guard r.attemptedAt <= now, (r.succeededAt ?? .distantPast) <= now,
                      (r.lastForcedAt ?? .distantPast) <= now,
                      (0..<1_000_000).contains(r.consecutiveFailures) else { return false }
            }
            guard let snapshot else { return lastFullRefresh == nil && record != nil }
            guard snapshot.subjectId == route.subject, snapshot.capturedAt <= now,
                  !snapshot.pools.isEmpty, snapshot.pools.count <= 512,
                  snapshot.pools.allSatisfy({ pool in
                      pool.subjectId == route.subject && pool.observedAt <= now &&
                      pool.windows.allSatisfy { $0.observedAt <= now }
                  }) else { return false }
            let keys = Set(snapshot.pools.map(\.id))
            return keys.count == snapshot.pools.count && snapshot.bindings.allSatisfy { keys.contains($0.poolKey) }
        }
    }

    private static let io = DispatchQueue(label: "minis.subscription-quota.archive", qos: .utility)
    private static let maxBytes = 1_048_576
    private static var directory: URL? {
        FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first?
            .appendingPathComponent("SubscriptionUsage-v1", isDirectory: true)
    }
    private static func filename(_ id: String) -> String {
        SHA256.hash(data: Data(id.utf8)).map { String(format: "%02x", $0) }.joined() + ".usage"
    }
    private let route: SubscriptionQuotaRoute
    private let key: SymmetricKey
    private let context: Data

    init(route: SubscriptionQuotaRoute, owner: String) {
        self.route = route
        let fields = ["minis.subscription.v1", route.id, route.vendor.rawValue, route.endpoint,
                      route.oauth ? "oauth" : "single-key"]
        let binding = Data(fields.map { "\($0.utf8.count):\($0)" }.joined().utf8)
        context = binding
        key = HKDF<SHA256>.deriveKey(inputKeyMaterial: SymmetricKey(data: Data(owner.utf8)),
                                     salt: Data("quota-archive-v1".utf8), info: binding, outputByteCount: 32)
    }

    func read() async -> Row? {
        await withCheckedContinuation { continuation in
            Self.io.async {
                guard let url = Self.directory?.appendingPathComponent(Self.filename(route.id)),
                      let size = try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize,
                      size > 0, size <= Self.maxBytes,
                      let bytes = try? Data(contentsOf: url), bytes.count <= Self.maxBytes,
                      let box = try? AES.GCM.SealedBox(combined: bytes),
                      let decoded = try? AES.GCM.open(box, using: key, authenticating: context),
                      let row = try? JSONDecoder().decode(Row.self, from: decoded),
                      row.accepts(route, now: Date()) else { continuation.resume(returning: nil); return }
                continuation.resume(returning: row)
            }
        }
    }

    // Reads, pruning and replacements use the same serial queue. A slow old
    // write cannot overtake a newer observation, rejection or deletion.
    func write(_ row: Row) {
        Self.io.async {
            guard let directory = Self.directory else { return }
            let url = directory.appendingPathComponent(Self.filename(route.id))
            do {
                guard row.accepts(route, now: Date()) else { return }
                let normalized = try JSONEncoder().encode(row)
                guard let bytes = try AES.GCM.seal(normalized, using: key, authenticating: context).combined,
                      bytes.count <= Self.maxBytes else { return }
                try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
                try bytes.write(to: url, options: [.atomic, .completeFileProtection])
            } catch {
                // Cache is optional. Never write a plaintext fallback on error.
                if row.snapshot == nil { try? FileManager.default.removeItem(at: url) }
            }
        }
    }

    static func prune(keeping ids: Set<String>) {
        io.async {
            guard let directory,
                  let urls = try? FileManager.default.contentsOfDirectory(at: directory,
                      includingPropertiesForKeys: [.contentModificationDateKey]) else { return }
            let keep = Set(ids.map(filename))
            for url in urls where url.pathExtension == "usage" {
                let modified = try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate
                if !keep.contains(url.lastPathComponent) || (modified.map { -$0.timeIntervalSinceNow > 7 * 86_400 } ?? false) {
                    try? FileManager.default.removeItem(at: url)
                }
            }
        }
    }
}
