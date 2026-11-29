import Foundation
import XCTest
@testable import Minis

/// Disposable simulator only. Does not activate pets or change settings.
/// Required fixture absence is a failure, not an accepted skip.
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
            XCTAssertEqual(selection.bodyAdapter, "whale-rigid-expressions-v2")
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
            XCTAssertEqual(caps.actions.count, 13)
            XCTAssertEqual(Set(caps.actions.map(\.role)), Set(["idle", "walkLeft", "walkRight", "jump", "tap", "drag", "flight", "land", "sleep", "wake", "idleAlt", "music"]))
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
}
