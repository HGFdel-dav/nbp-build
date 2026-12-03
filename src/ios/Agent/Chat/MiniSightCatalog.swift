import Combine
import CoreFoundation
import CryptoKit
import Darwin
import Foundation
import ImageIO
import SwiftUI
import UniformTypeIdentifiers
import UIKit

/// Shared appearance vocabulary used by the simplified pet page. The old
/// MiniSightAppearancePage was removed, but these values still drive the
/// runtime and the costume picker.
enum MiniSightPetPalette: String, CaseIterable {
    case natural, warm, cool, mint, rose
    var title: String {
        switch self {
        case .natural: return "原图"
        case .warm: return "暖橙"
        case .cool: return "冷蓝"
        case .mint: return "薄荷"
        case .rose: return "玫瑰"
        }
    }
    var color: Color {
        switch self {
        case .natural: return .clear
        case .warm: return Color(red: 0.96, green: 0.55, blue: 0.32)
        case .cool: return Color(red: 0.38, green: 0.58, blue: 0.98)
        case .mint: return Color(red: 0.35, green: 0.80, blue: 0.61)
        case .rose: return Color(red: 0.92, green: 0.45, blue: 0.63)
        }
    }
}

/// All full-image I/O, ImageIO decode, PNG encoding and hash/readback work is
/// performed on `io`, never in a SwiftUI body or a MainActor callback.
enum MiniSightAssetCatalog {
    enum ImportKind: String, CaseIterable, Identifiable {
        case auto, singleImage, petdex8x9, mintCape, roseCape
        var wardrobe: Bool { self == .mintCape || self == .roseCape }
        var id: String { rawValue }
        var title: String {
            switch self {
            case .auto: return "自动识别（推荐）"
            case .singleImage: return "单张静态图片"
            case .mintCape: return "单张角色 → 薄荷披肩动作版"
            case .roseCape: return "单张角色 → 玫瑰披肩动作版"
            case .petdex8x9: return "8 列 × 9 行动作图集"
            }
        }
    }
    enum Failure: LocalizedError {
        case invalidURL, http(Int), contentType, tooLarge, dimensions, format, atlasLayout
        case unreadable, verification, cancelled, timeout, rollback
        var errorDescription: String? {
            switch self {
            case .invalidURL: return "请输入不含账号密码的 HTTP(S) 图片直链。"
            case .http(let status): return "下载失败：HTTP \(status)。"
            case .contentType: return "下载类型不是受支持图片，网页、ZIP 和网站素材包不能直接导入。"
            case .tooLarge: return "素材超过 24 MiB 输入上限，或本地文件不是普通文件。"
            case .dimensions: return "图片尺寸无效：每边最多 16384 像素，总像素最多 4000 万。"
            case .format: return "支持 ImageIO 可解码的静态图片和 GIF 动画；多动作素材请从本机动作文件夹导入，不支持视频或 WebM。"
            case .atlasLayout: return "8 列 × 9 行图集必须正向、无间隔，每格宽高 12:13（例如整图 768×936 或 2304×2808）。"
            case .unreadable: return "素材或元数据不可读，原素材未替换。请重新选择格式后导入。"
            case .verification: return "素材写入或本地回读校验失败，未确认切换。"
            case .cancelled: return "已取消。"
            case .timeout: return "素材处理超时，请使用更小的本地图片重试。"
            case .rollback: return "切换失败且回退写入未完成；原素材仍保留在 pet.backup.png，请勿删除。"
            }
        }
    }
    /// Schema is plain Codable JSON, readable by both Swift and Foundation ObjC.
    /// The renderer must use ONLY the sprite child layer; assigning an atlas to
    /// UIImageView.image also paints a second, full-sheet grid behind the pet.
    struct Metadata: Codable, Equatable {
        var schema = 1
        var format = "minisight-atlas-v1"
        var id: String
        var title: String
        var sourceKind: String
        var columns = 8
        var rows = 9
        var cellWidth = 96
        var cellHeight = 104
        var frameCounts = [6, 8, 8, 4, 5, 8, 6, 6, 6]
        var previewRow = 0
        var previewColumn = 0
        var selectedVariant: Int? = 0
        var variants: Int? = 72
        var layoutVersion: Int? = 2
        var bytes: Int
        var sha256: String
        var revision: String
        var createdAt: TimeInterval
        /// 1 once the stored pixels are known upright. Absent on records
        /// written by the version that flipped the import canvas.
        var upright: Int? = nil
        /// Only this optional marker enables generic actions. Old records keep
        /// their existing atlas/static interpretation and their exact bytes.
        var actionPack: String? = nil
        var valid: Bool {
            schema == 1 && format == "minisight-atlas-v1" && UUID(uuidString: id) != nil &&
            columns == 8 && rows == 9 && cellWidth == 96 && cellHeight == 104 &&
            frameCounts == [6, 8, 8, 4, 5, 8, 6, 6, 6] && previewRow == 0 && previewColumn == 0 &&
            (selectedVariant ?? 0) >= 0 && (selectedVariant ?? 0) < 72 &&
            (sourceKind == ImportKind.singleImage.rawValue
                ? ((variants ?? 1) >= 1 && (variants ?? 1) <= 72 && (layoutVersion ?? 1) <= 4)
                : ((variants ?? 72) == 72 && (layoutVersion ?? 1) <= 2)) &&
            [ImportKind.singleImage.rawValue, ImportKind.petdex8x9.rawValue].contains(sourceKind) &&
            bytes > 0 && bytes <= maxStoredBytes &&
            sha256.count == 64 && UUID(uuidString: revision) != nil && title.utf8.count <= 512 &&
            (actionPack == nil || (MiniSightActionImport.validReference(actionPack!, id: id) &&
                sourceKind == ImportKind.singleImage.rawValue && layoutVersion == 1 &&
                variants == 1 && selectedVariant == 0))
        }
    }
    struct Item: Identifiable {
        let name: String
        let title: String
        let bytes: Int
        let variant: Int
        let metadata: Metadata?
        let preview: UIImage?
        var id: String { "\(metadata?.id ?? name)#\(variant)" }
        /// The old tiler already replaced the source with 12x11 frames; it
        /// cannot be restored, so the UI must ask for one fresh import.
        var isLossyLegacySingle: Bool {
            metadata?.sourceKind == ImportKind.singleImage.rawValue &&
            (metadata?.layoutVersion ?? 1) == 2
        }
    }
    struct Snapshot {
        let items: [Item]
        let currentID: String?
        let canRestore: Bool
    }
    static let maxInputBytes = 24 * 1024 * 1024
    static let maxStoredBytes = 16 * 1024 * 1024
    static let io = DispatchQueue(label: "com.openminis.minisight.asset-io", qos: .utility)
    static let didChange = Notification.Name("MiniSightAssetsDidChange")
    static let resourceNotification = "com.openminis.minisight.resources"
    static var dir: URL { MiniSightPetFile.directory.appendingPathComponent("costumes", isDirectory: true) }
    static var metadataURL: URL { MiniSightPetFile.directory.appendingPathComponent("pet.json") }
    static var currentVariant: Int { (try? metadata(at: metadataURL))?.selectedVariant ?? 0 }
    private static func sidecar(_ file: URL) -> URL { file.deletingPathExtension().appendingPathExtension("json") }
    private static func digest(_ data: Data) -> String { SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined() }

    static func inputURL(_ text: String) throws -> URL {
        let raw = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard raw.rangeOfCharacter(from: .whitespacesAndNewlines.union(.controlCharacters)) == nil,
              let parts = URLComponents(string: raw), let url = parts.url,
              ["http", "https"].contains(parts.scheme?.lowercased() ?? ""),
              !(parts.host ?? "").isEmpty, parts.user == nil, parts.password == nil, parts.fragment == nil else {
            throw Failure.invalidURL
        }
        return url
    }

