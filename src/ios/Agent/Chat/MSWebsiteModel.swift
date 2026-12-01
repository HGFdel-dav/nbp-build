import Foundation
import Darwin
import UIKit
import ImageIO
import CryptoKit

/// Static website model adapter (release or declared bounded subset). No WebKit/JS runtime.
enum MSWebsiteModel {
    private typealias Pack = MiniSightActionImport
    private struct Part: Decodable { let id, tex: String; let src, blend: String?; let z: Double; let box: [CGFloat]; let parent: String? }
    private struct Swing: Decodable { let parent: String; let pivot: [CGFloat]; let gain: CGFloat? }
    private struct Outfit: Decodable { let id: String; let parts: [Part]?; let pivots: [String: [CGFloat]]?; let deformers: [String: Swing]? }
    private struct Units: Decodable { let S, X0, FEET: CGFloat }
    private struct Eye: Decodable {
        let ball, iris, lash, hl, lidFit: [CGFloat]
    }
    private struct Features: Decodable { let sprites: [String: [CGFloat]]; let eyes: [String: Eye]? }
    private struct Model: Decodable { let parts: [Part]; let outfits: [Outfit]; let units: Units; let feat: Features; let pivots: [String: [CGFloat]]? }
    enum Unsupported: LocalizedError {
        case version
        var errorDescription: String? { "网站素材不符合受支持的静态模型格式，或 ZIP 资源校验失败。" }
    }
    // Internal synchronous progress is also a deterministic cancellation seam for XCTest.
    enum Checkpoint: Equatable { case snapshotted, frameWritten, beforeCommit }
    struct Selection: Codable, Equatable {
        let schema: Int
        let figureID, outfitID, sourceModelSHA256, bodyAdapter: String
        let dynamicExpressions: Bool
    }
    private static let releaseManifests = [
        "originals/model.json": "22d0c87ffb2d25e168139694f989f09606e79ea72b37d2979cd1d0bfe2d9510c",
        "originals/figure.json": "cc18557d2d2d8726b3f31382c0ccec320c5a94aba404c7588200629c58a8af77",
        "live/model.json": "b8b6a274374fe201981305bd62a5e41532719295a35a2ec514bce76ce2b25a58"
    ]
    private static func digest(_ data: Data) -> String { SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined() }
    private static func token(_ s: String, limit: Int = 80) -> Bool {
        !s.isEmpty && s.utf8.count <= limit && s.utf8.allSatisfy {
            (65...90).contains($0) || (97...122).contains($0) || (48...57).contains($0) || $0 == 45 || $0 == 95
        }
    }
    private static func outfitToken(_ s: String) -> Bool {
        guard let first = s.utf8.first else { return false }
        return token(s, limit: 48) && ((65...90).contains(first) || (97...122).contains(first) || (48...57).contains(first))
    }
    private static func releaseProfile(_ stage: URL) throws -> Bool {
        // Names, copied pivots or a figure.id of "whale" are NOT a rig declaration.
        for path in releaseManifests.keys.sorted() {
            if digest(try Pack.read(stage, "website/" + path, limit: Pack.manifestLimit)) != releaseManifests[path] { return false }
        }
        return true
    }
    static func importFolder(_ root: URL, operation: MiniSightAssetOperation, outfitID: String? = nil, progress: ((Checkpoint) -> Void)? = nil) throws -> MiniSightAssetCatalog.Item {
        guard root.isFileURL else { throw Unsupported.version }
        return try assemble(operation, outfitID: outfitID, progress: progress) { stage in
            let scoped = root.startAccessingSecurityScopedResource()
            defer { if scoped { root.stopAccessingSecurityScopedResource() } }
            var error: NSError?, result: Result<Void, Error> = .failure(Unsupported.version)
            NSFileCoordinator(filePresenter: nil).coordinate(readingItemAt: root, options: [], error: &error) { selected in
                result = Result { try snapshot({ try Pack.read(selected, $0, limit: $1) }, stage, operation) }
            }
            if let error { throw error }; try result.get()
        }
    }
    private final class Resources {
        let operation: MiniSightAssetOperation
        var data = [String: Data]()
        init(_ operation: MiniSightAssetOperation) { self.operation = operation }
    }
    static func importZipFile(_ file: URL, operation: MiniSightAssetOperation, outfitID: String? = nil, progress: ((Checkpoint) -> Void)? = nil) throws -> MiniSightAssetCatalog.Item {
        try operation.check()
        guard file.isFileURL else { throw Unsupported.version }
        let scoped = file.startAccessingSecurityScopedResource()
        defer { if scoped { file.stopAccessingSecurityScopedResource() } }
        var error: NSError?, result: Result<Data, Error> = .failure(Unsupported.version)
        NSFileCoordinator(filePresenter: nil).coordinate(readingItemAt: file, options: [], error: &error) { url in
            result = Result {
                // A document provider may grant access to the file but not its parent.
                let fd = open(url.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK)
                guard fd >= 0 else { throw Pack.Invalid.path }
                let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
                defer { try? handle.close() }
                var info = stat()
                guard fstat(fd, &info) == 0, info.st_mode & mode_t(S_IFMT) == mode_t(S_IFREG),
                      info.st_size > 0, info.st_size <= Int64(MiniSightAssetCatalog.maxInputBytes) else { throw Pack.Invalid.limits }
                let bytes = try MiniSightAssetCatalog.boundedData(handle, limit: Int(info.st_size))
                guard bytes.count == Int(info.st_size) else { throw Pack.Invalid.limits }
                return bytes
            }
        }
        if let error { throw error }
        return try importZip(result.get(), operation: operation, outfitID: outfitID, progress: progress)
    }
    static func importZip(_ data: Data, operation: MiniSightAssetOperation, outfitID: String? = nil, progress: ((Checkpoint) -> Void)? = nil) throws -> MiniSightAssetCatalog.Item {
        try operation.check()
        guard data.count <= 24 * 1024 * 1024 else { throw Pack.Invalid.limits }
        let resources = Resources(operation)
        let accepted = data.withUnsafeBytes { (raw: UnsafeRawBufferPointer) in
            MSPetVisitZip(raw.baseAddress, raw.count, { context, name, buffer, count in
                guard let context, let name, let buffer else { return 0 }
                let r = Unmanaged<Resources>.fromOpaque(context).takeUnretainedValue()
                guard (try? r.operation.check()) != nil else { return 0 }
                r.data[String(cString: name)] = Data(bytes: buffer, count: count)
                return 1
            }, Unmanaged.passUnretained(resources).toOpaque())
        }
        try operation.check(); guard accepted != 0 else { throw Unsupported.version }
        return try assemble(operation, outfitID: outfitID, progress: progress) { stage in
            var used = Set<String>()
            try snapshot({ path, limit in
                guard let b = resources.data[path], b.count <= limit else { throw Unsupported.version }
                used.insert(path); return b
            }, stage, operation)
            guard used.count == resources.data.count else { throw Unsupported.version }
            resources.data.removeAll()
        }
    }
    struct OutfitChoice: Identifiable {
        let id: String
        let title: String
    }
    // Call on the catalog I/O queue, never from a SwiftUI body.
    static func outfits(in item: MiniSightAssetCatalog.Item) throws -> [OutfitChoice] {
        let prefix = try retainedWebsitePrefix(item)
        let bytes = try Pack.read(MiniSightPetFile.directory, prefix + "originals/model.json", limit: Pack.manifestLimit)
        if MSWebsiteCooBank.matches(bytes) { return try MSWebsiteCooBank.choices(bytes) }
        let model = try JSONDecoder().decode(Model.self, from: bytes)
        guard (1...32).contains(model.outfits.count),
              Set(model.outfits.map { $0.id }).count == model.outfits.count else { throw Unsupported.version }
        return try model.outfits.map { outfit in
            guard outfitToken(outfit.id) else { throw Unsupported.version }
            return OutfitChoice(id: outfit.id, title: outfit.id)
        }
    }
    static func importOutfit(_ item: MiniSightAssetCatalog.Item, outfitID: String,
                             operation: MiniSightAssetOperation, progress: ((Checkpoint) -> Void)? = nil) throws -> MiniSightAssetCatalog.Item {
        try operation.check()
        let prefix = try retainedWebsitePrefix(item)
        return try assemble(operation, outfitID: outfitID, progress: progress) { stage in
            try snapshot({ try Pack.read(MiniSightPetFile.directory, prefix + $0, limit: $1) }, stage, operation)
        }
    }
    private static func retainedWebsitePrefix(_ item: MiniSightAssetCatalog.Item) throws -> String {
        guard let meta = item.metadata, meta.valid, item.name == meta.id + ".png", item.variant == 0,
              meta.actionPack == "actionpacks/\(meta.id)/actions.json" else { throw Unsupported.version }
        // Refuse stale/deleted/forged catalog rows. Open every ancestor relative
        // to the trusted pet directory; a deep URL root only protects its last component.
        let stored = try JSONDecoder().decode(MiniSightAssetCatalog.Metadata.self,
            from: Pack.read(MiniSightPetFile.directory, "costumes/\(meta.id).json", limit: 16 * 1024))
        guard stored == meta else { throw Unsupported.version }
        return "actionpacks/\(meta.id)/website/"
    }
    static func selection(in item: MiniSightAssetCatalog.Item) throws -> Selection {
        let prefix = try retainedWebsitePrefix(item)
        return try JSONDecoder().decode(Selection.self, from: Pack.read(MiniSightPetFile.directory,
            String(prefix.dropLast("website/".count)) + "website-selection.json", limit: Pack.manifestLimit))
    }

