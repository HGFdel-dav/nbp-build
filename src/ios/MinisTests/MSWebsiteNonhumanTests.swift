import Foundation
import XCTest
import UIKit
import ImageIO
import CryptoKit
@testable import Minis

/// Run only on a disposable simulator with this suite serialised. No activation/settings changes.
/// Embedded independent fixtures avoid an accidental skip for absent bundle ZIP resources.
final class MSWebsiteNonhumanTests: XCTestCase {
    private func zip(_ name: String = "pet-ray") throws -> Data {
        try XCTUnwrap(Data(base64Encoded: XCTUnwrap(MSWebsiteNonhumanFixture.archives[name])))
    }
    private func root(_ item: MiniSightAssetCatalog.Item) throws -> URL {
        MiniSightPetFile.directory.appendingPathComponent("actionpacks/" + (try XCTUnwrap(item.metadata?.id)))
    }
    private func treeState() throws -> [String: String] {
        let fm = FileManager.default
        var result: [String: String] = [:]
        // Compare raw files, not only catalog.snapshot(): hidden half-entries count as failures.
        if let files = fm.enumerator(at: MiniSightPetFile.directory, includingPropertiesForKeys: [.isRegularFileKey]) {
            for case let url as URL in files {
                if try url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true {
                    result[url.path] = SHA256.hash(data: try Data(contentsOf: url)).map { String(format: "%02x", $0) }.joined()
                }
            }
        }
        for url in try fm.contentsOfDirectory(at: fm.temporaryDirectory, includingPropertiesForKeys: nil)
            where url.lastPathComponent.hasPrefix("minisight-actions-") {
            result["temporary:" + url.lastPathComponent] = "present"
        }
        return result
    }
    private func rgba(_ data: Data) throws -> (Int, Int, [UInt8]) {
        let source = try XCTUnwrap(CGImageSourceCreateWithData(data as CFData, nil))
        let image = try XCTUnwrap(CGImageSourceCreateImageAtIndex(source, 0, nil))
        let context = try XCTUnwrap(CGContext(data: nil, width: image.width, height: image.height,
            bitsPerComponent: 8, bytesPerRow: image.width * 4, space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue))
        context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        let pixels = try XCTUnwrap(context.data?.assumingMemoryBound(to: UInt8.self))
        return (image.width, image.height, Array(UnsafeBufferPointer(start: pixels, count: image.width * image.height * 4)))
    }
    func testIndependentRayOutfitsAreStaticDistinctAndKeepTransparentMargins() throws {
        let before = try MiniSightAssetCatalog.snapshot().currentID
        var created: [MiniSightAssetCatalog.Item] = []
        defer { for item in created { try? MiniSightAssetCatalog.delete(item) } }
        let initial = try MSWebsiteModel.importZip(zip(), operation: MiniSightAssetOperation())
        created.append(initial)
        XCTAssertEqual(try MSWebsiteModel.outfits(in: initial).map(\.id), ["amber", "cyan"])
        var posters: [Data] = []
        for outfit in ["amber", "cyan"] {
            let item = try MSWebsiteModel.importOutfit(initial, outfitID: outfit, operation: MiniSightAssetOperation())
            created.append(item)
            let selection = try MSWebsiteModel.selection(in: item)
            XCTAssertEqual(selection.figureID, "paper-ray"); XCTAssertEqual(selection.outfitID, outfit)
            XCTAssertEqual(selection.bodyAdapter, "static-parts-v1"); XCTAssertFalse(selection.dynamicExpressions)
            let packRoot = try root(item)
            let manifest = try MiniSightActionImport.validate(packRoot, operation: MiniSightAssetOperation())
            XCTAssertEqual(manifest.clips.map(\.role), ["idle"])
            XCTAssertEqual(manifest.clips.map(\.id), [outfit]); XCTAssertEqual(manifest.clips[0].frames.count, 1)
            let data = try MiniSightActionImport.read(packRoot, manifest.clips[0].frames[0].file, limit: 4 << 20)
            posters.append(data)
            let (w, h, bytes) = try rgba(data)
            XCTAssertEqual(w, 280); XCTAssertEqual(h, 280)
            var opaque = 0, magenta = 0
            for y in 0..<h { for x in 0..<w {
                let i = (y*w+x)*4
                if x < 12 || x >= w-12 || y < 12 || y >= h-12 { XCTAssertEqual(bytes[i+3], 0) }
                if bytes[i+3] > 100 { opaque += 1 }
                if bytes[i] > 130 && bytes[i+1] < 100 && bytes[i+2] > 130 && bytes[i+3] > 100 { magenta += 1 }
            } }
            XCTAssertGreaterThan(opaque, 1000)
            XCTAssertGreaterThan(magenta, 50, "Unknown wing_sit is a real part, not a whale sitting layer to remove")
            XCTAssertEqual(try MiniSightAssetCatalog.snapshot().currentID, before)
        }
        XCTAssertNotEqual(posters[0], posters[1]); XCTAssertEqual(Set(created.map(\.id)).count, 3)
    }
    func testCopiedWhaleJointNamesNeverGrantWhaleRig() throws {
        let item = try MSWebsiteModel.importZip(zip("pet-ray-mimic"), operation: MiniSightAssetOperation())
        defer { try? MiniSightAssetCatalog.delete(item) }
        XCTAssertEqual(try MSWebsiteModel.selection(in: item).bodyAdapter, "static-parts-v1")
        let manifest = try MiniSightActionImport.validate(root(item), operation: MiniSightAssetOperation())
        XCTAssertEqual(manifest.clips.map(\.role), ["idle"])
    }
    func testAllMalformedModelsLeaveNoFilesOrCatalogRows() throws {
        let before = try treeState()
        for name in MSWebsiteNonhumanFixture.archives.keys.sorted() where name.hasPrefix("bad-") {
            XCTAssertThrowsError(try MSWebsiteModel.importZip(zip(name), operation: MiniSightAssetOperation()), name)
            XCTAssertEqual(try treeState(), before, name)
        }
    }
    func testAcceptedCancellationAfterSnapshotFrameAndBeforeCommitLeavesNoHalfEntry() throws {
        let initial = try MSWebsiteModel.importZip(zip(), operation: MiniSightAssetOperation())
        defer { try? MiniSightAssetCatalog.delete(initial) }
        let before = try treeState()
        for target in [MSWebsiteModel.Checkpoint.snapshotted, .frameWritten, .beforeCommit] {
            for outfitImport in [false, true] {
                let op = MiniSightAssetOperation()
                var reached = false
                let progress: (MSWebsiteModel.Checkpoint) -> Void = { checkpoint in
                    if checkpoint == target { reached = true; XCTAssertTrue(op.cancel()) }
                }
                XCTAssertThrowsError(try {
                    if outfitImport {
                        return try MSWebsiteModel.importOutfit(initial, outfitID: "cyan", operation: op, progress: progress)
                    }
                    return try MSWebsiteModel.importZip(zip(), operation: op, progress: progress)
                }()) { error in
                    guard let failure = error as? MiniSightAssetCatalog.Failure, case .cancelled = failure else {
                        XCTFail("Must report cancellation, not an unrelated validation failure: \(error)"); return
                    }
                }
                XCTAssertTrue(reached); XCTAssertEqual(try treeState(), before)
            }
        }
        let cancelled = MiniSightAssetOperation(); XCTAssertTrue(cancelled.cancel())
        XCTAssertThrowsError(try MSWebsiteModel.importZip(zip(), operation: cancelled))
        XCTAssertThrowsError(try MSWebsiteModel.importOutfit(initial, outfitID: "missing", operation: MiniSightAssetOperation()))
        XCTAssertEqual(try treeState(), before)
    }
    func testCommitCancellationBoundaryDoesNotClaimLateCancellation() throws {
        let op = MiniSightAssetOperation()
        try op.beginCommit(); XCTAssertFalse(op.cancel()); XCTAssertNoThrow(try op.check())
        let early = MiniSightAssetOperation(); XCTAssertTrue(early.cancel()); XCTAssertThrowsError(try early.beginCommit())
    }
    func testRetainedAncestorSymlinkAndStaleIdentityAreRejected() throws {
        let item = try MSWebsiteModel.importZip(zip(), operation: MiniSightAssetOperation())
        defer { try? MiniSightAssetCatalog.delete(item) }
        let packRoot = try root(item), fm = FileManager.default
        let parked = packRoot.deletingLastPathComponent().appendingPathComponent("parked-" + UUID().uuidString)
        try fm.moveItem(at: packRoot, to: parked)
        defer { try? fm.removeItem(at: packRoot); try? fm.moveItem(at: parked, to: packRoot) }
        try fm.createSymbolicLink(at: packRoot, withDestinationURL: parked)
        XCTAssertThrowsError(try MSWebsiteModel.outfits(in: item))
        XCTAssertThrowsError(try MSWebsiteModel.importOutfit(item, outfitID: "cyan", operation: MiniSightAssetOperation()))
    }
    func testForgedOrDeletedCatalogIdentityCannotImportOutfit() throws {
        let item = try MSWebsiteModel.importZip(zip(), operation: MiniSightAssetOperation())
        defer { try? MiniSightAssetCatalog.delete(item) }
        var meta = try XCTUnwrap(item.metadata); meta.revision = UUID().uuidString
        let forged = MiniSightAssetCatalog.Item(name: item.name, title: item.title, bytes: item.bytes,
            variant: 0, metadata: meta, preview: nil)
        XCTAssertThrowsError(try MSWebsiteModel.outfits(in: forged))
        XCTAssertThrowsError(try MSWebsiteModel.importOutfit(forged, outfitID: "cyan", operation: MiniSightAssetOperation()))
        try MiniSightAssetCatalog.delete(item)
        XCTAssertThrowsError(try MSWebsiteModel.outfits(in: item))
    }
}
