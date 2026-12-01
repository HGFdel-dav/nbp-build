    // TEST DOUBLE: only a disposable persistence boundary, NOT production atomic commit.
    struct Snapshot { let items: [Item]; let currentID: String? }
    static func snapshot() throws -> Snapshot {
        let dir = MiniSightPetFile.directory.appendingPathComponent("costumes")
        let urls = (try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)) ?? []
        let items = try urls.filter { $0.pathExtension == "json" }.map { url -> Item in
            let m = try JSONDecoder().decode(Metadata.self, from: Data(contentsOf: url))
            return Item(name: m.id + ".png", title: m.title, bytes: m.bytes, variant: 0, metadata: m, preview: nil)
        }
        return Snapshot(items: items, currentID: nil)
    }
    static func commitAction(_ staged: URL, id: String, title: String, operation: MiniSightAssetOperation) throws -> Item {
        try operation.beginCommit()
        let fm = FileManager.default, root = MiniSightPetFile.directory
        try fm.createDirectory(at: root.appendingPathComponent("actionpacks"), withIntermediateDirectories: true)
        try fm.createDirectory(at: root.appendingPathComponent("costumes"), withIntermediateDirectories: true)
        try fm.copyItem(at: staged, to: root.appendingPathComponent("actionpacks/" + id))
        let m = Metadata(id: id, title: title, sourceKind: "singleImage", selectedVariant: 0, variants: 1,
            layoutVersion: 1, bytes: 1, sha256: String(repeating: "a", count: 64), revision: UUID().uuidString,
            createdAt: 0, upright: 1, actionPack: "actionpacks/\(id)/actions.json")
        try JSONEncoder().encode(m).write(to: root.appendingPathComponent("costumes/" + id + ".json"))
        HostProbe.commits += 1
        return Item(name: id + ".png", title: title, bytes: 1, variant: 0, metadata: m, preview: nil)
    }
    static func delete(_ item: Item) throws {
        guard let id = item.metadata?.id else { return }
        try? FileManager.default.removeItem(at: MiniSightPetFile.directory.appendingPathComponent("actionpacks/" + id))
        try? FileManager.default.removeItem(at: MiniSightPetFile.directory.appendingPathComponent("costumes/" + id + ".json"))
    }

    // TEST DOUBLE: compile compatibility only. Notification/UI propagation is
    // verified by native lifecycle tests, never counted as a host success.
    static func publishChange() {}

    // TEST DOUBLE for XCTest SDK typechecking only; full simulator execution
    // builds the real catalog. No production activate method is extracted here.
    static func activate(_ item: Item) throws {
        guard var meta = item.metadata else { throw Failure.verification }
        meta.revision = UUID().uuidString
        try JSONEncoder().encode(meta).write(to: MiniSightPetFile.directory.appendingPathComponent("pet.json"), options: .atomic)
    }
    static func activateDefault() throws {
        try? FileManager.default.removeItem(at: MiniSightPetFile.directory.appendingPathComponent("pet.json"))
    }
