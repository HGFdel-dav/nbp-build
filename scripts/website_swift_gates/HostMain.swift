import Foundation

func check(_ ok: Bool, _ label: String) {
    if !ok { FileHandle.standardError.write(Data("FAIL: \(label)\n".utf8)); exit(1) }
}
func rejects(_ label: String, _ body: () throws -> Void) {
    do { try body(); FileHandle.standardError.write(Data("FAIL: accepted \(label)\n".utf8)); exit(1) } catch {}
}
func tree(_ root: URL) throws -> [String: Data] {
    var result = [String: Data]()
    if let e = FileManager.default.enumerator(at: root, includingPropertiesForKeys: [.isRegularFileKey]) {
        for case let p as URL in e where (try p.resourceValues(forKeys: [.isRegularFileKey])).isRegularFile == true {
            result[String(p.path.dropFirst(root.path.count))] = try Data(contentsOf: p)
        }
    }
    return result
}
func temporaryNames() throws -> Set<String> {
    Set(try FileManager.default.contentsOfDirectory(atPath: FileManager.default.temporaryDirectory.path).filter { $0.hasPrefix("minisight-actions-") })
}
func independent(_ name: String = "pet-ray") throws -> Data {
    guard let s = MSWebsiteNonhumanFixture.archives[name], let b = Data(base64Encoded: s) else {
        throw NSError(domain: "required embedded ZIP missing: " + name, code: 1)
    }
    return b
}
func fixture(_ name: String) throws -> Data {
    try Data(contentsOf: URL(fileURLWithPath: CommandLine.arguments[1]).appendingPathComponent(name + ".zip"))
}