    static func boundedData(_ file: URL, limit: Int) throws -> Data {
        let values = try file.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey])
        guard values.isRegularFile == true, values.isSymbolicLink != true,
              let size = values.fileSize, size > 0, size <= limit else { throw Failure.tooLarge }
        let handle = try FileHandle(forReadingFrom: file)
        defer { try? handle.close() }
        return try boundedData(handle, limit: limit)
    }

    static func boundedData(_ handle: FileHandle, limit: Int) throws -> Data {
        var data = Data()
        while let chunk = try handle.read(upToCount: min(64 * 1024, limit + 1 - data.count)), !chunk.isEmpty {
            data.append(chunk)
            if data.count > limit { throw Failure.tooLarge }
        }
        guard !data.isEmpty else { throw Failure.unreadable }
        return data
    }

    private static func metadata(at file: URL) throws -> Metadata {
        let data = try boundedData(file, limit: 16 * 1024)
        let value = try JSONDecoder().decode(Metadata.self, from: data)
        guard value.valid else { throw Failure.verification }
        return value
    }
    /// True when the pixels are a contact sheet of SEPARATE pets rather than
    /// one pet drawn at the same overall ratio. Every figure sits inside its
    /// own 1/8 x 1/9 cell, so the largest opaque blob is far narrower than the
    /// sheet; one pet's body spans several cells. Measured on a small
    /// thumbnail with alpha, so an opaque JPEG of a sheet still counts and a
    /// transparent single pet does not.
    private static func gridLooksLikePets(_ source: CGImageSource) -> Bool {
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: 480
        ]
        guard let cg = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else { return false }
        let w = cg.width, h = cg.height
        guard w >= 32, h >= 36 else { return false }
        var pixels = [UInt8](repeating: 0, count: w * h * 4)
        guard let context = CGContext(data: &pixels, width: w, height: h, bitsPerComponent: 8,
                                      bytesPerRow: w * 4, space: CGColorSpaceCreateDeviceRGB(),
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return false }
        context.draw(cg, in: CGRect(x: 0, y: 0, width: w, height: h))
        var seen = [Bool](repeating: false, count: w * h)
        var stack: [Int] = []
        stack.reserveCapacity(4096)
        var components = 0
        var widest = 0
        for start in 0..<(w * h) where !seen[start] && pixels[start * 4 + 3] >= 8 {
            var minX = start % w, maxX = minX
            stack.removeAll(keepingCapacity: true)
            stack.append(start)
            seen[start] = true
            var area = 0
            while let p = stack.popLast() {
                area += 1
                let x = p % w, y = p / w
                if x < minX { minX = x }
                if x > maxX { maxX = x }
                if x > 0, !seen[p - 1], pixels[(p - 1) * 4 + 3] >= 8 { seen[p - 1] = true; stack.append(p - 1) }
                if x + 1 < w, !seen[p + 1], pixels[(p + 1) * 4 + 3] >= 8 { seen[p + 1] = true; stack.append(p + 1) }
                if y > 0, !seen[p - w], pixels[(p - w) * 4 + 3] >= 8 { seen[p - w] = true; stack.append(p - w) }
                if y + 1 < h, !seen[p + w], pixels[(p + w) * 4 + 3] >= 8 { seen[p + w] = true; stack.append(p + w) }
            }
            guard area >= 24 else { continue }
            components += 1
            widest = max(widest, maxX - minX + 1)
            if components > 400 { break }
        }
        return components >= 6 && widest * 100 < w * 35
    }

    /// True when each 1/8 x 1/9 cell is itself an animation atlas (adjacent
    /// sub-frames of the same pet barely move). A "72 poses" sheet has visibly
    /// different sub-frames inside every cell and must NOT be sliced 64x81.
    private static func gridLooksAnimated(_ source: CGImageSource) -> Bool {
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: 480
        ]
        guard let cg = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else { return false }
        let w = cg.width, h = cg.height
        guard w >= 64, h >= 72 else { return false }
        var pixels = [UInt8](repeating: 0, count: w * h * 4)
        guard let context = CGContext(data: &pixels, width: w, height: h, bitsPerComponent: 8,
                                      bytesPerRow: w * 4, space: CGColorSpaceCreateDeviceRGB(),
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return false }
        context.draw(cg, in: CGRect(x: 0, y: 0, width: w, height: h))
        let cw = w / 8, ch = h / 9, fw = cw / 8, fh = ch / 9
        guard fw >= 2, fh >= 2 else { return false }
        var diffs: [Double] = []
        for row in 0..<9 where diffs.count < 12 {
            for col in 0..<8 where diffs.count < 12 {
                let x0 = col * cw, y0 = row * ch + 4 * fh, y1 = y0 + fh
                var total = 0.0
                var n = 0
                for fx in 0..<3 {
                    let ax = x0 + fx * fw, bx = ax + fw
                    for y in y0..<y1 {
                        for dx in 0..<fw {
                            let a = (y * w + ax + dx) * 4, b = (y * w + bx + dx) * 4
                            let lumaA = Double(pixels[a]) + Double(pixels[a + 1]) + Double(pixels[a + 2])
                            let lumaB = Double(pixels[b]) + Double(pixels[b + 1]) + Double(pixels[b + 2])
                            total += abs(lumaA - lumaB) / 3.0
                            n += 1
                        }
                    }
                }
                if n > 0 { diffs.append(total / Double(n)) }
            }
        }
        guard diffs.count >= 6 else { return false }
        diffs.sort()
        return diffs[diffs.count / 2] < 15
    }

    /// `auto` treats an upright image whose pixels match the 768:936 Petdex
    /// sheet AND are laid out as a grid of separate figures as a sheet. A true
    /// animation atlas becomes a pack; a "72 poses" sheet stays one image with
    /// a cell per pose (layout 4). Everything else stays a single static image.
    static func prepare(_ data: Data, kind: ImportKind, title: String,
                        operation: MiniSightAssetOperation) throws -> (Data, Metadata) {
        try operation.check()
        guard data.count <= maxInputBytes else { throw Failure.tooLarge }
        let options = [kCGImageSourceShouldCache: false] as CFDictionary
        guard let source = CGImageSourceCreateWithData(data as CFData, options),
              CGImageSourceGetCount(source) == 1,
              let uti = CGImageSourceGetType(source) as String?,
              ["public.png", "public.jpeg", "public.heic", "public.heif", "org.webmproject.webp"].contains(uti),
              let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = (props[kCGImagePropertyPixelWidth] as? NSNumber)?.intValue,
              let height = (props[kCGImagePropertyPixelHeight] as? NSNumber)?.intValue else { throw Failure.format }
        guard width > 0, height > 0, width <= 16384, height <= 16384,
              Int64(width) * Int64(height) <= 40_000_000 else { throw Failure.dimensions }
        let orientation = (props[kCGImagePropertyOrientation] as? NSNumber)?.intValue ?? 1
        // 8x9 outer cells, each cell a 8x9 animation atlas. Require the same
        // 768:936 proportion (1% tolerance); support 768x936, 2304x2808 and
        // any intermediate re-encode. The UTI is NOT required to be PNG: the
        // photo picker hands a JPEG conversion of a PNG asset to us, and
        // demanding public.png here is what silently downgraded a real
        // 8x9 sheet to "single image" on 2026-11-08.
        // The picker can hand us a side-rotated JPEG: compare upright
        // dimensions so a 936x768 file with orientation 6 still reads as a
        // 12:13 sheet instead of falling back to one static picture.
        let sideways = orientation == 6 || orientation == 8
        let uprightW = sideways ? height : width
        let uprightH = sideways ? width : height
        let packDelta = abs(uprightW * 936 - uprightH * 768)
        let packRatio = packDelta <= max(768 * 4, uprightH * 8)
        // A 12:13 sheet is the user's animation atlas: row = action,
        // column = frame. The old 72-outer-pet model sliced each frame again
        // into 64x81 confetti. Exact frame counts are `[6,8,8,4,5,8,6,6,6]`,
        // i.e. 57 usable cells out of 72, which matches this sheet. Anything
        // that is not sheet-shaped stays one whole static picture.
        let resolved: ImportKind = .singleImage
        if kind == .petdex8x9 {
            guard packRatio else { throw Failure.atlasLayout }
        }
        // Every new record is stored losslessly at its own resolution; the
        // renderer crops frames from it. Keeping the whole sheet is what the
        // user's import produced, not a second downscaled copy.
        let maxPixel = kind.wardrobe ? 192 : 1536
        let thumbnailOptions: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixel
        ]
        guard let portrait = CGImageSourceCreateThumbnailAtIndex(source, 0, thumbnailOptions as CFDictionary) else {
            throw Failure.unreadable
        }
        try operation.check()
        // Keep the decoded resolution for every kind. Tiling a sheet into
        // 12x11 frames is what made the pet look like a static card.
        let decoded = kind.wardrobe ? try wardrobeSheet(portrait, rose: kind == .roseCape, operation: operation) : portrait
        let canvasW = decoded.width
        let canvasH = decoded.height
        guard canvasW > 0, canvasH > 0,
              let context = CGContext(data: nil, width: canvasW, height: canvasH, bitsPerComponent: 8,
                                      bytesPerRow: canvasW * 4, space: CGColorSpaceCreateDeviceRGB(),
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue) else {
            throw Failure.unreadable
        }
        context.interpolationQuality = .high
        // Stored sheets are vertically inverted relative to display; the pet
        // renderer compensates when keying, and preview() flips thumbnails.
        context.translateBy(x: 0, y: CGFloat(canvasH))
        context.scaleBy(x: 1, y: -1)
        context.draw(decoded, in: CGRect(x: 0, y: 0, width: canvasW, height: canvasH))
        guard let cg = context.makeImage() else { throw Failure.unreadable }
        let encoded = NSMutableData()
        guard let writer = CGImageDestinationCreateWithData(encoded, UTType.png.identifier as CFString, 1, nil) else {
            throw Failure.verification
        }
        CGImageDestinationAddImage(writer, cg, nil)
        guard CGImageDestinationFinalize(writer), encoded.length <= maxStoredBytes else { throw Failure.verification }
        let output = encoded as Data
        let name = String((title + (kind.wardrobe ? (kind == .roseCape ? " · 玫瑰披肩" : " · 薄荷披肩") : "")).prefix(100))
        var metadata = Metadata(id: UUID().uuidString, title: name.isEmpty ? "本地素材" : name,
                                sourceKind: resolved.rawValue, bytes: output.count, sha256: digest(output),
                                revision: UUID().uuidString, createdAt: Date().timeIntervalSince1970)
        if resolved == .singleImage {
            // 3 = one 8x9 animation sheet (row = action, column = frame).
            // 1 = an ordinary static picture, shown whole.
            metadata.layoutVersion = (kind.wardrobe || packRatio) ? 3 : 1
            metadata.variants = 1
            metadata.selectedVariant = 0
        }
        try verify(output, metadata: metadata)
        try operation.check()
        return (output, metadata)
    }

    // Paint once during import, not on a display link. Use exactly the same
    // storage inversion, verification and activation path as an imported atlas.
    private static func wardrobeSheet(_ image: CGImage, rose: Bool,
                                      operation: MiniSightAssetOperation) throws -> CGImage {
        let info = CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
        func bitmap(_ w: Int, _ h: Int) -> CGContext? {
            CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w*4,
                      space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: info)
        }
        guard let input = bitmap(image.width,image.height), let sheet = bitmap(768,936),
              let src = input.data?.assumingMemoryBound(to: UInt8.self),
              let dst = sheet.data?.assumingMemoryBound(to: UInt8.self) else { throw Failure.unreadable }
        defer { withExtendedLifetime(input) {} }
        input.draw(image, in: CGRect(x: 0,y: 0,width: image.width,height: image.height))
        var bodyWidth: Int32 = 0, bodyHeight: Int32 = 0
        guard MSWardrobeTrim(src, Int32(image.width), Int32(image.height), &bodyWidth, &bodyHeight) != 0 else { throw Failure.unreadable }
        for row in 0..<9 {
            try operation.check()
            for col in 0..<8 {
                MSWardrobePaint(src, bodyWidth, bodyHeight,
                                dst.advanced(by: (row*104*768 + col*96)*4), 768*4,
                                Int32(row), Int32(col), rose ? 1 : 0)
            }
        }
        guard let atlas = sheet.makeImage() else { throw Failure.unreadable }
        return atlas
    }

    private static func verify(_ data: Data, metadata: Metadata) throws {
        guard metadata.valid, data.count == metadata.bytes, digest(data) == metadata.sha256,
              let source = CGImageSourceCreateWithData(data as CFData, [kCGImageSourceShouldCache: false] as CFDictionary),
              let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              ((metadata.sourceKind == ImportKind.singleImage.rawValue)
                ? ((props[kCGImagePropertyPixelWidth] as? NSNumber)?.intValue ?? 0) > 0 &&
                  ((props[kCGImagePropertyPixelHeight] as? NSNumber)?.intValue ?? 0) > 0
                : packShaped(props)),
              CGImageSourceCreateImageAtIndex(source, 0, [kCGImageSourceShouldCacheImmediately: true] as CFDictionary) != nil else {
            throw Failure.verification
        }
    }

    /// A pack record must still be a single upright frame with the 12:13 sheet
    /// proportion. New imports are normalised to 768x936; the checker stays
    /// proportional so an older re-encoded sheet (e.g. 1260x1536) remains
    /// valid without being rewritten just to satisfy an exact pixel count.
    private static func packShaped(_ props: [CFString: Any]) -> Bool {
        guard let w = (props[kCGImagePropertyPixelWidth] as? NSNumber)?.intValue,
              let h = (props[kCGImagePropertyPixelHeight] as? NSNumber)?.intValue,
              w > 0, h > 0 else { return false }
        return abs(w * 936 - h * 768) <= max(768 * 4, h * 8) ||
               abs(h * 936 - w * 768) <= max(768 * 4, w * 8)
    }

    static func preview(at file: URL, variant: Int = 0) throws -> UIImage {
        let data = try boundedData(file, limit: maxStoredBytes)
        let metaFile = file == MiniSightPetFile.url ? metadataURL : sidecar(file)
        let meta = FileManager.default.fileExists(atPath: metaFile.path) ? try metadata(at: metaFile) : nil
        if let meta { try verify(data, metadata: meta) }
        let display = flippedPNG(data) ?? data
        guard let source = CGImageSourceCreateWithData(display as CFData, [kCGImageSourceShouldCache: false] as CFDictionary),
              let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let w = (props[kCGImagePropertyPixelWidth] as? NSNumber)?.intValue,
              let h = (props[kCGImagePropertyPixelHeight] as? NSNumber)?.intValue,
              w > 0, h > 0, w <= 16384, h <= 16384, Int64(w) * Int64(h) <= 40_000_000 else { throw Failure.unreadable }
        let maxPixel = 1536
        let options: [CFString: Any] = [kCGImageSourceCreateThumbnailFromImageAlways: true,
                                      kCGImageSourceCreateThumbnailWithTransform: true,
                                      kCGImageSourceShouldCacheImmediately: true,
                                      kCGImageSourceThumbnailMaxPixelSize: maxPixel]
        guard let cg = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else { throw Failure.unreadable }
        guard let meta else { return UIImage(cgImage: cg, scale: 1, orientation: .up) }
        if meta.sourceKind == ImportKind.singleImage.rawValue {
            let lv = meta.layoutVersion ?? 1
            if lv >= 4 {
                // Static pose sheet: one outer cell per pose.
                let v = min(71, max(0, variant))
                let cw = cg.width / 8, ch = cg.height / 9
                guard cw > 0, ch > 0,
                      let cell = cg.cropping(to: CGRect(x: (v % 8) * cw, y: (v / 8) * ch, width: cw, height: ch)) else {
                    throw Failure.verification
                }
                return UIImage(cgImage: cell, scale: 1, orientation: .up)
            }
            if lv == 3 {
                // Animation sheet: show the idle row's first frame.
                let fw = cg.width / 8, fh = cg.height / 9
                guard fw > 0, fh > 0, let cell = cg.cropping(to: CGRect(x: 0, y: 0, width: fw, height: fh)) else {
                    throw Failure.verification
                }
                return UIImage(cgImage: cell, scale: 1, orientation: .up)
            }
            if lv == 1 { return UIImage(cgImage: cg, scale: 1, orientation: .up) }
            // lv == 2: the old 64x81 tiling. One inner cell is all that is left.
            let v = min(71, max(0, variant))
            let fw = cg.width / 64, fh = cg.height / 81
            guard fw > 0, fh > 0,
                  let cell = cg.cropping(to: CGRect(x: (v % 8) * 8 * fw, y: (v / 8) * 9 * fh, width: fw, height: fh)) else {
                throw Failure.verification
            }
            return UIImage(cgImage: cell, scale: 1, orientation: .up)
        }
        let v = min(71, max(0, variant))
        let fw = cg.width / 64, fh = cg.height / 81
        guard fw > 0, fh > 0,
              let cell = cg.cropping(to: CGRect(x: (v % 8) * 8 * fw, y: (v / 8) * 9 * fh, width: fw, height: fh)) else {
            throw Failure.verification
        }
        return UIImage(cgImage: cell, scale: 1, orientation: .up)
    }

    /// Records imported by 1a2d47b..245 were stored upside down (the import
    /// canvas was flipped, confirmed on the device 2026-11-08). Records from
    /// before that commit are upright already.
    private static let flippedImportEra: TimeInterval = 1794032456

    private static func flippedPNG(_ data: Data) -> Data? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let cg = CGImageSourceCreateImageAtIndex(source, 0, nil) else { return nil }
        let w = cg.width, h = cg.height
        guard w > 0, h > 0,
              let context = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8,
                                      bytesPerRow: w * 4, space: CGColorSpaceCreateDeviceRGB(),
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue) else {
            return nil
        }
        context.interpolationQuality = .high
        context.translateBy(x: 0, y: CGFloat(h))
        context.scaleBy(x: 1, y: -1)
        context.draw(cg, in: CGRect(x: 0, y: 0, width: w, height: h))
        guard let out = context.makeImage() else { return nil }
        let encoded = NSMutableData()
        guard let writer = CGImageDestinationCreateWithData(encoded, UTType.png.identifier as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(writer, out, nil)
        guard CGImageDestinationFinalize(writer) else { return nil }
        return encoded as Data
    }

    /// One-time repair of a record stored under the wrong layout:
    ///  - a 245/518 tiled photo (v3 but not sheet-shaped) → whole image (1)
    ///  - a 12:13 sheet under any layout → animation (3, one item)
    ///  - an old 72-outer-pet pack → animation (3, one item)
    ///  - anything imported while the canvas was flipped → flip once upright
    /// Every outcome lands on a state that the same guard rejects next time.
    @discardableResult
    private static func migrateSheet(file: URL, metaFile: URL, meta: Metadata) -> Metadata? {
        // A generic pack's whole-image poster is never an inferred Petdex
        // sheet, even at exactly 768:936. Do not rewrite or flip its source.
        guard meta.actionPack == nil else { return nil }
        guard let source = CGImageSourceCreateWithURL(file as CFURL, nil),
              let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any] else { return nil }
        let shaped = packShaped(props)
        let lv = meta.layoutVersion ?? 1
        var fresh = meta
        var changed = false
        if meta.sourceKind == ImportKind.singleImage.rawValue {
            if !shaped {
                // 245 wrote layout 3 for every single image, including photos.
                if lv >= 3 {
                    fresh.layoutVersion = 1
                    fresh.variants = 1
                    fresh.selectedVariant = 0
                    changed = true
                }
            } else if lv != 3 {
                fresh.layoutVersion = 3
                fresh.variants = 1
                fresh.selectedVariant = 0
                changed = true
            }
        } else if meta.sourceKind == ImportKind.petdex8x9.rawValue {
            // The old 72-outer-pet pack cut each 96x104 frame into 12x11
            // pieces. A single character sheet is one animation instead.
            guard shaped else { return nil }
            fresh.sourceKind = ImportKind.singleImage.rawValue
            fresh.layoutVersion = 3
            fresh.variants = 1
            fresh.selectedVariant = 0
            changed = true
        } else {
            return nil
        }
        guard changed, let data = try? boundedData(file, limit: maxInputBytes) else { return nil }
        return commitSheet(file, metaFile, image: data, meta: fresh)
    }

    private static func commitSheet(_ file: URL, _ metaFile: URL, image: Data, meta: Metadata) -> Metadata? {
        guard let json = try? JSONEncoder().encode(meta) else { return nil }
        if file == MiniSightPetFile.url {
            guard (try? replaceCurrent(image, json: json, keepBackup: true)) != nil else { return nil }
            try? Data("\(meta.selectedVariant ?? 0)".utf8)
                .write(to: MiniSightPetFile.directory.appendingPathComponent("variant"), options: .atomic)
        } else {
            guard (try? write(image, to: file)) != nil, (try? write(json, to: metaFile)) != nil else { return nil }
        }
        return meta
    }

    /// Bootstrap only a genuinely empty selection. Existing/corrupt legacy
    /// pairs remain untouched; runtimes may render the separate fallback copy.
    @discardableResult
    static func ensureDefaultIfAbsent() throws -> Bool {
        let data = try MiniSightDefaultAssets.stageFallback()
        let fm = FileManager.default
        for file in [MiniSightPetFile.url, metadataURL] {
            if fm.fileExists(atPath: file.path) || (try? fm.destinationOfSymbolicLink(atPath: file.path)) != nil { return false }
        }
        var meta = Metadata(id: MiniSightDefaultAssets.id, title: MiniSightDefaultAssets.title,
                            sourceKind: ImportKind.singleImage.rawValue, bytes: data.count,
                            sha256: digest(data), revision: UUID().uuidString,
                            createdAt: Date().timeIntervalSince1970)
        meta.layoutVersion = 3; meta.variants = 1; meta.selectedVariant = 0
        try verify(data, metadata: meta)
        let json = try JSONEncoder().encode(meta)
        var wroteImage = false
        do {
            try data.write(to: MiniSightPetFile.url, options: .withoutOverwriting); wroteImage = true
            try json.write(to: metadataURL, options: .withoutOverwriting)
            guard try boundedData(MiniSightPetFile.url, limit: maxStoredBytes) == data,
                  try metadata(at: metadataURL) == meta else { throw Failure.verification }
            changed()
            return true
        } catch {
            // Never erase another writer's bytes or an already-existing user pair.
            if wroteImage, (try? boundedData(MiniSightPetFile.url, limit: maxStoredBytes)) == data {
                try? fm.removeItem(at: MiniSightPetFile.url)
            }
            if (try? boundedData(metadataURL, limit: 16 * 1024)) == json { try? fm.removeItem(at: metadataURL) }
            throw error
        }
    }

    /// Explicit user choice only; existing selection is backed up unchanged.
    static func activateDefault() throws {
        let data = try MiniSightDefaultAssets.stageFallback()
        var meta = Metadata(id: MiniSightDefaultAssets.id, title: MiniSightDefaultAssets.title,
                            sourceKind: ImportKind.singleImage.rawValue, bytes: data.count,
                            sha256: digest(data), revision: UUID().uuidString,
                            createdAt: Date().timeIntervalSince1970)
        meta.layoutVersion = 3; meta.variants = 1; meta.selectedVariant = 0
        try verify(data, metadata: meta)
        try replaceCurrent(data, json: JSONEncoder().encode(meta), keepBackup: true)
        changed()
    }

    static func snapshot() throws -> Snapshot {
        _ = try? ensureDefaultIfAbsent()
        let fm = FileManager.default
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        let files = try fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: [.fileSizeKey, .isRegularFileKey])
        let imageFiles = files.filter { ["png", "jpg", "jpeg", "heic", "heif", "webp"].contains($0.pathExtension.lowercased()) }
        guard imageFiles.count <= 500 else { throw Failure.tooLarge }
        var items: [Item] = []
        var migrated = false
        for file in imageFiles.sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) {
            var meta = try? metadata(at: sidecar(file))
            if let current = meta,
               let fresh = migrateSheet(file: file, metaFile: sidecar(file), meta: current) {
                meta = fresh
                migrated = true
            }
            if let checked = meta, checked.actionPack != nil {
                // A removed/broken optional pack is not a selectable costume.
                guard (try? verifyAction(checked)) != nil else { continue }
            }
            let bytes = (try? file.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
            let poseSheet = meta?.sourceKind == ImportKind.singleImage.rawValue && (meta?.variants ?? 1) == 72
            if meta?.sourceKind == ImportKind.petdex8x9.rawValue || poseSheet {
                for v in 0..<72 {
                    items.append(Item(name: file.lastPathComponent,
                                      title: "\(meta?.title ?? "图集") · \(v + 1)",
                                      bytes: bytes, variant: v, metadata: meta, preview: nil))
                }
            } else {
                let title = meta?.title ?? file.lastPathComponent
                let lossy = meta?.sourceKind == ImportKind.singleImage.rawValue && (meta?.layoutVersion ?? 1) == 2
                items.append(Item(name: file.lastPathComponent,
                                  title: lossy ? "\(title)（旧版已压缩，请重新添加）" : title,
                                  bytes: bytes, variant: 0, metadata: meta, preview: nil))
            }
        }
        var currentMeta = try? metadata(at: metadataURL)
        if let current = currentMeta,
           let fresh = migrateSheet(file: MiniSightPetFile.url, metaFile: metadataURL, meta: current) {
            currentMeta = fresh
            migrated = true
        }
        if migrated {
            DispatchQueue.main.async { publishChange() }
        }
        let currentID = currentMeta.map { "\($0.id)#\($0.selectedVariant ?? 0)" }
        let backup = MiniSightPetFile.directory.appendingPathComponent("pet.backup.png")
        return Snapshot(items: items, currentID: currentID, canRestore: fm.fileExists(atPath: backup.path))
    }
    private static func write(_ data: Data, to file: URL) throws {
        try data.write(to: file, options: .atomic)
        guard try boundedData(file, limit: maxInputBytes) == data else { throw Failure.verification }
    }
    private static func optionalData(_ file: URL, limit: Int) throws -> Data? {
        FileManager.default.fileExists(atPath: file.path) ? try boundedData(file, limit: limit) : nil
    }
    private static func put(_ data: Data?, at file: URL) throws {
        if let data { try write(data, to: file) }
        else if FileManager.default.fileExists(atPath: file.path) { try FileManager.default.removeItem(at: file) }
    }
    private static func assetURL(_ name: String) throws -> URL {
        guard !name.isEmpty, name == (name as NSString).lastPathComponent, !name.contains("..") else { throw Failure.unreadable }
        return dir.appendingPathComponent(name)
    }

    static func importData(_ data: Data, kind: ImportKind, title: String,
                           operation: MiniSightAssetOperation) throws -> Item {
        guard data.count <= maxInputBytes else { throw Failure.tooLarge }
        // Only a positively identified GIF takes the generic path. Static
        // and known Petdex inputs continue through the unchanged old pipeline.
        if let source = CGImageSourceCreateWithData(data as CFData, [kCGImageSourceShouldCache: false] as CFDictionary),
           CGImageSourceGetType(source) as String? == "com.compuserve.gif" {
            guard !kind.wardrobe else { throw Failure.format }
            let staged = try MiniSightActionImport.temporary()
            defer { try? FileManager.default.removeItem(at: staged) }
            let id = try MiniSightActionImport.stageGIF(data, to: staged, operation: operation)
            return try commitAction(staged, id: id, title: title, operation: operation)
        }
        let (png, meta) = try prepare(data, kind: kind, title: title, operation: operation)
        try operation.check()
        let file = dir.appendingPathComponent(meta.id + ".png")
        let json = try JSONEncoder().encode(meta)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try operation.beginCommit()
        do {
            try write(png, to: file)
            try write(json, to: sidecar(file))
            try verify(try boundedData(file, limit: maxStoredBytes), metadata: metadata(at: sidecar(file)))
            changed()
            return Item(name: file.lastPathComponent, title: meta.title, bytes: png.count, variant: 0, metadata: meta, preview: nil)
        } catch {
            // Cleanup failures are surfaced; a partial record is never a usable atlas.
            do { try put(nil, at: file); try put(nil, at: sidecar(file)) }
            catch { throw Failure.rollback }
            throw error
        }
    }

    static func importActionDirectory(_ root: URL, title: String,
                                      operation: MiniSightAssetOperation) throws -> Item {
        let access = root.startAccessingSecurityScopedResource()
        let website = FileManager.default.fileExists(atPath: root.appendingPathComponent("originals/model.json").path)
        if access { root.stopAccessingSecurityScopedResource() }
        if website { return try MSWebsiteModel.importFolder(root, operation: operation) }
        let staged = try MiniSightActionImport.temporary()
        defer { try? FileManager.default.removeItem(at: staged) }
        let id = try MiniSightActionImport.stageDirectory(root, to: staged, operation: operation)
        return try commitAction(staged, id: id, title: title, operation: operation)
    }

    static func commitAction(_ staged: URL, id: String, title: String,
                                     operation: MiniSightAssetOperation) throws -> Item {
        let manifest = try MiniSightActionImport.validate(staged, operation: operation)
        guard manifest.id == id else { throw Failure.verification }
        let poster = try MiniSightActionImport.poster(staged, manifest: manifest)
        // Immutable poster.png is NORMAL ImageIO orientation. Only the legacy
        // catalog/pet.png copy uses the existing vertically inverted convention.
        try MiniSightActionImport.save(poster, root: staged, path: "poster.png")
        guard let png = flippedPNG(poster) else { throw Failure.verification }
        var meta = Metadata(id: id, title: String(title.prefix(100)), sourceKind: ImportKind.singleImage.rawValue,
                            bytes: png.count, sha256: digest(png), revision: UUID().uuidString,
                            createdAt: Date().timeIntervalSince1970)
        meta.layoutVersion = 1; meta.variants = 1; meta.selectedVariant = 0
        meta.actionPack = "actionpacks/\(id)/actions.json"
        try verify(png, metadata: meta)
        let json = try JSONEncoder().encode(meta)
        let fm = FileManager.default
        let packs = MiniSightPetFile.directory.appendingPathComponent("actionpacks", isDirectory: true)
        let final = packs.appendingPathComponent(id, isDirectory: true)
        let file = dir.appendingPathComponent(id + ".png")
        try fm.createDirectory(at: packs, withIntermediateDirectories: true)
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        for root in [packs, dir] {
            let info = try root.resourceValues(forKeys: [.isSymbolicLinkKey, .isDirectoryKey])
            guard info.isSymbolicLink != true, info.isDirectory == true else { throw Failure.verification }
        }
        guard !fm.fileExists(atPath: final.path), !fm.fileExists(atPath: file.path),
              !fm.fileExists(atPath: sidecar(file).path) else { throw Failure.verification }
        try operation.beginCommit()
        var installed = false
        do {
            try fm.moveItem(at: staged, to: final); installed = true
            try write(png, to: file)
            try write(json, to: sidecar(file)) // Catalog commit marker LAST.
            try verify(try boundedData(file, limit: maxStoredBytes), metadata: metadata(at: sidecar(file)))
            changed()
            return Item(name: file.lastPathComponent, title: meta.title, bytes: png.count, variant: 0, metadata: meta, preview: nil)
        } catch {
            do {
                try put(nil, at: file); try put(nil, at: sidecar(file))
                if installed { try fm.removeItem(at: final) }
            } catch { throw Failure.rollback }
            throw error
        }
    }

    private static func verifyAction(_ meta: Metadata) throws {
        guard let path = meta.actionPack else { return }
        guard meta.valid, MiniSightActionImport.validReference(path, id: meta.id) else { throw Failure.verification }
        let root = MiniSightPetFile.directory.appendingPathComponent(path).deletingLastPathComponent()
        // Validate through the containing directory too, rejecting replaced
        // actionpacks/<id> symlinks before any decoder receives a path.
        _ = try MiniSightActionImport.read(MiniSightPetFile.directory, path, limit: MiniSightActionImport.manifestLimit)
        let manifest = try MiniSightActionImport.validate(root, operation: MiniSightAssetOperation())
        guard manifest.id == meta.id else { throw Failure.verification }
        _ = try MiniSightActionImport.poster(root, manifest: manifest)
    }

    /// Fail closed if ANY marker is unreadable: a leaked orphan is preferable
    /// to deleting a live/backup resource. Catalog removal alone never switches.
    private static func collectActionPacks() {
        let fm = FileManager.default
        do {
            var markers = try fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)
                .filter { $0.pathExtension == "json" }
            markers += [metadataURL, MiniSightPetFile.directory.appendingPathComponent("pet.backup.json")]
            var retained = Set<UUID>()
            for marker in markers where fm.fileExists(atPath: marker.path) {
                let meta = try JSONDecoder().decode(Metadata.self, from: boundedData(marker, limit: 16 * 1024))
                if let path = meta.actionPack {
                    guard MiniSightActionImport.validReference(path, id: meta.id), let id = UUID(uuidString: meta.id) else { return }
                    retained.insert(id)
                }
            }
            let packs = MiniSightPetFile.directory.appendingPathComponent("actionpacks", isDirectory: true)
            let values = try packs.resourceValues(forKeys: [.isSymbolicLinkKey, .isDirectoryKey])
            guard values.isSymbolicLink != true, values.isDirectory == true else { return }
            for pack in try fm.contentsOfDirectory(at: packs, includingPropertiesForKeys: [.isSymbolicLinkKey, .isDirectoryKey]) {
                guard let id = UUID(uuidString: pack.lastPathComponent), !retained.contains(id) else { continue }
                let info = try pack.resourceValues(forKeys: [.isSymbolicLinkKey, .isDirectoryKey])
                guard info.isSymbolicLink != true, info.isDirectory == true else { continue }
                try fm.removeItem(at: pack)
            }
        } catch { /* No guessing around damaged old metadata. */ }
    }
    private static func changed() { DispatchQueue.main.async { publishChange() } }

    static func activate(_ item: Item) throws {
        let file = try assetURL(item.name)
        let meta = try metadata(at: sidecar(file))
        let data = try boundedData(file, limit: maxStoredBytes)
        try verify(data, metadata: meta)
        try verifyAction(meta)
        var selected = meta
        selected.selectedVariant = item.variant
        selected.revision = UUID().uuidString
        try verify(data, metadata: selected)
        try replaceCurrent(data, json: JSONEncoder().encode(selected), keepBackup: true)
        try? Data("\(item.variant)".utf8).write(to: MiniSightPetFile.directory.appendingPathComponent("variant"), options: .atomic)
        collectActionPacks(); changed()
    }

    /// Backup first, then image, then JSON manifest (commit marker). If any step
    /// fails restore the exact old pair. Readers should keep their last good
    /// image when image/json revisions momentarily mismatch.
    private static func replaceCurrent(_ data: Data, json: Data?, keepBackup: Bool) throws {
        let image = MiniSightPetFile.url
        let oldImage = try optionalData(image, limit: maxInputBytes)
        let oldJSON = try optionalData(metadataURL, limit: 16 * 1024)
        let backupImage = MiniSightPetFile.directory.appendingPathComponent("pet.backup.png")
        let backupJSON = MiniSightPetFile.directory.appendingPathComponent("pet.backup.json")
        let previousBackupImage = try optionalData(backupImage, limit: maxInputBytes)
        let previousBackupJSON = try optionalData(backupJSON, limit: 16 * 1024)
        do {
            if keepBackup, let oldImage {
                try write(oldImage, to: backupImage)
                try put(oldJSON, at: backupJSON)
            }
            try write(data, to: image)
            try put(json, at: metadataURL)
            if let json {
                let meta = try JSONDecoder().decode(Metadata.self, from: json)
                try verify(try boundedData(image, limit: maxStoredBytes), metadata: meta)
                guard try metadata(at: metadataURL) == meta else { throw Failure.verification }
            }
        } catch {
            do {
                try put(oldImage, at: image); try put(oldJSON, at: metadataURL)
                try put(previousBackupImage, at: backupImage); try put(previousBackupJSON, at: backupJSON)
            }
            catch { throw Failure.rollback }
            throw error
        }
    }

    static func restorePrevious() throws {
        let image = MiniSightPetFile.directory.appendingPathComponent("pet.backup.png")
        let jsonURL = MiniSightPetFile.directory.appendingPathComponent("pet.backup.json")
        let data = try boundedData(image, limit: maxInputBytes)
        let json = try optionalData(jsonURL, limit: 16 * 1024)
        let meta = try json.map { try JSONDecoder().decode(Metadata.self, from: $0) }
        if let meta { try verify(data, metadata: meta); try verifyAction(meta) }
        // Old metadata-free bytes are deliberately restored unchanged.
        try replaceCurrent(data, json: json, keepBackup: true)
        try? Data("\(meta?.selectedVariant ?? 0)".utf8)
            .write(to: MiniSightPetFile.directory.appendingPathComponent("variant"), options: .atomic)
        collectActionPacks(); changed()
    }

    static func delete(_ item: Item) throws {
        let file = try assetURL(item.name)
        let fm = FileManager.default
        // Deleting a catalog record does NOT erase pet.png or silently switch.
        // The active image is an independent verified copy and remains usable.
        let image = try optionalData(file, limit: maxInputBytes)
        let json = try optionalData(sidecar(file), limit: 16 * 1024)
        do {
            try put(nil, at: file); try put(nil, at: sidecar(file))
            guard !fm.fileExists(atPath: file.path), !fm.fileExists(atPath: sidecar(file).path) else { throw Failure.verification }
            collectActionPacks(); changed()
        } catch {
            do { try put(image, at: file); try put(json, at: sidecar(file)) }
            catch { throw Failure.rollback }
            throw error
        }
    }

    static func stage(data: Data, operation: MiniSightAssetOperation) throws -> URL {
        try operation.check()
        guard !data.isEmpty, data.count <= maxInputBytes else { throw Failure.tooLarge }
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("minisight-source-" + UUID().uuidString)
        try data.write(to: file, options: .atomic)
        guard try boundedData(file, limit: maxInputBytes) == data else {
            try? FileManager.default.removeItem(at: file); throw Failure.verification
        }
        return file
    }
    static func stage(file source: URL, operation: MiniSightAssetOperation) throws -> URL {
        try operation.check()
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("minisight-source-" + UUID().uuidString)
        guard FileManager.default.createFile(atPath: file.path, contents: nil) else { throw Failure.verification }
        do {
            let input = try FileHandle(forReadingFrom: source)
            let output = try FileHandle(forWritingTo: file)
            defer { try? input.close(); try? output.close() }
            var count = 0
            while let chunk = try input.read(upToCount: 64 * 1024), !chunk.isEmpty {
                try operation.check()
                guard chunk.count <= maxInputBytes - count else { throw Failure.tooLarge }
                try output.write(contentsOf: chunk)
                count += chunk.count
            }
            guard count > 0 else { throw Failure.unreadable }
            _ = try boundedData(file, limit: maxInputBytes)
            return file
        } catch { try? FileManager.default.removeItem(at: file); throw error }
    }

    static func importFile(_ file: URL, kind: ImportKind, title: String,
                           operation: MiniSightAssetOperation) throws -> Item {
        defer { try? FileManager.default.removeItem(at: file) }
        return try importData(boundedData(file, limit: maxInputBytes), kind: kind,
                              title: title, operation: operation)
    }

    /// Call on main only AFTER successful readback. Does not show/enable the pet.
    /// Plugin must subscribe to this dedicated note: settings reload intentionally
    /// does not reload resources. No show/start or renderer-flip workaround.
    static func publishChange() {
        NotificationCenter.default.post(name: didChange, object: nil)
        CFNotificationCenterPostNotification(CFNotificationCenterGetDarwinNotifyCenter(),
            CFNotificationName(resourceNotification as CFString), nil, nil, true)
    }
}