    // Invoked on MiniSightAssetCatalog.io. Keeps the same costume identity and
    // poster; only authenticated retained website parts can make an upgrade.
    // Internal fault seams are nil in production, and never accept cancellation
    // after beginCommit has won the MiniSightAssetOperation lock.
    enum ActionUpgradeStep: Equatable {
        case generationInstalled, wrote(Int), verified, restoring(Int)
    }
    struct ActionUpgradeRollbackFailure: LocalizedError {
        let original: Error
        let failures: [String]
        var errorDescription: String? {
            "动作升级失败：\(original.localizedDescription)；恢复未完成：\(failures.joined(separator: "; "))"
        }
    }
    final class ActionUpgradeCandidate {
        let stage: URL
        let current, costume, manifest, selection, capabilities: Data
        let id, generation: String
        let stagedHashes: [String: String]
        fileprivate init(stage: URL, current: Data, costume: Data, manifest: Data,
             selection: Data, capabilities: Data, id: String, generation: String,
             stagedHashes: [String: String]) {
            self.stage = stage; self.current = current; self.costume = costume
            self.manifest = manifest; self.selection = selection; self.capabilities = capabilities
            self.id = id; self.generation = generation; self.stagedHashes = stagedHashes
        }
        deinit { try? FileManager.default.removeItem(at: stage) }
    }
    private static func upgradeStageHashes(_ stage: URL, id: String, selection: Selection,
        operation: MiniSightAssetOperation) throws -> [String: String] {
        let manifestData = try Pack.read(stage, "actions.json", limit: Pack.manifestLimit)
        let manifest = try Pack.parse(manifestData)
        let selectionData = try Pack.read(stage, "website-selection.json", limit: Pack.manifestLimit)
        let capabilitiesData = try Pack.read(stage, "website-capabilities.json", limit: Pack.manifestLimit)
        let capabilities = try JSONDecoder().decode(Capabilities.self, from: capabilitiesData)
        let actions = ["idle", "walkLeft", "walkRight", "jump", "wave"] + interactionActions.map(\.name)
        guard manifest.id == id, try JSONDecoder().decode(Selection.self, from: selectionData) == selection,
              capabilities.schema == 1, capabilities.adapter == selection.bodyAdapter,
              capabilities.outfitID == selection.outfitID, capabilities.dynamicExpressions,
              manifest.clips.count == actions.count, capabilities.actions.count == actions.count,
              Set(capabilities.actions.map(\.action)) == Set(actions),
              Set(capabilities.actions.map(\.clipID)).count == actions.count else { throw Unsupported.version }
        for clip in manifest.clips {
            guard let capability = capabilities.actions.first(where: { $0.clipID == clip.id }),
                  capability.role == clip.role, capability.frameCount == clip.frames.count,
                  abs(capability.duration - clip.frames.reduce(0.0, { $0 + $1.duration })) < 1e-6,
                  clip.id == (capability.action == "idle" ? selection.outfitID : selection.outfitID + "-" + capability.action)
                else { throw Unsupported.version }
        }
        var hashes = ["actions.json": digest(manifestData), "website-selection.json": digest(selectionData),
                      "website-capabilities.json": digest(capabilitiesData)]
        for path in Set(manifest.clips.flatMap(\.frames).map(\.file)).sorted() {
            try operation.check()
            guard path.hasPrefix("frames/") else { throw Unsupported.version }
            hashes[path] = digest(try Pack.read(stage, path, limit: MiniSightAssetCatalog.maxInputBytes))
        }
        return hashes
    }
    // The immutable frame generation and BOTH metadata revisions form the
    // completion marker. A process dying after any earlier write is eligible
    // for authenticated re-generation on the next force refresh, even if the
    // selection adapter was already v3. This is recoverability, not five-file
    // atomicity; no currently selected character may be replaced.
    private static func actionUpgradeComplete(_ manifest: Pack.Manifest, capability: Capabilities,
        selection: Selection, current: MiniSightAssetCatalog.Metadata,
        costume: MiniSightAssetCatalog.Metadata) -> Bool {
        let names = ["idle", "walkLeft", "walkRight", "jump", "wave"] + interactionActions.map(\.name)
        guard selection.bodyAdapter == "whale-rigid-actions-v3",
              capability.adapter == selection.bodyAdapter,
              manifest.clips.count == names.count, capability.actions.count == names.count,
              Set(capability.actions.map(\.action)) == Set(names),
              Set(capability.actions.map(\.clipID)).count == names.count,
              let first = manifest.clips.first?.frames.first?.file,
              let generation = first.split(separator: "/").first.map(String.init),
              generation.hasPrefix("actions-v3-") else { return false }
        let revision = String(generation.dropFirst("actions-v3-".count))
        guard UUID(uuidString: revision) != nil,
              current.revision == revision, costume.revision == revision else { return false }
        for clip in manifest.clips {
            guard let action = capability.actions.first(where: { $0.clipID == clip.id }),
                  clip.role == action.role, clip.frames.count == action.frameCount,
                  abs(action.duration - clip.frames.reduce(0.0, { $0 + $1.duration })) < 1e-6,
                  clip.id == (action.action == "idle" ? selection.outfitID : selection.outfitID + "-" + action.action),
                  clip.frames.allSatisfy({ $0.file.hasPrefix(generation + "/frames/") }) else { return false }
        }
        return true
    }
    static func prepareCurrentActionUpgrade(operation: MiniSightAssetOperation,
        progress: ((Checkpoint) -> Void)? = nil) throws -> ActionUpgradeCandidate? {
        try operation.check()
        let root = MiniSightPetFile.directory
        let current = try Pack.read(root, "pet.json", limit: 16 * 1024)
        let meta = try JSONDecoder().decode(MiniSightAssetCatalog.Metadata.self, from: current)
        guard meta.valid, meta.actionPack == "actionpacks/\(meta.id)/actions.json",
              meta.layoutVersion == 1, meta.selectedVariant == 0 else { return nil }
        let prefix = "actionpacks/\(meta.id)/"
        let selectionData = try Pack.read(root, prefix + "website-selection.json", limit: Pack.manifestLimit)
        let selected = try JSONDecoder().decode(Selection.self, from: selectionData)
        // Both adapters may be seen after an interrupted update. Only the
        // authenticated same-character source may complete that update.
        guard ["whale-rigid-expressions-v2", "whale-rigid-actions-v3"].contains(selected.bodyAdapter),
              selected.sourceModelSHA256 == releaseManifests["originals/model.json"],
              selected.dynamicExpressions else { return nil }
        guard selected.schema == 1, token(selected.figureID), outfitToken(selected.outfitID) else { throw Unsupported.version }
        let capabilitiesData = try Pack.read(root, prefix + "website-capabilities.json", limit: Pack.manifestLimit)
        let capability = try JSONDecoder().decode(Capabilities.self, from: capabilitiesData)
        guard capability.schema == 1,
              ["whale-rigid-expressions-v2", "whale-rigid-actions-v3"].contains(capability.adapter),
              capability.outfitID == selected.outfitID, capability.dynamicExpressions else { throw Unsupported.version }
        let costume = try Pack.read(root, "costumes/\(meta.id).json", limit: 16 * 1024)
        let stored = try JSONDecoder().decode(MiniSightAssetCatalog.Metadata.self, from: costume)
        // activate() legitimately gives pet.json a different revision. No other
        // metadata difference is allowed, including outfit/identity/layout data.
        var comparable = meta; comparable.revision = stored.revision
        guard stored.valid, stored == comparable else { throw Unsupported.version }
        let manifest = try Pack.read(root, prefix + "actions.json", limit: Pack.manifestLimit)
        let installed = try Pack.parse(manifest)
        guard installed.id == meta.id else { throw Unsupported.version }
        if actionUpgradeComplete(installed, capability: capability, selection: selected,
            current: meta, costume: stored) { return nil }
        let stage = try Pack.temporary()
        var retained = false
        defer { if !retained { try? FileManager.default.removeItem(at: stage) } }
        try snapshot({ try Pack.read(root, prefix + "website/" + $0, limit: $1) }, stage, operation)
        progress?(.snapshotted); try operation.check()
        guard try releaseProfile(stage) else { throw Unsupported.version }
        struct Figure: Decodable { let id: String }
        let figure = try JSONDecoder().decode(Figure.self, from: Pack.read(stage, "website/originals/figure.json", limit: Pack.manifestLimit))
        guard figure.id == selected.figureID else { throw Unsupported.version }
        let outfit = try render(stage, meta.id, operation, outfitID: selected.outfitID, release: true, progress: progress)
        guard outfit == selected.outfitID else { throw Unsupported.version }
        let nextSelection = Selection(schema: selected.schema, figureID: selected.figureID, outfitID: outfit,
            sourceModelSHA256: selected.sourceModelSHA256, bodyAdapter: "whale-rigid-actions-v3", dynamicExpressions: true)
        try Pack.save(JSONEncoder().encode(nextSelection), root: stage, path: "website-selection.json")
        _ = try Pack.validate(stage, operation: operation)
        let hashes = try upgradeStageHashes(stage, id: meta.id, selection: nextSelection, operation: operation)
        let generation = "actions-v3-" + UUID().uuidString
        retained = true
        return ActionUpgradeCandidate(stage: stage, current: current, costume: costume, manifest: manifest,
            selection: selectionData, capabilities: capabilitiesData, id: meta.id, generation: generation, stagedHashes: hashes)
    }
    static func commitCurrentActionUpgrade(_ candidate: ActionUpgradeCandidate,
        operation: MiniSightAssetOperation, progress: ((Checkpoint) -> Void)? = nil,
        fault: ((ActionUpgradeStep) throws -> Void)? = nil) throws {
        try operation.check()
        let root = MiniSightPetFile.directory, stage = candidate.stage
        let prefix = "actionpacks/\(candidate.id)/"
        // beforeCommit is still cancellable, including its synchronous test seam.
        progress?(.beforeCommit); try operation.check()
        let oldSelection = try JSONDecoder().decode(Selection.self, from: candidate.selection)
        let expectedSelection = Selection(schema: oldSelection.schema, figureID: oldSelection.figureID,
            outfitID: oldSelection.outfitID, sourceModelSHA256: oldSelection.sourceModelSHA256,
            bodyAdapter: "whale-rigid-actions-v3", dynamicExpressions: true)
        guard try upgradeStageHashes(stage, id: candidate.id, selection: expectedSelection,
            operation: operation) == candidate.stagedHashes else { throw Unsupported.version }
        // Typed decoding: a changed stage must throw, never trap via as!.
        let rawManifest = try Pack.read(stage, "actions.json", limit: Pack.manifestLimit)
        guard digest(rawManifest) == candidate.stagedHashes["actions.json"] else { throw Unsupported.version }
        var manifest = try Pack.parse(rawManifest)
        for ci in manifest.clips.indices {
            for fi in manifest.clips[ci].frames.indices {
                let path = manifest.clips[ci].frames[fi].file
                guard path.hasPrefix("frames/") else { throw Unsupported.version }
                manifest.clips[ci].frames[fi].file = candidate.generation + "/" + path
            }
        }
        let nextManifest = try JSONEncoder().encode(manifest)
        _ = try Pack.parse(nextManifest)
        let nextSelection = try Pack.read(stage, "website-selection.json", limit: Pack.manifestLimit)
        let nextCapabilities = try Pack.read(stage, "website-capabilities.json", limit: Pack.manifestLimit)
        guard digest(nextSelection) == candidate.stagedHashes["website-selection.json"],
              digest(nextCapabilities) == candidate.stagedHashes["website-capabilities.json"] else { throw Unsupported.version }
        var current = try JSONDecoder().decode(MiniSightAssetCatalog.Metadata.self, from: candidate.current)
        var costume = try JSONDecoder().decode(MiniSightAssetCatalog.Metadata.self, from: candidate.costume)
        let revision = String(candidate.generation.dropFirst("actions-v3-".count))
        guard UUID(uuidString: revision) != nil else { throw Unsupported.version }
        current.revision = revision; costume.revision = revision
        let updates: [(path: String, old: Data, next: Data)] = [
            (prefix + "actions.json", candidate.manifest, nextManifest),
            (prefix + "website-capabilities.json", candidate.capabilities, nextCapabilities),
            (prefix + "website-selection.json", candidate.selection, nextSelection),
            ("costumes/\(candidate.id).json", candidate.costume, try JSONEncoder().encode(costume)),
            ("pet.json", candidate.current, try JSONEncoder().encode(current))]
        let payload = stage.appendingPathComponent(candidate.generation, isDirectory: true)
        try FileManager.default.createDirectory(at: payload, withIntermediateDirectories: false)
        try FileManager.default.moveItem(at: stage.appendingPathComponent("frames", isDirectory: true),
            to: payload.appendingPathComponent("frames", isDirectory: true))
        // Serial I/O queue + exact bytes for ALL five live files stops a stale
        // prepare overwriting a later selection, outfit, revision, or pack edit.
        for update in updates {
            try operation.check()
            guard try Pack.read(root, update.path, limit: Pack.manifestLimit) == update.old else { throw Unsupported.version }
        }
        let destination = root.appendingPathComponent(prefix + candidate.generation, isDirectory: true)
        guard !FileManager.default.fileExists(atPath: destination.path) else { throw Unsupported.version }
        try operation.beginCommit() // Cancellation linearization point; no checks can cancel below.
        var attempted = 0
        do {
            try FileManager.default.moveItem(at: payload, to: destination)
            try fault?(.generationInstalled)
            // Verify complete immutable destination BEFORE publishing references.
            for (path, hash) in candidate.stagedHashes where path.hasPrefix("frames/") {
                guard digest(try Pack.read(root, prefix + candidate.generation + "/" + path,
                    limit: MiniSightAssetCatalog.maxInputBytes)) == hash else { throw Unsupported.version }
            }
            for (index, update) in updates.enumerated() {
                attempted = index + 1 // save may replace bytes and then fail verification.
                try Pack.save(update.next, root: root, path: update.path)
                try fault?(.wrote(index))
            }
            for update in updates {
                guard try Pack.read(root, update.path, limit: Pack.manifestLimit) == update.next else { throw Unsupported.version }
            }
            try fault?(.verified)
        } catch {
            let original = error
            var failures = [String]()
            // Never short-circuit rollback: each attempted file gets its own
            // restore and every old marker is read back, even after a failure.
            for (index, update) in updates.prefix(attempted).enumerated() {
                do {
                    try fault?(.restoring(index))
                    try Pack.save(update.old, root: root, path: update.path)
                } catch { failures.append(update.path + ": " + error.localizedDescription) }
            }
            for update in updates {
                do {
                    guard try Pack.read(root, update.path, limit: Pack.manifestLimit) == update.old else { throw MiniSightAssetCatalog.Failure.verification }
                } catch { failures.append("verify " + update.path + ": " + error.localizedDescription) }
            }
            // Keep the moved generation, including on rollback: a reader may
            // already hold its manifest. Never mutate/delete in-flight frames.
            if !failures.isEmpty { throw ActionUpgradeRollbackFailure(original: original, failures: failures) }
            throw original
        }
        DispatchQueue.main.async { MiniSightAssetCatalog.publishChange() }
    }
    @discardableResult static func upgradeCurrentActionsIfNeeded(operation: MiniSightAssetOperation) throws -> Bool {
        guard let candidate = try prepareCurrentActionUpgrade(operation: operation) else { return false }
        try commitCurrentActionUpgrade(candidate, operation: operation)
        return true
    }