do {
    let fm = FileManager.default, root = MiniSightPetFile.directory
    try fm.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? fm.removeItem(at: root) }
    for p in ["../a", "a/../b", "/x", "a//x", "a\\b", "a/%2e", "x:", "x\n"] {
        check(!MiniSightActionImport.safePath(p), "path guard: " + p)
    }
    // Both text policy and actual openat ancestor traversal must reject symlinks.
    let outside = root.appendingPathComponent("outside"), link = root.appendingPathComponent("link")
    try fm.createDirectory(at: outside, withIntermediateDirectories: false)
    try Data("x".utf8).write(to: outside.appendingPathComponent("x"))
    try fm.createSymbolicLink(at: link, withDestinationURL: outside)
    rejects("ancestor symlink read") { _ = try MiniSightActionImport.read(root, "link/x", limit: 10) }
    try fm.removeItem(at: link); try fm.removeItem(at: outside)
    var created = [MiniSightAssetCatalog.Item]()
    for (name, figure, outfit) in [("pet-release", "whale", "maid"), ("pet-repack", "whale", "maid"), ("pet-owl", "ember-owl", "night")] {
        let item = try MSWebsiteModel.importZip(fixture(name), operation: MiniSightAssetOperation())
        created.append(item)
        let selection = try MSWebsiteModel.selection(in: item)
        check(selection.figureID == figure && selection.outfitID == outfit, "archive identity: " + name)
        check(selection.dynamicExpressions == (figure == "whale"), "authenticated release adapter")
        if figure == "whale" {
            check(try MSWebsiteModel.outfits(in: item).map(\.id) == ["maid", "cape", "crew", "sailor"], "release outfits")
        }
    }
    let s0 = try MSWebsiteModel.selection(in: created[0]), s1 = try MSWebsiteModel.selection(in: created[1])
    check(s0 == s1, "repacking cannot change source identity")
    for name in ["pet-extra", "pet-badsrc", "pet-badpng", "pet-missing"] {
        let before = try tree(root), commits = HostProbe.commits
        rejects(name) { _ = try MSWebsiteModel.importZip(fixture(name), operation: MiniSightAssetOperation()) }
        check(try tree(root) == before && HostProbe.commits == commits, "rejection side effects: " + name)
    }
    for name in ["pet-coo-bad-figure", "pet-coo-bad-atlas", "pet-coo-bad-descriptor", "pet-coo-extra", "pet-coo-unknown-js", "pet-coo-missing"] {
        let before = try tree(root), commits = HostProbe.commits
        rejects(name) { _ = try MSWebsiteModel.importZip(fixture(name), operation: MiniSightAssetOperation()) }
        check(try tree(root) == before && commits == HostProbe.commits, "Coo rejected resources preserve existing storage")
    }
    let coo = try MSWebsiteModel.importZip(fixture("pet-coo-source-bank"), operation: MiniSightAssetOperation())
    created.append(coo)
    check(try MSWebsiteModel.outfits(in: coo).map(\.id) == ["plain", "sailor", "bunny", "cat"], "authentic Coo outfit bank")
    for outfit in ["plain", "sailor", "bunny", "cat"] {
        let item = try MSWebsiteModel.importOutfit(coo, outfitID: outfit, operation: MiniSightAssetOperation())
        created.append(item)
        let selection = try MSWebsiteModel.selection(in: item)
        check(selection.figureID == "coo" && selection.outfitID == outfit && selection.dynamicExpressions && selection.bodyAdapter == MSWebsiteCooBank.adapter, "Coo source-bound selection")
        let packRoot = root.appendingPathComponent("actionpacks/" + item.metadata!.id)
        let manifest = try JSONDecoder().decode(MiniSightActionImport.Manifest.self, from: MiniSightActionImport.read(packRoot, "actions.json", limit: MiniSightActionImport.manifestLimit))
        check(manifest.clips.count == 12 && manifest.clips.allSatisfy { $0.frames.count == 24 }, "real bank actions not static fallback")
    }
    rejects("Coo unknown outfit") { _ = try MSWebsiteModel.importOutfit(coo, outfitID: "unrecorded", operation: MiniSightAssetOperation()) }
    for target in [MSWebsiteModel.Checkpoint.snapshotted, .frameWritten, .beforeCommit] {
        let op = MiniSightAssetOperation(); var reached = false
        let before = try tree(root), commits = HostProbe.commits
        rejects("Coo cancellation") {
            _ = try MSWebsiteModel.importOutfit(coo, outfitID: "bunny", operation: op) { point in
                if point == target { reached = true; check(op.cancel(), "Coo checkpoint cancel accepted") }
            }
        }
        check(reached && HostProbe.commits == commits, "Coo actual checkpoint reached without commit")
        check(try tree(root) == before, "Coo cancellation staging did not change existing storage")
    }
    let ray = try MSWebsiteModel.importZip(independent(), operation: MiniSightAssetOperation())
    created.append(ray)
    check(HostProbe.actions == ["idle"], "unknown role must remain static idle")
    check(HostProbe.layers.contains("wing_sit"), "unknown _sit part must not be stripped")
    check(try MSWebsiteModel.outfits(in: ray).map(\.id) == ["amber", "cyan"], "unknown outfits")
    for outfit in ["amber", "cyan"] {
        let item = try MSWebsiteModel.importOutfit(ray, outfitID: outfit, operation: MiniSightAssetOperation())
        created.append(item)
        let selection = try MSWebsiteModel.selection(in: item)
        check(selection.figureID == "paper-ray" && selection.outfitID == outfit && !selection.dynamicExpressions && selection.bodyAdapter == "static-parts-v1", "unknown selection")
    }
    let mimic = try MSWebsiteModel.importZip(independent("pet-ray-mimic"), operation: MiniSightAssetOperation())
    created.append(mimic)
    check(HostProbe.actions == ["idle"], "copied whale names cannot grant roles")
    check(try MSWebsiteModel.selection(in: mimic).bodyAdapter == "static-parts-v1", "mimic adapter")
    for name in MSWebsiteNonhumanFixture.archives.keys.sorted() where name.hasPrefix("bad-") {
        let before = try tree(root), temps = try temporaryNames(), commits = HostProbe.commits
        rejects(name) { _ = try MSWebsiteModel.importZip(independent(name), operation: MiniSightAssetOperation()) }
        check(try tree(root) == before && temporaryNames() == temps && HostProbe.commits == commits, "malformed clean rollback: " + name)
    }
    check(Set(created.map(\.id)).count == created.count, "imports have separate identities")
    var forgedMeta = ray.metadata!
    forgedMeta.revision = UUID().uuidString
    let forged = MiniSightAssetCatalog.Item(name: ray.name, title: ray.title, bytes: ray.bytes, variant: 0, metadata: forgedMeta, preview: nil)
    rejects("forged revision") { _ = try MSWebsiteModel.outfits(in: forged) }
    rejects("forged outfit import") { _ = try MSWebsiteModel.importOutfit(forged, outfitID: "cyan", operation: MiniSightAssetOperation()) }
    rejects("unknown outfit") { _ = try MSWebsiteModel.importOutfit(ray, outfitID: "missing", operation: MiniSightAssetOperation()) }
    let pack = root.appendingPathComponent("actionpacks/" + ray.metadata!.id), parked = root.appendingPathComponent("parked")
    try fm.moveItem(at: pack, to: parked)
    try fm.createSymbolicLink(at: pack, withDestinationURL: parked)
    rejects("retained ancestor symlink") { _ = try MSWebsiteModel.outfits(in: ray) }
    try fm.removeItem(at: pack); try fm.moveItem(at: parked, to: pack)
    for target in [MSWebsiteModel.Checkpoint.snapshotted, .frameWritten, .beforeCommit] {
        for isOutfit in [false, true] {
            let before = try tree(root), temps = try temporaryNames(), commits = HostProbe.commits
            let op = MiniSightAssetOperation(); var reached = false
            let progress: (MSWebsiteModel.Checkpoint) -> Void = { point in
                if point == target { reached = true; check(op.cancel(), "accepted checkpoint cancellation") }
            }
            do {
                if isOutfit { _ = try MSWebsiteModel.importOutfit(ray, outfitID: "cyan", operation: op, progress: progress) }
                else { _ = try MSWebsiteModel.importZip(independent(), operation: op, progress: progress) }
                check(false, "cancelled import accepted")
            } catch MiniSightAssetCatalog.Failure.cancelled {} catch { throw error }
            check(reached, "checkpoint was actually reached")
            check(try tree(root) == before && temporaryNames() == temps && commits == HostProbe.commits, "cancelled staging cleanup")
        }
    }
    let early = MiniSightAssetOperation(); check(early.cancel(), "early cancel")
    rejects("beginCommit after early cancel") { try early.beginCommit() }
    rejects("pre-cancelled ZIP") { _ = try MSWebsiteModel.importZip(independent(), operation: early) }
    let late = MiniSightAssetOperation(); try late.beginCommit()
    check(!late.cancel(), "late cancel must not claim success"); try late.check()
    try MiniSightAssetCatalog.delete(ray)
    rejects("deleted identity") { _ = try MSWebsiteModel.outfits(in: ray) }
    print("PASS real Swift ZIP/model/snapshot/outfit/identity/cancel/unknown-role core; UIKit render and atomic catalog commit are NOT executed")
} catch {
    FileHandle.standardError.write(Data("FAIL unexpected: \(error)\n".utf8)); exit(1)
}