// BEGIN MINISIGHT ACTION UPGRADE COORDINATOR
/// Process lifetime, independent of SwiftUI visibility and renderer ownership.
/// Mutable scheduling state and the observer token are protected by lock; the
/// injected closures are Sendable. No file I/O or generation runs under the lock.
final class MiniSightActionUpgradeCoordinator: @unchecked Sendable {
    static let shared = MiniSightActionUpgradeCoordinator(
        schedule: { work in MiniSightAssetCatalog.io.async(execute: work) },
        attempt: {
            MSDiagEvent("assets", "start", "pending", ["source": "app", "code": 8600])
            // No bootstrap/default creation here: an absent selection is a no-op.
            guard FileManager.default.fileExists(atPath: MiniSightAssetCatalog.metadataURL.path) else {
                MSDiagEvent("assets", "finish", "skipped", ["source": "app", "code": 8602, "count": 0])
                return
            }
            do {
                // Same checked prepare/commit, exact selection recheck and rollback.
                // The catalog's serial queue also owns imports and costume changes.
                let upgraded = try MSWebsiteModel.upgradeCurrentActionsIfNeeded(operation: MiniSightAssetOperation())
                MSDiagEvent("assets", "finish", upgraded ? "ok" : "skipped",
                            ["source": "app", "code": upgraded ? 8601 : 8602, "count": upgraded ? 9 : 0])
            } catch {
                MSDiagEvent("assets", "finish", "failed", ["source": "app", "code": 8603])
            }
        })