    private static func assemble(_ operation: MiniSightAssetOperation, outfitID: String? = nil, progress: ((Checkpoint) -> Void)? = nil, snapshot: (URL) throws -> Void) throws -> MiniSightAssetCatalog.Item {
        try operation.check()
        let stage = try Pack.temporary()
        defer { try? FileManager.default.removeItem(at: stage) }
        try snapshot(stage)
        progress?(.snapshotted); try operation.check()
        let id = UUID().uuidString
        let release = try releaseProfile(stage)
        let coo = MSWebsiteCooBank.matches(try Pack.read(stage, "website/originals/model.json", limit: Pack.manifestLimit))
        let selectedOutfit: String
        if coo {
            selectedOutfit = try MSWebsiteCooBank.render(stage, id: id, outfitID: outfitID, operation: operation, progress: progress)
        } else {
            selectedOutfit = try render(stage, id, operation, outfitID: outfitID, release: release, progress: progress)
        }
        struct FigureIdentity: Decodable { let id: String; let name: [String: String] }
        let figure = try JSONDecoder().decode(FigureIdentity.self, from: Pack.read(stage, "website/originals/figure.json", limit: Pack.manifestLimit))
        guard token(figure.id) else { throw Unsupported.version }
        let title = [figure.name["zh"], figure.name["en"], Optional(figure.id)].compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }.first { !$0.isEmpty && $0.rangeOfCharacter(from: .controlCharacters) == nil }
        guard let title else { throw Unsupported.version }
        let selection = Selection(schema: 1, figureID: figure.id, outfitID: selectedOutfit,
            sourceModelSHA256: digest(try Pack.read(stage, "website/originals/model.json", limit: Pack.manifestLimit)),
            bodyAdapter: coo ? MSWebsiteCooBank.adapter : (release ? "whale-rigid-actions-v3" : "static-parts-v1"),
            dynamicExpressions: coo || release)
        try Pack.save(JSONEncoder().encode(selection), root: stage, path: "website-selection.json")
        progress?(.beforeCommit); try operation.check()
        return try MiniSightAssetCatalog.commitAction(stage, id: id, title: String(title.prefix(70)) + " · " + selectedOutfit, operation: operation)
    }
    private static func snapshot(_ read: (String, Int) throws -> Data, _ stage: URL, _ op: MiniSightAssetOperation) throws {
        // Fixed allowlists only. Coo source scripts are identity evidence, NEVER executed.
        let manifests = releaseManifests
        let modelBytes = try read("originals/model.json", Pack.manifestLimit)
        if MSWebsiteCooBank.matches(modelBytes) {
            try MSWebsiteCooBank.snapshot(read, stage: stage, operation: op)
            return
        }
        let modelHash = SHA256.hash(data: modelBytes).map { String(format: "%02x", $0) }.joined()
        if modelHash != manifests["originals/model.json"] {
            try snapshotDeclared(read, stage, op, modelBytes)
            return
        }
        var total = 0
        for path in manifests.keys.sorted() + pngPaths {
            try op.check()
            try autoreleasepool {
                let data = try read(path, manifests[path] == nil ? 4194304 : Pack.manifestLimit)
                total += data.count; guard total <= 32 * 1024 * 1024 else { throw Pack.Invalid.limits }
                if let hash = manifests[path] {
                    guard digest(data) == hash else { throw Unsupported.version }
                } else { try validateTexture(data) }
                try Pack.save(data, root: stage, path: "website/" + path)
            }
        }
    }
    // Static, bounded subset of the website format for folder imports. Do not
    // accept a pack with extra palettes we cannot preserve in this adapter.
    private static func snapshotDeclared(_ read: (String, Int) throws -> Data, _ stage: URL, _ op: MiniSightAssetOperation, _ data: Data) throws {
        try Pack.envelope(data)
        let m = try JSONDecoder().decode(Model.self, from: data)
        guard let object = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              Set(object.keys).isSubset(of: ["parts", "outfits", "units", "feat", "pivots", "schemes"]),
              let partObjects = object["parts"] as? [[String: Any]],
              let outfitObjects = object["outfits"] as? [[String: Any]],
              let features = object["feat"] as? [String: Any], Set(features.keys) == ["sprites"] else { throw Unsupported.version }
        var declaredParts = partObjects
        for outfit in outfitObjects {
            guard Set(outfit.keys).isSubset(of: ["id", "parts", "pivots", "deformers"]) else { throw Unsupported.version }
            declaredParts += outfit["parts"] as? [[String: Any]] ?? []
        }
        for part in declaredParts {
            guard Set(part.keys).isSubset(of: ["id", "tex", "src", "blend", "z", "box", "parent"]) else { throw Unsupported.version }
        }
        struct Schema: Decodable { let schemes: [String]? }
        let schema = try JSONDecoder().decode(Schema.self, from: data)
        guard (0.0001...4096).contains(m.units.S), abs(m.units.X0) <= 4096, abs(m.units.FEET) <= 4096, (schema.schemes ?? []).isEmpty, (1...4).contains(m.outfits.count), (1...128).contains(m.parts.count), Set(m.outfits.map { $0.id }).count == m.outfits.count else { throw Unsupported.version }
        // No guessed anatomy, facial selection, mesh or spring behaviour for
        // unknown figures. This subset promises only their declared static parts.
        guard m.feat.sprites.isEmpty else { throw Unsupported.version }
        for pivot in (m.pivots ?? [:]).values {
            guard pivot.count == 2, pivot.allSatisfy({ $0.isFinite && abs($0) <= 4096 }) else { throw Unsupported.version }
        }
        var paths = Set<String>()
        for outfit in m.outfits {
            guard outfitToken(outfit.id), (1...128).contains((outfit.parts ?? m.parts).count),
                  (outfit.deformers ?? [:]).isEmpty else { throw Unsupported.version }
            for pivot in (outfit.pivots ?? [:]).values {
                guard pivot.count == 2, pivot.allSatisfy({ $0.isFinite && abs($0) <= 4096 }) else { throw Unsupported.version }
            }
            for parts in [m.parts, outfit.parts ?? []] {
                guard Set(parts.map { $0.id }).count == parts.count else { throw Unsupported.version }
                for p in parts {
                    guard token(p.id), token(p.tex), p.z.isFinite, abs(p.z) <= 4096,
                          p.blend == nil || p.blend == "normal" || p.blend == "multiply",
                          p.box.count == 4, p.box.allSatisfy({ $0.isFinite && abs($0) <= 4096 }),
                          p.box[2] > 0, p.box[3] > 0 else { throw Unsupported.version }
                    let s = p.src ?? "tex/\(p.tex).png"
                    guard s.hasSuffix(".png"), s.dropLast(4).components(separatedBy: "/").allSatisfy({ token($0) }) else { throw Unsupported.version }
                    paths.insert(s)
                }
            }
        }
        guard Set(paths.map { $0.lowercased() }).count == paths.count, paths.count <= 384 else { throw Unsupported.version }
        var total = data.count
        for path in ["originals/figure.json", "live/model.json"] + paths.sorted().map({ "originals/" + $0 }) {
            try op.check()
            try autoreleasepool {
                let png = path.hasSuffix(".png")
                let b = try read(path, png ? 4194304 : Pack.manifestLimit)
                total += b.count; guard total <= 32 * 1024 * 1024 else { throw Pack.Invalid.limits }
                if !png { try Pack.envelope(b); guard try JSONSerialization.jsonObject(with: b) is [String: Any] else { throw Unsupported.version } }
                if png { try validateTexture(b) }
                try Pack.save(b, root: stage, path: "website/" + path)
            }
        }
        try Pack.save(data, root: stage, path: "website/originals/model.json")
    }
    private static func validateTexture(_ data: Data) throws {
        let source = try Pack.source(data)
        guard CGImageSourceGetType(source) as String? == "public.png", CGImageSourceGetCount(source) == 1 else { throw Pack.Invalid.image }
        _ = try Pack.dimensions(source, index: 0)
        let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any]
        guard ((properties?[kCGImagePropertyOrientation] as? NSNumber)?.intValue ?? 1) == 1 else { throw Pack.Invalid.image }
    }
    private static var pngPaths: [String] {
        let tex = "ahoge arm_far arm_far_end_front arm_near bangs bow brows crew_hair_back crew_ponytail crew_sidelocks crew_skirt crew_skirt_sit eye_creases face fin_far fin_near hair_back hair_back_curl hair_front_left hair_front_right headdress leg_back leg_front sidelocks skirt skirt_shadow skirt_sit tail torso_up waist_bow_front waist_bow_sit_front"
        let feat = "dizzy_eyeL dizzy_eyeR dizzy_mouth drag_eyeL drag_eyeR drag_mouth eyeL_ball eyeL_hl eyeL_iris eyeL_lash eyeR_ball eyeR_hl eyeR_iris eyeR_lash happy_eyeL happy_eyeR happy_mouth love_eyeL love_eyeR love_mouth neutral_mouth sleep_eyeL sleep_eyeR sleep_mouth surprised_eyeL surprised_eyeR surprised_mouth"
        var dirs = ["tex":tex,"feat":feat,"outfits/cape":"arm_far arm_far_end_front arm_near cloak cloak_shoulder_cover hood_back hood_fin_far hood_fin_near hood_front hood_lining hood_tie_far hood_tie_near leg_back leg_front scarf_neck scarf_tail_back scarf_tail_front skirt skirt_sit spout", "outfits/crew":"arm_far arm_near bow_near headset leg_back leg_front pony_bow skirt_shadow torso_up visor", "outfits/jk-sailor":"arm_far arm_far_end_front arm_near leg_back leg_front skirt skirt_shadow skirt_sit torso_up", "props":"toy-ball", "thumbs":"cape chatgpt claude crew deepseek gemini harness kimi maid minimax qwen"]
        for s in ["chatgpt","claude","gemini","harness","kimi","minimax","qwen"] {
            dirs["schemes/\(s)/tex"] = tex.replacingOccurrences(of: " skirt_shadow ", with: " ")
            dirs["schemes/\(s)/feat"] = feat.replacingOccurrences(of: "eyeL_hl ", with: "").replacingOccurrences(of: "eyeR_hl ", with: "")
        }
        return dirs.flatMap { dir, names in names.split(separator: " ").map { "originals/\(dir)/\($0).png" } }.sorted()
    }
    // This is a finite, authenticated whale adapter, not a general rig guesser.
    struct ActionCapability: Codable {
        let clipID, action, role: String
        let frameCount: Int
        let duration: Double
        let faces, joints: [String]
        let loops: Bool
    }
    struct Capabilities: Codable {
        let schema: Int
        let adapter, outfitID: String
        let dynamicExpressions: Bool
        let actions: [ActionCapability]
        let limitations: [String]
    }
    static func capabilities(in item: MiniSightAssetCatalog.Item) throws -> Capabilities {
        let prefix = try retainedWebsitePrefix(item)
        return try JSONDecoder().decode(Capabilities.self, from: Pack.read(MiniSightPetFile.directory,
            String(prefix.dropLast("website/".count)) + "website-capabilities.json", limit: Pack.manifestLimit))
    }
    private struct InteractionAction: Sendable {
        let name, role: String
        let frames: Int
        let fps: Double
        let category: String?
    }
    private static let interactionActions: [InteractionAction] = [
        .init(name: "dragged", role: "drag", frames: 16, fps: 12, category: nil),
        .init(name: "fall", role: "flight", frames: 16, fps: 12, category: nil),
        .init(name: "land", role: "land", frames: 24, fps: 12, category: nil),
        .init(name: "tap", role: "tap", frames: 16, fps: 12, category: "social"),
        .init(name: "sleep", role: "sleep", frames: 24, fps: 8, category: nil),
        .init(name: "wake", role: "wake", frames: 24, fps: 12, category: nil),
        .init(name: "idleAlt", role: "idleAlt", frames: 24, fps: 12, category: "micro"),
        .init(name: "music", role: "music", frames: 24, fps: 12, category: nil),
        .init(name: "lookAround", role: "idleAlt", frames: 32, fps: 12, category: "micro"),
        .init(name: "stretch", role: "idleAlt", frames: 32, fps: 12, category: "micro"),
        .init(name: "groom", role: "idleAlt", frames: 32, fps: 12, category: "micro"),
        .init(name: "bow", role: "idleAlt", frames: 32, fps: 12, category: "social"),
        .init(name: "tailPeek", role: "idleAlt", frames: 32, fps: 12, category: "play"),
        .init(name: "footPlay", role: "idleAlt", frames: 32, fps: 12, category: "play"),
        .init(name: "musicConduct", role: "music", frames: 32, fps: 12, category: nil),
        .init(name: "musicStep", role: "music", frames: 32, fps: 12, category: nil),
        .init(name: "musicArms", role: "music", frames: 32, fps: 12, category: nil)
    ]
    // Also used by the diagnostic/native test seam. Only fixed action names reach here.
    static func expressionFace(_ action: String, _ frame: Int, _ count: Int) -> String {
        let t = CGFloat(frame) / CGFloat(max(1, count - 1))
        switch action {
        case "dragged": return "drag"
        case "fall": return "surprised"
        case "land": return t < 0.50 ? "dizzy" : (t < 0.80 ? "neutral" : "happy")
        case "tap": return t < 0.18 ? "surprised" : (t < 0.82 ? "love" : "happy")
        case "sleep": return "sleep"
        case "wake": return t < 0.20 ? "sleep" : (t < 0.50 ? "surprised" : (t < 0.80 ? "neutral" : "happy"))
        case "idleAlt": return t > 0.42 && t < 0.54 ? "sleep" : "neutral"
        case "music": return t < 0.25 || t > 0.75 ? "neutral" : "happy"
        case "lookAround": return t > 0.45 && t < 0.58 ? "surprised" : "neutral"
        case "stretch": return t > 0.28 && t < 0.65 ? "sleep" : "happy"
        case "groom": return t > 0.40 && t < 0.51 ? "sleep" : "neutral"
        case "bow": return t > 0.30 && t < 0.63 ? "sleep" : "happy"
        case "tailPeek": return t > 0.30 && t < 0.70 ? "surprised" : "happy"
        case "footPlay": return t > 0.30 && t < 0.75 ? "happy" : "neutral"
        case "musicConduct": return t < 0.18 || t > 0.82 ? "neutral" : "happy"
        case "musicStep": return t > 0.40 && t < 0.52 ? "love" : "happy"
        case "musicArms": return t > 0.20 && t < 0.70 ? "happy" : "neutral"
        default: return "legacyHappy"
        }
    }
    // Local rotations, no root translation/whole-image shake. The original five
    // actions remain byte-for-byte in pose() below. Loops use frame/count; one-shots
    // use frame/(count-1) so their final body pose is neutral.
    private static func interactionPose(_ action: String, _ frame: Int, _ count: Int) -> Pose {
        let t = CGFloat(frame) / CGFloat(max(1, count - 1))
        let s = sin(2 * CGFloat.pi * CGFloat(frame) / CGFloat(count))
        var p = Pose()
        switch action {
        case "dragged":
            p.angles = ["waist": 3*s, "neck": -4*s, "armNear": 18+5*s, "armFar": -16-4*s,
                        "legFront": 8+5*s, "legBack": -6-4*s, "tail": 9*s, "finNear": 4*s, "finFar": -3*s]
        case "fall":
            p.angles = ["waist": -3+2*s, "neck": 4-2*s, "armNear": 30+4*s, "armFar": -28-4*s,
                        "legFront": 12+3*s, "legBack": -10-3*s, "tail": -8+3*s, "ahoge": -8+3*s]
        case "land":
            let settle = (1-t)*(1-t)
            let bounce = sin(3 * CGFloat.pi*t)*(1-t)
            p.angles = ["waist": 10*settle+2*bounce, "neck": -8*settle-3*bounce,
                        "armNear": 18*settle, "armFar": -15*settle, "legFront": 12*settle,
                        "legBack": -10*settle, "skirt": -4*settle, "tail": 6*bounce, "ahoge": 5*bounce]
        case "tap":
            let envelope = sin(CGFloat.pi*t)
            p.angles = ["waist": -3*envelope, "neck": 5*envelope, "armNear": 32*envelope,
                        "armFar": -18*envelope, "tail": 8*envelope, "finNear": 5*envelope, "finFar": -4*envelope]
        case "sleep":
            p.angles = ["waist": -2+0.5*s, "neck": 6+1.5*s, "armNear": -4+0.4*s,
                        "armFar": 3-0.4*s, "tail": -5+s, "finNear": -4+0.6*s, "finFar": 3-0.6*s, "ahoge": 8+s]
        case "wake":
            let rest = 1-t
            let stretch = sin(CGFloat.pi*t)
            p.angles = ["waist": -2*rest-3*stretch, "neck": 6*rest-4*stretch,
                        "armNear": -4*rest+38*stretch, "armFar": 3*rest-32*stretch,
                        "tail": -5*rest+5*stretch, "finNear": -4*rest+5*stretch,
                        "finFar": 3*rest-4*stretch, "ahoge": 8*rest-3*stretch]
        case "idleAlt":
            let envelope = sin(CGFloat.pi*t)
            p.angles = ["waist": 2*s*envelope, "neck": -6*s*envelope, "armNear": 8*envelope,
                        "armFar": -5*envelope, "tail": 5*s*envelope, "finNear": 3*envelope, "finFar": -2*envelope]
        case "music":
            let beat = sin(4 * CGFloat.pi * CGFloat(frame) / CGFloat(count))
            p.angles = ["waist": 4*s, "neck": -5*s+2*beat, "armNear": 16+10*s,
                        "armFar": -14+9*s, "legFront": 4*beat, "legBack": -4*beat,
                        "skirt": 2*s, "tail": 8*s, "finNear": 4*beat, "finFar": -3*beat, "ahoge": 3*beat]
        case "lookAround":
            let e = sin(CGFloat.pi*t)
            let turn = sin(2*CGFloat.pi*t)*e
            p.angles = ["neck": -12*turn, "waist": 3*turn, "armNear": 4*e,
                        "armFar": -3*e, "tail": -7*turn, "finNear": 4*turn]
        case "stretch":
            let e = sin(CGFloat.pi*t)
            let reach = e*e
            p.angles = ["waist": -5*e, "neck": -7*e, "armNear": 46*reach,
                        "armFar": -43*reach, "tail": 8*e, "finNear": 7*e,
                        "finFar": -7*e, "skirt": -2*e, "ahoge": -5*e]
        case "groom":
            let e = sin(CGFloat.pi*t)
            let brush = sin(6*CGFloat.pi*t)*e
            p.angles = ["neck": 8*e, "waist": -2*e, "armNear": 44*e+6*brush,
                        "armFar": -6*e, "finNear": -4*e, "tail": 3*brush]
        case "bow":
            let e = sin(CGFloat.pi*t)
            let hold = e*e
            p.angles = ["waist": 13*hold, "neck": -5*hold, "armNear": -13*hold,
                        "armFar": 11*hold, "skirt": -5*hold, "tail": -8*hold,
                        "ahoge": 7*hold, "legFront": 2*hold, "legBack": -2*hold]
        case "tailPeek":
            let e = sin(CGFloat.pi*t)
            let flick = sin(4*CGFloat.pi*t)*e
            p.angles = ["neck": -11*e, "waist": 5*e, "armNear": 17*e,
                        "armFar": -8*e, "tail": 17*e+7*flick, "finNear": 6*flick,
                        "finFar": -4*flick, "skirt": 3*e]
        case "footPlay":
            let e = sin(CGFloat.pi*t)
            let step = sin(4*CGFloat.pi*t)*e
            p.angles = ["waist": 3*step, "neck": -4*step, "armNear": 11*e-5*step,
                        "armFar": -9*e-5*step, "legFront": 11*step,
                        "legBack": -8*step, "skirt": -3*step, "tail": 6*step]
        // These are authored cyclic poses, not beat generators. Runtime advances
        // their frames only from admitted audio sample timestamps.
        case "musicConduct":
            let accent = sin(4*CGFloat.pi*CGFloat(frame)/CGFloat(count))
            p.angles = ["waist": 3*s, "neck": -4*s, "armNear": 24+20*s,
                        "armFar": -24+16*accent, "finNear": 7*accent,
                        "finFar": -7*s, "tail": 10*s, "ahoge": 4*accent]
        case "musicStep":
            let lift = sin(4*CGFloat.pi*CGFloat(frame)/CGFloat(count))
            p.angles = ["waist": 6*s, "neck": -7*s, "armNear": 13-9*s,
                        "armFar": -13-9*s, "legFront": 14*s,
                        "legBack": -14*s, "skirt": -5*s, "tail": 11*s,
                        "finNear": 5*lift, "finFar": -5*lift]
        case "musicArms":
            let sweep = sin(2*CGFloat.pi*CGFloat(frame)/CGFloat(count)+CGFloat.pi/2)
            p.angles = ["waist": -4*s, "neck": 5*s, "armNear": 32+16*s,
                        "armFar": -32-16*s, "finNear": 7*sweep, "finFar": -7*sweep,
                        "tail": 12*sweep, "skirt": 3*s, "legFront": 4*s,
                        "legBack": -4*s, "ahoge": 4*sweep]
        default: break
        }
        // Mesh-only hairSway/bangsSway/tailBend inherit their declared parents;
        // do not invent rotational pivots for their original warp rectangles.
        return p
    }
    static func expressionAngles(_ action: String, _ frame: Int, _ count: Int) -> [String: CGFloat] {
        interactionPose(action, frame, count).angles
    }
    private static func texture(_ stage: URL, _ path: String, _ op: MiniSightAssetOperation,
                                _ images: inout [String: UIImage], _ pixels: inout Int) throws -> UIImage {
        try op.check()
        if let image = images[path] { return image }
        let source = try Pack.source(Pack.read(stage, "website/originals/" + path, limit: 4194304))
        let (w, h) = try Pack.dimensions(source, index: 0)
        pixels += w * h
        guard pixels <= 64_000_000, let cg = CGImageSourceCreateImageAtIndex(source, 0, nil) else { throw Pack.Invalid.image }
        let image = UIImage(cgImage: cg); images[path] = image
        return image
    }
    private static func featurePart(_ key: String, _ box: [CGFloat], _ units: Units, dy: CGFloat = 0) throws -> Part {
        guard box.count == 4, box.allSatisfy({ $0.isFinite && abs($0) <= 4096 }) else { throw Unsupported.version }
        let b = [128 + (box[0]-units.X0)*units.S, 256 + (box[1]+dy-units.FEET)*units.S,
                 (box[2]-box[0])*units.S, (box[3]-box[1])*units.S]
        guard b.allSatisfy({ $0.isFinite && abs($0) <= 4096 }), b[2] > 0, b[3] > 0 else { throw Unsupported.version }
        return Part(id: key, tex: key, src: "feat/\(key).png", blend: nil, z: 9, box: b, parent: "headFeat")
    }
    private static func faceBank(_ model: Model, _ stage: URL, _ op: MiniSightAssetOperation,
                                 _ images: inout [String: UIImage], _ pixels: inout Int) throws -> [String: [Part]] {
        var bank = [String: [Part]]()
        for face in ["happy", "sleep", "drag", "love", "dizzy", "surprised", "legacyHappy"] {
            let prefix = face == "legacyHappy" ? "happy" : face
            bank[face] = try ["eyeL", "eyeR", "mouth"].map { component in
                let key = prefix + "_" + component
                guard let box = model.feat.sprites[key] else { throw Unsupported.version }
                // Master sprite mouth baseline offsets from whale/figure.js. Keep
                // legacyHappy untouched so all old five action pixels are unchanged.
                let dy: CGFloat = face == "legacyHappy" ? 0 : (["happy_mouth": 9, "drag_mouth": 16, "sleep_mouth": 4][key] ?? 0)
                return try featurePart(key, box, model.units, dy: dy)
            }
        }
        guard let mouth = model.feat.sprites["neutral_mouth"], let eyes = model.feat.eyes else { throw Unsupported.version }
        var neutral = [try featurePart("neutral_mouth", mouth, model.units)]
        // Resting neutral eyes are composited only from the original ball/iris/
        // highlight/lash PNGs. Source-atop and the original lid polynomial clip
        // keep the iris beneath its lid. No replacement drawn eyes or JS execution.
        for key in ["eyeL", "eyeR"] {
            try op.check()
            guard let eye = eyes[key], eye.lidFit.count == 3,
                  eye.lidFit.allSatisfy({ $0.isFinite }) else { throw Unsupported.version }
            let boxes = [eye.ball, eye.iris, eye.hl, eye.lash]
            for b in boxes {
                guard b.count == 4, b.allSatisfy({ $0.isFinite && abs($0) <= 4096 }),
                      b[2] > b[0], b[3] > b[1] else { throw Unsupported.version }
            }
            let box = [boxes.map { $0[0] }.min()!, boxes.map { $0[1] }.min()!,
                       boxes.map { $0[2] }.max()!, boxes.map { $0[3] }.max()!]
            var pieces = [UIImage]()
            for component in ["ball", "iris", "hl", "lash"] {
                pieces.append(try texture(stage, "feat/\(key)_\(component).png", op, &images, &pixels))
            }
            let synthetic = "neutral_" + key
            let part = try featurePart(synthetic, box, model.units)
            try autoreleasepool {
                let size = CGSize(width: box[2]-box[0], height: box[3]-box[1])
                pixels += Int(size.width.rounded(.up)) * Int(size.height.rounded(.up))
                guard pixels <= 64_000_000 else { throw Pack.Invalid.limits }
                UIGraphicsBeginImageContextWithOptions(size, false, 1)
                defer { UIGraphicsEndImageContext() }
                guard let ctx = UIGraphicsGetCurrentContext() else { throw Pack.Invalid.image }
                ctx.translateBy(x: -box[0], y: -box[1])
                for i in 0..<3 {
                    let b = boxes[i]
                    pieces[i].draw(in: CGRect(x: b[0], y: b[1], width: b[2]-b[0], height: b[3]-b[1]),
                                   blendMode: i == 0 ? .normal : .sourceAtop, alpha: 1)
                }
                ctx.saveGState(); ctx.setBlendMode(.clear)
                ctx.beginPath(); ctx.move(to: CGPoint(x: box[0], y: box[1]-1))
                for x in stride(from: box[0], through: box[2], by: CGFloat(1)) {
                    let bx = min(eye.ball[2], max(eye.ball[0], x))
                    let y = eye.lidFit[0]*bx*bx + eye.lidFit[1]*bx + eye.lidFit[2] - 1
                    ctx.addLine(to: CGPoint(x: x, y: y))
                }
                ctx.addLine(to: CGPoint(x: box[2], y: box[1]-1)); ctx.closePath(); ctx.fillPath(); ctx.restoreGState()
                let b = eye.lash
                pieces[3].draw(in: CGRect(x: b[0], y: b[1], width: b[2]-b[0], height: b[3]-b[1]))
                guard let image = UIGraphicsGetImageFromCurrentImageContext() else { throw Pack.Invalid.image }
                images["feat/\(synthetic).png"] = image
            }
            neutral.append(part)
        }
        bank["neutral"] = neutral
        for face in bank.keys.sorted() {
            for layer in bank[face] ?? [] {
                _ = try texture(stage, layer.src!, op, &images, &pixels)
            }
        }
        return bank
    }
    // Bounded rigid-part adaptation, not the website's spring/mesh runtime.
    // Pivots are already in 256-unit rest space. Never derive a joint from a PNG box.
    private static let parents = [
        "waist": "body", "armNear": "waist", "armFar": "waist",
        "legFront": "body", "legBack": "body", "skirt": "body",
        "tail": "body", "tailBend": "tail", "neck": "waist",
        "headBack": "neck", "headMid": "neck", "headFeat": "neck", "headFront": "neck",
        "hairSway": "headBack", "bangsSway": "headFront",
        "finNear": "headMid", "finFar": "headBack", "ahoge": "headFront"
    ]
    private static let joints = ["body", "waist", "neck", "armNear", "armFar", "legBack", "legFront", "tail", "finNear", "finFar", "ahoge"]
    private struct Pose {
        var angles: [String: CGFloat] = [:]
        var dy: CGFloat = 0
    }
    private static func pose(_ action: String, _ frame: Int, _ count: Int) -> Pose {
        let t = CGFloat(frame) / CGFloat(max(1, count - 1))
        let s = sin(2 * CGFloat.pi * CGFloat(frame) / CGFloat(count))
        var p = Pose()
        switch action {
        case "walkLeft", "walkRight":
            p.dy = -2 * abs(s)
            p.angles = ["legFront": 18*s, "legBack": -18*s,
                        "armNear": -9*s, "armFar": 9*s, "skirt": 3*s,
                        "neck": -2*s, "tail": 6*s]
        case "jump":
            // Both ends are neutral. Hip/shoulder counter-rotation is visible even
            // after removing the root's flight translation.
            let lift = sin(CGFloat.pi * t), bend = sin(2 * CGFloat.pi * t)
            p.dy = -24 * lift
            p.angles = ["waist": 4*bend, "neck": -4*bend, "skirt": -5*bend,
                        "armNear": 30*lift, "armFar": -25*lift,
                        "legFront": 12*bend, "legBack": -12*bend, "tail": 10*lift]
        case "wave":
            let envelope = min(1, min(t / 0.2, (1-t) / 0.2))
            p.angles = ["armNear": envelope * (100 + 13*sin(6 * CGFloat.pi*t)),
                        "neck": 4*envelope, "tail": 4*envelope]
        default: break
        }
        return p
    }
    private static func rig(_ model: Model, _ outfit: Outfit, _ layers: [Part]) throws -> (pivots: [String: [CGFloat]], parents: [String: String], animated: Bool) {
        let pv = (model.pivots ?? [:]).merging(outfit.pivots ?? [:]) { _, new in new }
        var hierarchy = parents
        for (key, swing) in outfit.deformers ?? [:] {
            guard key != "body", hierarchy[key] == nil else { throw Unsupported.version }
            hierarchy[key] = swing.parent
        }
        for value in pv.values {
            guard value.count == 2, value.allSatisfy({ $0.isFinite && abs($0) <= 4096 }) else { throw Unsupported.version }
        }
        for swing in (outfit.deformers ?? [:]).values {
            guard swing.pivot.count == 2, swing.pivot.allSatisfy({ $0.isFinite && abs($0) <= 4096 }),
                  (swing.gain ?? 1).isFinite else { throw Unsupported.version }
        }
        // Reject cycles, unknown parents and unbounded chains, including unused nodes.
        guard hierarchy.count <= 64 else { throw Unsupported.version }
        for key in hierarchy.keys {
            var node = key, seen = Set<String>()
            while node != "body" {
                guard seen.insert(node).inserted, seen.count <= 32, let next = hierarchy[node] else { throw Unsupported.version }
                node = next
            }
        }
        let complete = joints.allSatisfy { pv[$0] != nil } && layers.allSatisfy {
            guard let p = $0.parent else { return false }
            return p == "body" || hierarchy[p] != nil
        }
        return (pv, hierarchy, complete)
    }
    private static func render(_ stage: URL, _ id: String, _ op: MiniSightAssetOperation, outfitID: String? = nil, release: Bool, progress: ((Checkpoint) -> Void)?) throws -> String {
        let model = try JSONDecoder().decode(Model.self, from: Pack.read(stage, "website/originals/model.json", limit: Pack.manifestLimit))
        // One immutable action pack is one outfit. Pooling every outfit under
        // the same roles lets the runtime randomly change clothes on each action.
        // All original outfit resources remain in website/ for later selection.
        guard !model.outfits.isEmpty, model.outfits.count <= 32,
              Set(model.outfits.map { $0.id }).count == model.outfits.count,
              let selected = outfitID ?? model.outfits.first?.id,
              model.outfits.contains(where: { $0.id == selected }) else { throw Unsupported.version }
        let tile: CGFloat = 280
        var decodedPixels = 0, encodedBytes = 0
        var clips: [Pack.Clip] = []
        var actionCapabilities: [ActionCapability] = []
        for (outfitIndex, outfit) in model.outfits.enumerated() where outfit.id == selected {
            guard outfitToken(outfit.id) else { throw Unsupported.version }
            let layers = (outfit.parts ?? model.parts).filter { !release || !$0.id.contains("_sit") }
            let skeleton: (pivots: [String: [CGFloat]], parents: [String: String], animated: Bool)
            if release { skeleton = try rig(model, outfit, layers) }
            else { skeleton = ([:], [:], false) }
            guard !release || skeleton.animated else { throw Unsupported.version }
            // Decode once per outfit, including the finite original face bank.
            var images = [String: UIImage]()
            let faces = release ? try faceBank(model, stage, op, &images, &decodedPixels) : [:]
            for layer in layers {
                try autoreleasepool {
                    _ = try texture(stage, layer.src ?? "tex/\(layer.tex).png", op, &images, &decodedPixels)
                }
            }
            // Preserve all five old clips. The additional tap is a second social
            // choice, not a replacement for the already shipped wave.
            let actions = skeleton.animated ? ["idle", "walkLeft", "walkRight", "jump", "wave"] + interactionActions.map(\.name) : ["idle"]
            for action in actions {
                let interaction = skeleton.animated ? interactionActions.first { $0.name == action } : nil
                let count = interaction?.frames ?? (action == "idle" ? 1 : (action.hasPrefix("walk") ? 12 : 16))
                let fps = interaction?.fps ?? (action == "idle" ? 1 : 12)
                let role = interaction?.role ?? (action == "wave" ? "tap" : action)
                var frames: [Pack.Frame] = []
                var usedFaces = Set<String>(), usedJoints = Set<String>()
                for frame in 0..<count {
                    try op.check()
                    let file = "frames/\(outfitIndex)-\(action)-\(frame).png"
                    try autoreleasepool {
                        UIGraphicsBeginImageContextWithOptions(CGSize(width: tile, height: tile), false, 1)
                        defer { UIGraphicsEndImageContext() }
                        guard let ctx = UIGraphicsGetCurrentContext() else { throw Pack.Invalid.image }
                        var p = interaction == nil ? pose(action, frame, count) : interactionPose(action, frame, count)
                        if interaction != nil {
                            for (joint, swing) in outfit.deformers ?? [:] {
                                let driver = swing.parent.hasPrefix("head") ? "neck" : "waist"
                                p.angles[joint] = -0.35 * (swing.gain ?? 1) * (p.angles[driver] ?? 0)
                            }
                        }
                        let face = skeleton.animated ? expressionFace(action, frame, count) : nil
                        if let face { usedFaces.insert(face == "legacyHappy" ? "happy" : face) }
                        usedJoints.formUnion(p.angles.keys)
                        // Stable z ordering; selected face sprites replace, never overlay,
                        // the previous face. Clothing, face and limbs share one rest chain.
                        let frameLayers = layers + (face.flatMap { faces[$0] } ?? [])
                        let ordered = frameLayers.enumerated().sorted { ($0.element.z, $0.offset) < ($1.element.z, $1.offset) }.map { $0.element }
                        ctx.translateBy(x: 12, y: 8 + p.dy)
                        if action == "walkLeft" { ctx.translateBy(x: 256, y: 0); ctx.scaleBy(x: -1, y: 1) }
                        for layer in ordered {
                            try op.check()
                            ctx.saveGState()
                            // Parent-space rotations apply after child-space rotations.
                            // The same rest-space chain drives a limb and its clothing.
                            var chain: [String] = []
                            var node = layer.id == "torso_up" ? "waist" : (layer.parent ?? "body")
                            if skeleton.animated {
                                while true {
                                    chain.append(node)
                                    guard let parent = skeleton.parents[node] else { break }
                                    node = parent
                                }
                                for joint in chain.reversed() {
                                    let angle = p.angles[joint] ?? 0
                                    let pivot = skeleton.pivots[joint] ?? outfit.deformers?[joint]?.pivot ?? skeleton.pivots["waist"] ?? [128, 188.93]
                                    ctx.translateBy(x: pivot[0], y: pivot[1])
                                    ctx.rotate(by: angle * .pi / 180)
                                    ctx.translateBy(x: -pivot[0], y: -pivot[1])
                                }
                            }
                            let b = layer.box, path = layer.src ?? "tex/\(layer.tex).png"
                            images[path]?.draw(in: CGRect(x: b[0], y: b[1], width: b[2], height: b[3]), blendMode: layer.blend == "multiply" ? .multiply : .normal, alpha: 1)
                            ctx.restoreGState()
                        }
                        guard let png = UIGraphicsGetImageFromCurrentImageContext()?.pngData() else { throw Pack.Invalid.image }
                        encodedBytes += png.count
                        guard encodedBytes <= 64 * 1024 * 1024 else { throw Pack.Invalid.limits }
                        try Pack.save(png, root: stage, path: file)
                    }
                    progress?(.frameWritten); try op.check()
                    frames.append(.init(file: file, index: 0, duration: 1.0/fps, rect: nil))
                }
                let clipID = action == "idle" ? outfit.id : "\(outfit.id)-\(action)"
                clips.append(Pack.Clip(id: clipID, role: role, frames: frames,
                    category: interaction?.category ?? (action == "wave" ? "social" : nil)))
                actionCapabilities.append(ActionCapability(clipID: clipID, action: action, role: role,
                    frameCount: count, duration: Double(count)/fps, faces: usedFaces.sorted(), joints: usedJoints.sorted(),
                    loops: ["idle", "walkLeft", "walkRight", "drag", "flight", "sleep", "music"].contains(role)))
            }
        }
        let manifest = Pack.Manifest(schema: 1, id: id, clips: clips)
        try Pack.structure(manifest)
        try Pack.save(JSONEncoder().encode(manifest), root: stage, path: "actions.json")
        let capabilities = Capabilities(schema: 1,
            adapter: release ? "whale-rigid-actions-v3" : "static-parts-v1", outfitID: selected,
            dynamicExpressions: release, actions: actionCapabilities,
            limitations: release ? ["Authenticated original four outfits only; original PNG faces, bounded rigid-part poses.",
                "No website mesh/spring simulation, procedural brow/gaze, sitting mesh or alternate palettes.",
                "Music art is selected and clocked by existing runtime measured-rhythm gates; this importer does not detect audio beats.",
                "wave and tap share the tap role and are runtime alternatives; not a forced sequence."] :
                ["Unknown figure: declared static parts/idle only; no inferred bones, interactive expressions or music action."])
        try Pack.save(JSONEncoder().encode(capabilities), root: stage, path: "website-capabilities.json")
        return selected
    }
}
