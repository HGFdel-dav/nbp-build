import Foundation
import XCTest
@testable import Minis

/// Disposable simulator only. The upgrade test activates only its own temporary
/// imported character and restores the prior simulator selection in defer.
/// Never run against a user's installed App container.
final class MSWebsiteOutfitTests: XCTestCase {
    func testOutfitsRemainSeparateAndCancelDoesNotCommit() throws {
        let url = try XCTUnwrap(Bundle(for: Self.self).url(forResource: "pet-release", withExtension: "zip"))
        let before = try MiniSightAssetCatalog.snapshot().currentID
        var created: [MiniSightAssetCatalog.Item] = []
        defer { for item in created { try? MiniSightAssetCatalog.delete(item) } }
        let initial = try MSWebsiteModel.importZip(Data(contentsOf: url), operation: MiniSightAssetOperation())
        created.append(initial)
        let choices = try MSWebsiteModel.outfits(in: initial)
        XCTAssertEqual(choices.map(\.id), ["maid", "cape", "crew", "sailor"])
        var ids = Set<String>()
        for choice in choices {
            let item = try MSWebsiteModel.importOutfit(initial, outfitID: choice.id, operation: MiniSightAssetOperation())
            created.append(item)
            let id = try XCTUnwrap(item.metadata?.id)
            XCTAssertTrue(ids.insert(id).inserted)
            XCTAssertTrue(item.title.hasSuffix(" · " + choice.id))
            let selection = try MSWebsiteModel.selection(in: item)
            XCTAssertEqual(selection.outfitID, choice.id)
            XCTAssertEqual(selection.figureID, "whale")
            XCTAssertEqual(selection.bodyAdapter, "whale-rigid-actions-v3")
            XCTAssertTrue(selection.dynamicExpressions)
            let root = MiniSightPetFile.directory.appendingPathComponent("actionpacks/" + id)
            let manifest = try MiniSightActionImport.validate(root, operation: MiniSightAssetOperation())
            XCTAssertTrue(manifest.clips.allSatisfy { $0.id == choice.id || $0.id.hasPrefix(choice.id + "-") })
            XCTAssertTrue(manifest.clips.contains { $0.role == "idle" })
            XCTAssertTrue(manifest.clips.contains { $0.role == "walkLeft" })
            XCTAssertTrue(manifest.clips.contains { $0.role == "walkRight" })
            XCTAssertTrue(manifest.clips.contains { $0.role == "jump" })
            let caps = try MSWebsiteModel.capabilities(in: item)
            XCTAssertEqual(caps.outfitID, choice.id)
            XCTAssertTrue(caps.dynamicExpressions)
            XCTAssertEqual(caps.actions.count, 22)
            XCTAssertEqual(Set(caps.actions.map(\.role)), Set(["idle", "walkLeft", "walkRight", "jump", "tap", "drag", "flight", "land", "sleep", "wake", "idleAlt", "music"]))
            let daily = caps.actions.filter { $0.role == "idleAlt" }
            let music = caps.actions.filter { $0.role == "music" }
            XCTAssertEqual(daily.count, 7)
            XCTAssertEqual(music.count, 4)
            XCTAssertTrue(Set(daily.map(\.clipID)).isDisjoint(with: Set(music.map(\.clipID))))
            let newNames = ["lookAround", "stretch", "groom", "bow", "tailPeek", "footPlay",
                            "musicConduct", "musicStep", "musicArms"]
            var fingerprints = Set<Data>()
            for name in newNames {
                let action = try XCTUnwrap(caps.actions.first { $0.action == name })
                XCTAssertEqual(action.frameCount, 32)
                let clip = try XCTUnwrap(manifest.clips.first { $0.id == action.clipID })
                let first = try MiniSightActionImport.read(root, clip.frames[0].file, limit: 4 << 20)
                let middle = try MiniSightActionImport.read(root, clip.frames[8].file, limit: 4 << 20)
                XCTAssertNotEqual(first, middle, name)
                XCTAssertTrue(fingerprints.insert(middle).inserted, name)
            }
            for action in caps.actions {
                let clip = try XCTUnwrap(manifest.clips.first { $0.id == action.clipID })
                XCTAssertEqual(clip.frames.count, action.frameCount)
                XCTAssertEqual(clip.role, action.role)
                XCTAssertEqual(clip.frames.reduce(0) { $0 + $1.duration }, action.duration, accuracy: 0.000001)
            }
            for role in ["drag", "flight", "land", "sleep", "wake", "idleAlt", "music"] {
                let clip = try XCTUnwrap(manifest.clips.first { $0.role == role })
                let first = try MiniSightActionImport.read(root, clip.frames[0].file, limit: 4 << 20)
                let middle = try MiniSightActionImport.read(root, clip.frames[clip.frames.count / 3].file, limit: 4 << 20)
                XCTAssertNotEqual(first, middle, role)
            }
            XCTAssertEqual(try MSWebsiteModel.outfits(in: item).map(\.id), choices.map(\.id))
            XCTAssertEqual(try MiniSightAssetCatalog.snapshot().currentID, before)
        }
        let snapshot = Set(try MiniSightAssetCatalog.snapshot().items.map(\.id))
        XCTAssertThrowsError(try MSWebsiteModel.importOutfit(initial, outfitID: "missing", operation: MiniSightAssetOperation()))
        let cancelled = MiniSightAssetOperation(); cancelled.cancel()
        XCTAssertThrowsError(try MSWebsiteModel.importOutfit(initial, outfitID: "maid", operation: cancelled))
        XCTAssertEqual(Set(try MiniSightAssetCatalog.snapshot().items.map(\.id)), snapshot)
        XCTAssertEqual(try MiniSightAssetCatalog.snapshot().currentID, before)
    }