    private let lock = NSLock()
    private let center: NotificationCenter
    private let schedule: @Sendable (@escaping @Sendable () -> Void) -> Void
    private let attempt: @Sendable () -> Void
    private var observer: NSObjectProtocol?
    private var started = false
    private var scheduled = false
    private var pending = false

    // Internal dependencies allow the real scheduling implementation to be tested
    // with a manual queue; production always supplies MiniSightAssetCatalog.io.
    init(center: NotificationCenter = .default,
         schedule: @escaping @Sendable (@escaping @Sendable () -> Void) -> Void,
         attempt: @escaping @Sendable () -> Void) {
        self.center = center; self.schedule = schedule; self.attempt = attempt
    }

    func start() {
        lock.lock()
        guard !started else { lock.unlock(); return }
        started = true
        // Register before requesting work, so the first resource change is not lost.
        observer = center.addObserver(forName: MiniSightAssetCatalog.didChange, object: nil, queue: nil) { [weak self] _ in
            self?.request()
        }
        lock.unlock()
        request()
    }

    private func request() {
        lock.lock()
        pending = true
        guard !scheduled else { lock.unlock(); return }
        scheduled = true
        lock.unlock()
        schedule { self.runNext() }
    }

    private func runNext() {
        lock.lock()
        pending = false // All requests received before this pass are coalesced.
        lock.unlock()
        attempt()
        lock.lock()
        let again = pending
        if !again { scheduled = false }
        lock.unlock()
        // Yield to already queued catalog edits. A change during an attempt gets
        // one fresh pass, never a recursive render or a timer-driven retry loop.
        // A successful commit's own notification sees the completion marker and
        // is a no-op in prepareCurrentActionUpgrade; it cannot generate twice.
        if again { schedule { self.runNext() } }
    }

