import Foundation
import XCTest
import ImageIO
import CryptoKit
@testable import Minis

/// Disposable simulator, serial suite; required resources fail rather than skip.
/// Uses the real Swift importer/commit and ImageIO, not a host rendering substitute.
final class CooTests: XCTestCase {
    private func zip(_ name: String = "pet-coo-source-bank") throws -> Data {
        let url = try XCTUnwrap(Bundle(for: Self.self).url(forResource: name, withExtension: "zip"))
        return try Data(contentsOf: url)
    }
    private func root(_ item: MiniSightAssetCatalog.Item) throws -> URL {
        MiniSightPetFile.directory.appendingPathComponent("actionpacks/" + (try XCTUnwrap(item.metadata?.id)))
    }
    private func state() throws -> [String: String] {
        let fm = FileManager.default
        var value: [String: String] = [:]
        if let files = fm.enumerator(at: MiniSightPetFile.directory, includingPropertiesForKeys: [.isRegularFileKey]) {
            for case let url as URL in files {
                value[url.path] = "entry"
                if try url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true {
                    value[url.path] = SHA256.hash(data: try Data(contentsOf: url)).map { String(format: "%02x", $0) }.joined()
                }
            }
        }
        for url in try fm.contentsOfDirectory(at: fm.temporaryDirectory, includingPropertiesForKeys: nil)
            where url.lastPathComponent.hasPrefix("minisight-actions-") {
            value["temporary:" + url.lastPathComponent] = "present"
        }
        return value
    }
    private func framePixels(_ data: Data, _ frame: Int) throws -> Data {
        let source = try XCTUnwrap(CGImageSourceCreateWithData(data as CFData, nil))
        let image = try XCTUnwrap(CGImageSourceCreateImageAtIndex(source, 0, nil))
        XCTAssertEqual(image.width, 1920); XCTAssertEqual(image.height, 1280)
        let tile = try XCTUnwrap(image.cropping(to: CGRect(x: frame % 6 * 320, y: frame / 6 * 320, width: 320, height: 320)))
        let context = try XCTUnwrap(CGContext(data: nil, width: 320, height: 320, bitsPerComponent: 8,
            bytesPerRow: 1280, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.draw(tile, in: CGRect(x: 0, y: 0, width: 320, height: 320))
        return Data(bytes: try XCTUnwrap(context.data), count: 320 * 320 * 4)
    }
    func testExactBankOutfitsFramesSelectionAndNoActivation() throws {
        let before = try MiniSightAssetCatalog.snapshot().currentID
        var created: [MiniSightAssetCatalog.Item] = []
        defer { for item in created { try? MiniSightAssetCatalog.delete(item) } }
        let initial = try MSWebsiteModel.importZip(zip(), operation: MiniSightAssetOperation())
        created.append(initial)
        XCTAssertEqual(try MSWebsiteModel.outfits(in: initial).map(\.id), ["plain", "sailor", "bunny", "cat"])
        var posters: [Data] = []
        for outfit in ["plain", "sailor", "bunny", "cat"] {
            let item = try MSWebsiteModel.importOutfit(initial, outfitID: outfit, operation: MiniSightAssetOperation())
            created.append(item)
            let selection = try MSWebsiteModel.selection(in: item)
            XCTAssertEqual(selection.figureID, "coo"); XCTAssertEqual(selection.outfitID, outfit)
            XCTAssertEqual(selection.bodyAdapter, "coo-source-bank-v1"); XCTAssertTrue(selection.dynamicExpressions)
            XCTAssertEqual(selection.sourceModelSHA256, MSWebsiteCooBankIdentity.files["originals/model.json"])
            let r = try root(item)
            let manifest = try MiniSightActionImport.validate(r, operation: MiniSightAssetOperation())
            let caps = try MSWebsiteModel.capabilities(in: item)
            XCTAssertEqual(manifest.clips.count, 12); XCTAssertEqual(caps.actions.count, 12)
            XCTAssertEqual(caps.adapter, "coo-source-bank-v1"); XCTAssertEqual(caps.outfitID, outfit)
            XCTAssertTrue(caps.actions.allSatisfy { $0.joints.isEmpty })
            XCTAssertEqual(Set(manifest.clips.map(\.role)), Set(["idle", "walkLeft", "walkRight", "jump", "tap", "drag", "flight", "land", "sleep", "wake", "idleAlt", "music"]))
            for clip in manifest.clips {
                XCTAssertTrue(clip.id.hasPrefix(outfit + "-")); XCTAssertEqual(clip.frames.count, 24)
                XCTAssertEqual(clip.frames.reduce(0) { $0 + $1.duration }, 2, accuracy: 0.000001)
                let bytes = try MiniSightActionImport.read(r, clip.frames[0].file, limit: 4 << 20)
                let path = "originals/compiled/" + String(clip.frames[0].file.dropFirst("frames/".count))
                let hash = SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
                XCTAssertEqual(hash, MSWebsiteCooBankIdentity.files[path])
                if clip.role == "idle" { posters.append(try framePixels(bytes, 0)) }
                if ["walkRight", "music", "tap"].contains(clip.role) {
                    let frames = try (0..<24).map { try framePixels(bytes, $0) }
                    XCTAssertGreaterThan(Set(frames).count, 1, clip.id)
                }
            }
            XCTAssertEqual(try MiniSightAssetCatalog.snapshot().currentID, before)
        }
        XCTAssertEqual(Set(posters).count, 4)
        XCTAssertEqual(Set(created.map(\.id)).count, 5)
    }
    func testCancellationSnapshotActualAtlasAndPrecommitAreAtomic() throws {
        let item = try MSWebsiteModel.importZip(zip(), operation: MiniSightAssetOperation())
        defer { try? MiniSightAssetCatalog.delete(item) }
        let before = try state()
        for target in [MSWebsiteModel.Checkpoint.snapshotted, .frameWritten, .beforeCommit] {
            for outfit in [false, true] {
                let op = MiniSightAssetOperation()
                var reached = false
                let progress: (MSWebsiteModel.Checkpoint) -> Void = { checkpoint in
                    if checkpoint == target { reached = true; XCTAssertTrue(op.cancel()) }
                }
                XCTAssertThrowsError(try {
                    if outfit { return try MSWebsiteModel.importOutfit(item, outfitID: "bunny", operation: op, progress: progress) }
                    return try MSWebsiteModel.importZip(zip(), operation: op, progress: progress)
                }()) { error in
                    guard let failure = error as? MiniSightAssetCatalog.Failure, case .cancelled = failure else {
                        XCTFail("Expected cancellation, got \(error)"); return
                    }
                }
                XCTAssertTrue(reached); XCTAssertEqual(try state(), before)
            }
        }
        XCTAssertThrowsError(try MSWebsiteModel.importOutfit(item, outfitID: "arbitrary", operation: MiniSightAssetOperation()))
        XCTAssertEqual(try state(), before)
        let late = MiniSightAssetOperation(); try late.beginCommit(); XCTAssertFalse(late.cancel())
        let early = MiniSightAssetOperation(); XCTAssertTrue(early.cancel()); XCTAssertThrowsError(try early.beginCommit())
    }
    func testSourceAtlasDescriptorExtraAndMissingRejectAtomically() throws {
        let before = try state()
        for name in ["pet-coo-bad-figure", "pet-coo-bad-atlas", "pet-coo-bad-descriptor", "pet-coo-extra", "pet-coo-unknown-js", "pet-coo-missing"] {
            XCTAssertThrowsError(try MSWebsiteModel.importZip(zip(name), operation: MiniSightAssetOperation()), name)
            XCTAssertEqual(try state(), before, name)
        }
    }
    func testRetainedPackAncestorSymlinkAndTamperReject() throws {
        let item = try MSWebsiteModel.importZip(zip(), operation: MiniSightAssetOperation())
        defer { try? MiniSightAssetCatalog.delete(item) }
        let r = try root(item), fm = FileManager.default
        let parked = r.deletingLastPathComponent().appendingPathComponent("parked-" + UUID().uuidString)
        try fm.moveItem(at: r, to: parked)
        defer { try? fm.removeItem(at: r); try? fm.moveItem(at: parked, to: r) }
        try fm.createSymbolicLink(at: r, withDestinationURL: parked)
        XCTAssertThrowsError(try MSWebsiteModel.outfits(in: item))
        XCTAssertThrowsError(try MSWebsiteModel.selection(in: item))
        XCTAssertThrowsError(try MSWebsiteModel.importOutfit(item, outfitID: "cat", operation: MiniSightAssetOperation()))
    }
    func testFolderAndZipFileUseSameAuthenticBank() throws {
        let source = try XCTUnwrap(Bundle(for: Self.self).url(forResource: "pet-coo-source-bank", withExtension: "zip"))
        let zipped = try MSWebsiteModel.importZipFile(source, operation: MiniSightAssetOperation(), outfitID: "sailor")
        defer { try? MiniSightAssetCatalog.delete(zipped) }
        // Retained website is itself a complete authenticated folder snapshot.
        let folder = try root(zipped).appendingPathComponent("website")
        let copied = try MSWebsiteModel.importFolder(folder, operation: MiniSightAssetOperation(), outfitID: "cat")
        defer { try? MiniSightAssetCatalog.delete(copied) }
        XCTAssertEqual(try MSWebsiteModel.selection(in: copied).outfitID, "cat")
        XCTAssertEqual(try MSWebsiteModel.outfits(in: copied).map(\.id), ["plain", "sailor", "bunny", "cat"])
    }
    func testWhaleAndUnknownStillTakeOriginalRoutes() throws {
        for (name, figure, adapter, dynamic) in [("pet-release", "whale", "whale-rigid-expressions-v2", true), ("pet-owl", "ember-owl", "static-parts-v1", false)] {
            let item = try MSWebsiteModel.importZip(zip(name), operation: MiniSightAssetOperation())
            defer { try? MiniSightAssetCatalog.delete(item) }
            let selected = try MSWebsiteModel.selection(in: item)
            XCTAssertEqual(selected.figureID, figure); XCTAssertEqual(selected.bodyAdapter, adapter)
            XCTAssertEqual(selected.dynamicExpressions, dynamic)
            let manifest = try MiniSightActionImport.validate(root(item), operation: MiniSightAssetOperation())
            XCTAssertEqual(manifest.clips.count, dynamic ? 13 : 1)
        }
    }
}