    func testCurrentUpgradeCancellationRollbackAndInterruptedMarkers() throws {
        let url = try XCTUnwrap(Bundle(for: Self.self).url(forResource: "pet-release", withExtension: "zip"))
        let previous = try MiniSightAssetCatalog.snapshot()
        let restore = previous.items.first { $0.id == previous.currentID || $0.metadata?.id == previous.currentID }
        let item = try MSWebsiteModel.importZip(Data(contentsOf: url), operation: MiniSightAssetOperation(), outfitID: "maid")
        defer {
            if let restore { try? MiniSightAssetCatalog.activate(restore) }
            else { try? MiniSightAssetCatalog.activateDefault() }
            try? MiniSightAssetCatalog.delete(item)
        }
        try MiniSightAssetCatalog.activate(item)
        let root = MiniSightPetFile.directory
        let id = try XCTUnwrap(item.metadata?.id)
        let prefix = "actionpacks/\(id)/"
        let paths = [prefix + "actions.json", prefix + "website-capabilities.json",
                     prefix + "website-selection.json", "costumes/\(id).json", "pet.json"]
        func records() throws -> [Data] {
            try paths.map { try MiniSightActionImport.read(root, $0, limit: MiniSightActionImport.manifestLimit) }
        }
        let original = try records()
        let alreadyCancelled = MiniSightAssetOperation()
        XCTAssertTrue(alreadyCancelled.cancel())
        XCTAssertThrowsError(try MSWebsiteModel.prepareCurrentActionUpgrade(operation: alreadyCancelled))
        XCTAssertEqual(try records(), original, "pre-cancel must not change live markers")
        // Even a semantically equal, valid JSON replacement invalidates the
        // snapshot. Never overwrite a concurrent writer's exact live bytes.
        for index in paths.indices {
            let staleOperation = MiniSightAssetOperation()
            let staleCandidate = try XCTUnwrap(MSWebsiteModel.prepareCurrentActionUpgrade(operation: staleOperation))
            var replacement = original[index]
            replacement.append(contentsOf: [0x20, 0x0a])
            _ = try JSONSerialization.jsonObject(with: replacement)
            try MiniSightActionImport.save(replacement, root: root, path: paths[index])
            let concurrent = try records()
            XCTAssertThrowsError(try MSWebsiteModel.commitCurrentActionUpgrade(staleCandidate, operation: staleOperation))
            XCTAssertEqual(try records(), concurrent, "reject stale snapshot without touching any live marker")
            try MiniSightActionImport.save(original[index], root: root, path: paths[index])
        }
        XCTAssertEqual(try records(), original)
        for checkpoint in [MSWebsiteModel.Checkpoint.snapshotted, .frameWritten] {
            let operation = MiniSightAssetOperation()
            XCTAssertThrowsError(try MSWebsiteModel.prepareCurrentActionUpgrade(operation: operation) { point in
                if point == checkpoint { XCTAssertTrue(operation.cancel()) }
            })
            XCTAssertEqual(try records(), original)
        }
        enum Injected: Error { case failure }
        for step in [MSWebsiteModel.ActionUpgradeStep.wrote(0), .wrote(2), .wrote(4)] {
            let operation = MiniSightAssetOperation()
            let candidate = try XCTUnwrap(MSWebsiteModel.prepareCurrentActionUpgrade(operation: operation))
            XCTAssertThrowsError(try MSWebsiteModel.commitCurrentActionUpgrade(candidate, operation: operation, fault: { reached in
                if reached == step { throw Injected.failure }
            }))
            XCTAssertEqual(try records(), original, "all five markers restored")
        }
        let cancelled = MiniSightAssetOperation()
        let abandoned = try XCTUnwrap(MSWebsiteModel.prepareCurrentActionUpgrade(operation: cancelled))
        XCTAssertThrowsError(try MSWebsiteModel.commitCurrentActionUpgrade(abandoned, operation: cancelled, progress: { point in
            if point == .beforeCommit { XCTAssertTrue(cancelled.cancel()) }
        }))
        XCTAssertEqual(try records(), original)
        let operation = MiniSightAssetOperation()
        let candidate = try XCTUnwrap(MSWebsiteModel.prepareCurrentActionUpgrade(operation: operation))
        try MSWebsiteModel.commitCurrentActionUpgrade(candidate, operation: operation, fault: { point in
            if point == .generationInstalled { XCTAssertFalse(operation.cancel(), "late cancellation cannot claim rollback") }
        })
        let complete = try records()
        let current = try JSONDecoder().decode(MiniSightAssetCatalog.Metadata.self, from: complete[4])
        let costume = try JSONDecoder().decode(MiniSightAssetCatalog.Metadata.self, from: complete[3])
        XCTAssertEqual(current.id, id); XCTAssertEqual(current.title, item.title)
        XCTAssertEqual(current.revision, costume.revision)
        let manifest = try MiniSightActionImport.parse(complete[0])
        XCTAssertEqual(manifest.clips.count, 22)
        XCTAssertTrue(manifest.clips.allSatisfy { $0.frames.allSatisfy { $0.file.hasPrefix("actions-v3-" + current.revision + "/frames/") } })
        XCTAssertNil(try MSWebsiteModel.prepareCurrentActionUpgrade(operation: MiniSightAssetOperation()))
        XCTAssertEqual(try records(), complete, "completed upgrade is a no-write fast path")
        // Reproduce process death AFTER selection switched but BEFORE both
        // metadata markers were written. No process is killed by this test.
        try MiniSightActionImport.save(original[3], root: root, path: paths[3])
        try MiniSightActionImport.save(original[4], root: root, path: paths[4])
        let recovery = MiniSightAssetOperation()
        let resumed = try XCTUnwrap(MSWebsiteModel.prepareCurrentActionUpgrade(operation: recovery), "v3 selection alone is not completion")
        try MSWebsiteModel.commitCurrentActionUpgrade(resumed, operation: recovery)
        XCTAssertNil(try MSWebsiteModel.prepareCurrentActionUpgrade(operation: MiniSightAssetOperation()))
        let recovered = try records()
        XCTAssertEqual(try JSONDecoder().decode(MiniSightAssetCatalog.Metadata.self, from: recovered[4]).id, id)
        XCTAssertNotEqual(recovered[4], complete[4], "new immutable generation after interrupted markers")
        // A newer user selection/revision must never be overwritten by a stale candidate.
        try MiniSightActionImport.save(original[3], root: root, path: paths[3])
        try MiniSightActionImport.save(original[4], root: root, path: paths[4])
        let staleOperation = MiniSightAssetOperation()
        let stale = try XCTUnwrap(MSWebsiteModel.prepareCurrentActionUpgrade(operation: staleOperation))
        var newer = try JSONDecoder().decode(MiniSightAssetCatalog.Metadata.self, from: original[4])
        newer.revision = UUID().uuidString
        let newerData = try JSONEncoder().encode(newer)
        try MiniSightActionImport.save(newerData, root: root, path: "pet.json")
        XCTAssertThrowsError(try MSWebsiteModel.commitCurrentActionUpgrade(stale, operation: staleOperation))
        XCTAssertEqual(try MiniSightActionImport.read(root, "pet.json", limit: 16384), newerData)
    }
}