    deinit {
        if let observer { center.removeObserver(observer) }
    }
}
// END MINISIGHT ACTION UPGRADE COORDINATOR

// MARK: - Generic action package import (Foundation / ImageIO; no renderer dependency)
enum MiniSightActionImport {
    static let roles: Set<String> = ["idle", "idleAlt", "tap", "drag", "shakeSoft", "shakeHard",
        "flight", "land", "walkLeft", "walkRight", "jump", "sleep", "wake", "music"]
    static let manifestLimit = 1024 * 1024
    static let totalLimit = 128 * 1024 * 1024
    enum Invalid: LocalizedError {
        case package, path, limits, image, timing, aspect
        var errorDescription: String? {
            switch self {
            case .package: return "动作包需选择含 actions.json 的文件夹；schema=1，角色显式指定且至少有一个 idle。"
            case .path: return "动作包路径无效、文件缺失或含符号链接；只允许包内相对路径。"
            case .limits: return "动作包超限：JSON 1 MiB、64 动作、每动作 600 帧、共 6000 帧；单文件 24 MiB、总计 128 MiB。"
            case .image: return "动作源仅支持可解码 PNG/JPEG/GIF/APNG，每边 ≤4096、≤800 万像素；帧索引和裁切范围必须有效。"
            case .timing: return "帧时长须为 0.02–10 秒、单动作 ≤120 秒；GIF 超限时拒绝导入，不改写原始帧时长。"
            case .aspect: return "动作帧的逻辑画布宽高比必须一致；请在 JSON 显式给出裁切 rect，不会猜测图集含义。"
            }
        }
    }
    struct Manifest: Codable {
        var schema: Int
        var id: String
        var clips: [Clip]
    }
    struct Clip: Codable {
        var id: String
        var role: String
        var frames: [Frame]
        var category: String? = nil
    }
    struct Frame: Codable {
        var file: String
        var index: Int
        var duration: Double
        var rect: [Double]? = nil
    }
    static func validReference(_ path: String, id: String) -> Bool {
        id.utf8.count == 36 && UUID(uuidString: id)?.uuidString.lowercased() == id.lowercased() &&
            path == "actionpacks/\(id)/actions.json"
    }
    static func safePath(_ path: String) -> Bool {
        guard !path.isEmpty, path.utf8.count <= 512,
              !path.contains("\\"), !path.contains(":"), !path.contains("%"),
              path.rangeOfCharacter(from: .controlCharacters) == nil else { return false }
        let parts = path.split(separator: "/", omittingEmptySubsequences: false)
        return parts.count <= 16 && parts.allSatisfy { !$0.isEmpty && $0 != "." && $0 != ".." && $0.utf8.count <= 255 }
    }
    /// openat + O_NOFOLLOW for EVERY component: checking only the final URL
    /// would still permit an intermediate symlink or a check/read race.
    static func read(_ root: URL, _ path: String, limit: Int) throws -> Data {
        guard root.isFileURL, safePath(path) else { throw Invalid.path }
        var directory = open(root.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW)
        guard directory >= 0 else { throw Invalid.path }
        defer { close(directory) }
        let parts = path.split(separator: "/").map(String.init)
        for part in parts.dropLast() {
            let next = openat(directory, part, O_RDONLY | O_DIRECTORY | O_NOFOLLOW)
            guard next >= 0 else { throw Invalid.path }
            close(directory); directory = next
        }
        let fd = openat(directory, parts.last!, O_RDONLY | O_NOFOLLOW | O_NONBLOCK)
        guard fd >= 0 else { throw Invalid.path }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? handle.close() }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & mode_t(S_IFMT) == mode_t(S_IFREG),
              info.st_size > 0, info.st_size <= Int64(limit) else { throw Invalid.limits }
        let data = try MiniSightAssetCatalog.boundedData(handle, limit: limit)
        var after = stat()
        guard fstat(fd, &after) == 0, info.st_dev == after.st_dev, info.st_ino == after.st_ino,
              info.st_size == after.st_size, data.count == Int(info.st_size),
              info.st_mtimespec.tv_sec == after.st_mtimespec.tv_sec,
              info.st_mtimespec.tv_nsec == after.st_mtimespec.tv_nsec,
              info.st_ctimespec.tv_sec == after.st_ctimespec.tv_sec,
              info.st_ctimespec.tv_nsec == after.st_ctimespec.tv_nsec else { throw Invalid.path }
        return data
    }
    static func structure(_ manifest: Manifest) throws {
        guard manifest.schema == 1, UUID(uuidString: manifest.id) != nil,
              !manifest.clips.isEmpty, manifest.clips.count <= 64,
              manifest.clips.contains(where: { $0.role == "idle" }) else { throw Invalid.package }
        var identifiers = Set<String>(), total = 0
        for clip in manifest.clips {
            guard let first = clip.id.utf8.first, clip.id.utf8.count <= 64,
                  (48...57).contains(first) || (65...90).contains(first) || (97...122).contains(first),
                  clip.id.utf8.allSatisfy({ (48...57).contains($0) || (65...90).contains($0) ||
                      (97...122).contains($0) || $0 == 45 || $0 == 95 }),
                  identifiers.insert(clip.id).inserted, roles.contains(clip.role) else { throw Invalid.package }
            guard !clip.frames.isEmpty, clip.frames.count <= 600 else { throw Invalid.limits }
            if let category = clip.category {
                guard ["micro", "play", "food", "seasonal", "social"].contains(category) else { throw Invalid.package }
            }
            total += clip.frames.count
            guard total <= 6000 else { throw Invalid.limits }
            var seconds = 0.0
            for frame in clip.frames {
                guard safePath(frame.file) else { throw Invalid.path }
                guard frame.index >= 0, frame.index < 600 else { throw Invalid.image }
                guard frame.duration.isFinite, (0.02...10).contains(frame.duration) else { throw Invalid.timing }
                seconds += frame.duration
                if let r = frame.rect {
                    guard r.count == 4, r.allSatisfy({ $0.isFinite }), r[0] >= 0, r[1] >= 0,
                          r[2] > 0, r[3] > 0, r[0] + r[2] <= 1, r[1] + r[3] <= 1 else { throw Invalid.image }
                }
            }
            guard seconds <= 120.0 + 1e-9 else { throw Invalid.timing }
        }
    }
    /// Bound nesting and reject duplicate keys before Codable can discard
    /// ambiguity. This is syntax preflight only; no imported code is executed.
    static func envelope(_ data: Data) throws {
        let bytes = [UInt8](data)
        var stack: [(kind: UInt8, keys: Set<String>)] = []
        var i = 0
        while i < bytes.count {
            let c = bytes[i]
            if c == 34 {
                let start = i
                i += 1
                while i < bytes.count && bytes[i] != 34 {
                    if bytes[i] == 92 { i += 1 }
                    i += 1
                }
                guard i < bytes.count else { throw Invalid.package }
                var after = i + 1
                while after < bytes.count && [9, 10, 13, 32].contains(bytes[after]) { after += 1 }
                if stack.last?.kind == 123, after < bytes.count, bytes[after] == 58 {
                    guard let key = try JSONSerialization.jsonObject(with: Data(bytes[start...i]), options: .fragmentsAllowed) as? String,
                          stack[stack.count - 1].keys.insert(key).inserted else { throw Invalid.package }
                }
            } else if c == 123 || c == 91 {
                guard stack.count < 8 else { throw Invalid.package }
                stack.append((c, []))
            } else if c == 125 || c == 93 {
                guard let last = stack.popLast(), last.kind == (c == 125 ? 123 : 91) else { throw Invalid.package }
            }
            i += 1
        }
        guard stack.isEmpty else { throw Invalid.package }
    }
    static func parse(_ data: Data) throws -> Manifest {
        guard data.count <= manifestLimit else { throw Invalid.limits }
        try envelope(data)
        guard let object = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              Set(object.keys) == ["schema", "id", "clips"],
              let clips = object["clips"] as? [[String: Any]] else { throw Invalid.package }
        for clip in clips {
            let keys = Set(clip.keys)
            guard keys == ["id", "role", "frames"] || keys == ["id", "role", "frames", "category"],
                  !(clip["category"] is NSNull), let frames = clip["frames"] as? [[String: Any]] else { throw Invalid.package }
            for frame in frames {
                let keys = Set(frame.keys)
                guard keys == ["file", "index", "duration"] || keys == ["file", "index", "duration", "rect"],
                      !(frame["rect"] is NSNull) else { throw Invalid.package }
            }
        }
        let result: Manifest
        do { result = try JSONDecoder().decode(Manifest.self, from: data) }
        catch { throw Invalid.package }
        try structure(result)
        return result
    }
    static func source(_ data: Data) throws -> CGImageSource {
        guard let source = CGImageSourceCreateWithData(data as CFData,
                [kCGImageSourceShouldCache: false] as CFDictionary),
              let type = CGImageSourceGetType(source) as String?,
              ["public.png", "public.jpeg", "com.compuserve.gif"].contains(type),
              CGImageSourceGetCount(source) > 0, CGImageSourceGetCount(source) <= 600,
              CGImageSourceGetStatus(source) == .statusComplete,
              type != "public.jpeg" || CGImageSourceGetCount(source) == 1 else { throw Invalid.image }
        return source
    }
    static func dimensions(_ source: CGImageSource, index: Int) throws -> (Int, Int) {
        guard index >= 0, index < CGImageSourceGetCount(source),
              let p = CGImageSourceCopyPropertiesAtIndex(source, index, nil) as? [CFString: Any],
              let w = (p[kCGImagePropertyPixelWidth] as? NSNumber)?.intValue,
              let h = (p[kCGImagePropertyPixelHeight] as? NSNumber)?.intValue,
              w > 0, h > 0, w <= 4096, h <= 4096, Int64(w) * Int64(h) <= 8_000_000,
              CGImageSourceGetStatusAtIndex(source, index) == .statusComplete else { throw Invalid.image }
        let orientation = (p[kCGImagePropertyOrientation] as? NSNumber)?.intValue ?? 1
        guard (1...8).contains(orientation) else { throw Invalid.image }
        return (5...8).contains(orientation) ? (h, w) : (w, h)
    }
    static func orientedRect(_ frame: Frame, source: CGImageSource) -> [Double] {
        let r = frame.rect ?? [0, 0, 1, 1]
        let p = CGImageSourceCopyPropertiesAtIndex(source, frame.index, nil) as? [CFString: Any]
        let orientation = (p?[kCGImagePropertyOrientation] as? NSNumber)?.intValue ?? 1
        let x = r[0], y = r[1], w = r[2], h = r[3]
        switch orientation {
        case 2: return [1-x-w, y, w, h]
        case 3: return [1-x-w, 1-y-h, w, h]
        case 4: return [x, 1-y-h, w, h]
        case 5: return [y, x, h, w]
        case 6: return [1-y-h, x, h, w]
        case 7: return [1-y-h, 1-x-w, h, w]
        case 8: return [y, 1-x-w, h, w]
        default: return r
        }
    }
    static func frameAspect(_ frame: Frame, source: CGImageSource) throws -> Double {
        let (w, h) = try dimensions(source, index: frame.index)
        let r = orientedRect(frame, source: source)
        let cw = Double(w) * r[2], ch = Double(h) * r[3]
        guard cw >= 1, ch >= 1 else { throw Invalid.image }
        let aspect = cw / ch
        guard aspect.isFinite, aspect > 0 else { throw Invalid.image }
        return aspect
    }
    static func decode(_ source: CGImageSource, frame: Frame) throws -> CGImage {
        _ = try dimensions(source, index: frame.index)
        let options: [CFString: Any] = [kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true, kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceShouldCache: false, kCGImageSourceThumbnailMaxPixelSize: 384]
        guard let image = CGImageSourceCreateThumbnailAtIndex(source, frame.index, options as CFDictionary),
              image.width <= 384, image.height <= 384 else { throw Invalid.image }
        guard frame.rect != nil else { return image }
        let r = orientedRect(frame, source: source)
        let ratio = try frameAspect(frame, source: source)
        let w = max(1, Int((ratio >= 1 ? 384 : 384 * ratio).rounded()))
        let h = max(1, Int((ratio >= 1 ? 384 / ratio : 384).rounded()))
        guard let context = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8,
                bytesPerRow: w * 4, space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { throw Invalid.image }
        let fullW = Double(w) / r[2], fullH = Double(h) / r[3]
        guard fullW.isFinite, fullH.isFinite else { throw Invalid.image }
        context.interpolationQuality = .high
        context.draw(image, in: CGRect(x: -r[0] * fullW, y: -(1-r[1]-r[3]) * fullH, width: fullW, height: fullH))
        guard let cropped = context.makeImage() else { throw Invalid.image }
        return cropped
    }
    /// Every referenced index is actually decoded, one <=384px frame at a
    /// time, not merely tested for existence. Never build an animated UIImage.
    static func validate(_ root: URL, operation: MiniSightAssetOperation) throws -> Manifest {
        let manifestData = try read(root, "actions.json", limit: manifestLimit)
        let manifest = try parse(manifestData)
        let groups = Dictionary(grouping: manifest.clips.flatMap(\.frames), by: \.file)
        var bytes = manifestData.count
        var sourceFrames = 0
        let idle = manifest.clips.first(where: { $0.role == "idle" })!.frames[0]
        let aspect: Double = try autoreleasepool {
            let imageSource = try source(read(root, idle.file, limit: MiniSightAssetCatalog.maxInputBytes))
            return try frameAspect(idle, source: imageSource)
        }
        for path in groups.keys.sorted() {
            try operation.check()
            try autoreleasepool {
                let data = try read(root, path, limit: MiniSightAssetCatalog.maxInputBytes)
                bytes += data.count
                guard bytes <= totalLimit else { throw Invalid.limits }
                let imageSource = try source(data)
                sourceFrames += CGImageSourceGetCount(imageSource)
                guard sourceFrames <= 6000 else { throw Invalid.limits }
                for index in 0..<CGImageSourceGetCount(imageSource) {
                    try operation.check()
                    _ = try dimensions(imageSource, index: index)
                }
                for frame in groups[path]! {
                    try operation.check()
                    let ratio = try frameAspect(frame, source: imageSource)
                    guard abs(ratio / aspect - 1) <= 1e-6 else { throw Invalid.aspect }
                    try autoreleasepool { _ = try decode(imageSource, frame: frame) }
                }
            }
        }
        return manifest
    }
    static func poster(_ root: URL, manifest: Manifest) throws -> Data {
        guard let frame = manifest.clips.first(where: { $0.role == "idle" })?.frames.first else { throw Invalid.package }
        let imageSource = try source(read(root, frame.file, limit: MiniSightAssetCatalog.maxInputBytes))
        let image = try decode(imageSource, frame: frame)
        let output = NSMutableData()
        guard let writer = CGImageDestinationCreateWithData(output, UTType.png.identifier as CFString, 1, nil) else { throw Invalid.image }
        CGImageDestinationAddImage(writer, image, nil)
        guard CGImageDestinationFinalize(writer) else { throw Invalid.image }
        return output as Data
    }
    static func temporary() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("minisight-actions-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false)
        return url
    }
    static func save(_ data: Data, root: URL, path: String) throws {
        guard safePath(path) else { throw Invalid.path }
        let file = root.appendingPathComponent(path)
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try data.write(to: file, options: .atomic)
        guard try read(root, path, limit: max(manifestLimit, data.count)) == data else { throw MiniSightAssetCatalog.Failure.verification }
    }
    /// Selected folder access is held throughout NSFileCoordinator copying.
    /// Later validation/commit reads ONLY the app-owned temporary snapshot.
    static func stageDirectory(_ selected: URL, to staged: URL, operation: MiniSightAssetOperation) throws -> String {
        guard selected.isFileURL else { throw Invalid.path }
        let scoped = selected.startAccessingSecurityScopedResource()
        defer { if scoped { selected.stopAccessingSecurityScopedResource() } }
        var coordinationError: NSError?
        var result: Result<String, Error> = .failure(Invalid.path)
        NSFileCoordinator(filePresenter: nil).coordinate(readingItemAt: selected, options: [], error: &coordinationError) { root in
            result = Result {
                try operation.check()
                let original = try read(root, "actions.json", limit: manifestLimit)
                var manifest = try parse(original)
                let id = UUID().uuidString
                var bytes = original.count
                for path in Set(manifest.clips.flatMap(\.frames).map(\.file)).sorted() {
                    try operation.check()
                    let data = try read(root, path, limit: MiniSightAssetCatalog.maxInputBytes)
                    bytes += data.count
                    guard bytes <= totalLimit else { throw Invalid.limits }
                    try save(data, root: staged, path: "resources/" + path)
                }
                try save(original, root: staged, path: "original-actions.json")
                manifest.id = id
                for ci in manifest.clips.indices {
                    for fi in manifest.clips[ci].frames.indices {
                        manifest.clips[ci].frames[fi].file = "resources/" + manifest.clips[ci].frames[fi].file
                    }
                }
                try save(JSONEncoder().encode(manifest), root: staged, path: "actions.json")
                return id
            }
        }
        if let coordinationError { throw coordinationError }
        return try result.get()
    }
    static func stageGIF(_ data: Data, to staged: URL, operation: MiniSightAssetOperation) throws -> String {
        try operation.check()
        guard data.count <= MiniSightAssetCatalog.maxInputBytes else { throw Invalid.limits }
        let imageSource = try source(data)
        guard CGImageSourceGetType(imageSource) as String? == "com.compuserve.gif",
              CGImageSourceGetCount(imageSource) <= 600 else { throw Invalid.image }
        var frames: [Frame] = []
        for index in 0..<CGImageSourceGetCount(imageSource) {
            try operation.check()
            _ = try dimensions(imageSource, index: index)
            let properties = CGImageSourceCopyPropertiesAtIndex(imageSource, index, nil) as? [CFString: Any]
            let gif = properties?[kCGImagePropertyGIFDictionary] as? [CFString: Any]
            // Do not take ImageIO's browser-clamped value in preference to
            // the original GIF delay. Missing/zero/out-of-policy delays fail.
            guard let delay = (gif?[kCGImagePropertyGIFUnclampedDelayTime] as? NSNumber) ??
                    (gif?[kCGImagePropertyGIFDelayTime] as? NSNumber) else { throw Invalid.timing }
            frames.append(Frame(file: "resources/original.gif", index: index, duration: delay.doubleValue))
        }
        let id = UUID().uuidString
        let manifest = Manifest(schema: 1, id: id, clips: [Clip(id: "idle", role: "idle", frames: frames)])
        try structure(manifest)
        try save(data, root: staged, path: "resources/original.gif")
        try save(JSONEncoder().encode(manifest), root: staged, path: "actions.json")
        return id
    }
}

/// Cancellation is accepted until the atomic catalog commit begins. A late tap
/// cannot claim cancellation after the file has already been committed.
final class MiniSightAssetOperation {
    private let lock = NSLock()
    private var cancelled = false
    private var committing = false
    private var cancellation: (() -> Void)?
    private let deadline = Date().addingTimeInterval(60)
    func check() throws {
        lock.lock(); defer { lock.unlock() }
        if cancelled { throw MiniSightAssetCatalog.Failure.cancelled }
        if !committing && Date() >= deadline { throw MiniSightAssetCatalog.Failure.timeout }
    }
    func beginCommit() throws {
        try check()
        lock.lock(); defer { lock.unlock() }
        guard !cancelled else { throw MiniSightAssetCatalog.Failure.cancelled }
        committing = true
        cancellation = nil
    }
    @discardableResult func cancel() -> Bool {
        lock.lock()
        guard !committing else { lock.unlock(); return false }
        cancelled = true
        let callback = cancellation; cancellation = nil
        lock.unlock(); callback?()
        return true
    }
    func setCancellation(_ callback: @escaping () -> Void) {
        lock.lock()
        if cancelled { lock.unlock(); callback(); return }
        cancellation = callback
        lock.unlock()
    }
}

/// Bounded disk-streaming downloader. It never builds a multi-MiB buffer or
/// decodes an image on the main thread. Status/MIME and each chunk are checked.
final class MiniSightAssetDownload: NSObject, URLSessionDataDelegate {
    private var session: URLSession?
    private var task: URLSessionDataTask?
    private var output: FileHandle?
    private var temporary: URL?
    private var count = 0
    private var finished = false
    private var deadlineWork: DispatchWorkItem?
    private let operation: MiniSightAssetOperation
    private let progress: (Int, Int64) -> Void
    private let completion: (Result<Data, Error>) -> Void
    private let queue: OperationQueue = {
        let value = OperationQueue()
        value.name = "com.openminis.minisight.asset-download"
        value.maxConcurrentOperationCount = 1
        value.qualityOfService = .utility
        return value
    }()
    private let website: Bool
    init(operation: MiniSightAssetOperation, website: Bool = false, progress: @escaping (Int, Int64) -> Void,
         completion: @escaping (Result<Data, Error>) -> Void) {
        self.website = website
        self.operation = operation; self.progress = progress; self.completion = completion
    }
    func start(_ url: URL) {
        queue.addOperation { [self] in
            do {
                try operation.check()
                let file = FileManager.default.temporaryDirectory.appendingPathComponent("minisight-" + UUID().uuidString)
                guard FileManager.default.createFile(atPath: file.path, contents: nil) else {
                    throw MiniSightAssetCatalog.Failure.verification
                }
                temporary = file
                output = try FileHandle(forWritingTo: file)
                let config = URLSessionConfiguration.ephemeral
                config.timeoutIntervalForRequest = 25
                config.timeoutIntervalForResource = 55
                config.urlCache = nil
                config.httpCookieStorage = nil
                config.httpShouldSetCookies = false
                let session = URLSession(configuration: config, delegate: self, delegateQueue: queue)
                self.session = session
                var request = URLRequest(url: url)
                guard !website || url.scheme?.lowercased() == "https" else { throw MiniSightAssetCatalog.Failure.invalidURL }
                request.setValue(website ? "application/zip, application/x-zip-compressed, application/octet-stream" : "image/png, image/jpeg, image/heic, image/heif, image/webp, image/gif", forHTTPHeaderField: "Accept")
                task = session.dataTask(with: request)
                operation.setCancellation { [weak self] in self?.cancel() }
                let work = DispatchWorkItem { [weak self] in
                    guard let self else { return }
                    self.queue.addOperation { self.finish(.failure(MiniSightAssetCatalog.Failure.timeout)) }
                }
                deadlineWork = work
                DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 60, execute: work)
                task?.resume()
            } catch { finish(.failure(error)) }
        }
    }
    private func cancel() {
        queue.addOperation { [weak self] in self?.finish(.failure(MiniSightAssetCatalog.Failure.cancelled)) }
    }
    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
                    completionHandler: @escaping (URLRequest?) -> Void) {
        guard let url = request.url,
              (try? MiniSightAssetCatalog.inputURL(url.absoluteString)) != nil,
              (!website || url.scheme?.lowercased() == "https"),
              !(response.url?.scheme == "https" && url.scheme == "http") else {
            completionHandler(nil); finish(.failure(MiniSightAssetCatalog.Failure.invalidURL)); return
        }
        completionHandler(request)
    }
    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                    completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        do {
            try operation.check()
            guard let http = response as? HTTPURLResponse else { throw MiniSightAssetCatalog.Failure.contentType }
            guard (200...299).contains(http.statusCode) else { throw MiniSightAssetCatalog.Failure.http(http.statusCode) }
            let types = website ? ["application/zip", "application/x-zip-compressed", "application/octet-stream"] : ["image/png", "image/jpeg", "image/heic", "image/heif", "image/webp", "image/gif", "application/octet-stream"]
            guard types.contains(http.mimeType?.lowercased() ?? "") else { throw MiniSightAssetCatalog.Failure.contentType }
            guard response.expectedContentLength <= Int64(MiniSightAssetCatalog.maxInputBytes) else {
                throw MiniSightAssetCatalog.Failure.tooLarge
            }
            progress(0, response.expectedContentLength)
            completionHandler(.allow)
        } catch { completionHandler(.cancel); finish(.failure(error)) }
    }
    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        guard !finished else { return }
        do {
            try operation.check()
            guard data.count <= MiniSightAssetCatalog.maxInputBytes - count else { throw MiniSightAssetCatalog.Failure.tooLarge }
            guard let output else { throw MiniSightAssetCatalog.Failure.verification }
            try output.write(contentsOf: data)
            count += data.count
            progress(count, dataTask.response?.expectedContentLength ?? -1)
        } catch { finish(.failure(error)) }
    }
    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        guard !finished else { return }
        if let error { finish(.failure(error)); return }
        do {
            try operation.check()
            try output?.close(); output = nil
            guard let temporary else { throw MiniSightAssetCatalog.Failure.verification }
            finish(.success(try MiniSightAssetCatalog.boundedData(temporary, limit: MiniSightAssetCatalog.maxInputBytes)))
        } catch { finish(.failure(error)) }
    }
    private func finish(_ result: Result<Data, Error>) {
        guard !finished else { return }
        finished = true
        deadlineWork?.cancel(); deadlineWork = nil
        task?.cancel(); task = nil
        session?.invalidateAndCancel(); session = nil
        try? output?.close(); output = nil
        if let temporary { try? FileManager.default.removeItem(at: temporary) }
        temporary = nil
        completion(result)
    }
}
