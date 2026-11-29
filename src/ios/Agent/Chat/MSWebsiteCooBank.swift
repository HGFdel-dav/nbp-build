import Foundation
import ImageIO
import CryptoKit

/// Finite source-compiled Coo 1.0.0 adapter; NOT an inference-based generic rig.
/// Its authenticated descriptor records exact skins and production-sampled clips.
/// No JavaScript, network, audio, path discovery or untrusted frame equations execute on iOS.
enum MSWebsiteCooBank {
    private typealias Pack = MiniSightActionImport
    private struct Outfit: Decodable {
        let id: String
        let clips: [Pack.Clip]
        let capabilities: [MSWebsiteModel.ActionCapability]
    }
    private struct Descriptor: Decodable {
        let adapter: String
        let outfits: [Outfit]
    }
    static let adapter = "coo-source-bank-v1"
    private static func digest(_ bytes: Data) -> String {
        SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
    }
    static func matches(_ bytes: Data) -> Bool {
        digest(bytes) == MSWebsiteCooBankIdentity.files["originals/model.json"]
    }
    static func snapshot(_ read: (String, Int) throws -> Data, stage: URL,
                         operation: MiniSightAssetOperation) throws {
        var total = 0
        for (path, hash) in MSWebsiteCooBankIdentity.files.sorted(by: { $0.key < $1.key }) {
            try operation.check()
            try autoreleasepool {
                let bytes = try read(path, path.hasSuffix(".png") ? 4194304 : Pack.manifestLimit)
                total += bytes.count
                guard total <= 32 * 1024 * 1024, digest(bytes) == hash else { throw MSWebsiteModel.Unsupported.version }
                if path.hasSuffix(".png") { try validatePNG(bytes) }
                try Pack.save(bytes, root: stage, path: "website/" + path)
            }
        }
    }
    private static func descriptor(_ stage: URL) throws -> Descriptor {
        let bytes = try Pack.read(stage, "website/originals/model.json", limit: Pack.manifestLimit)
        guard matches(bytes) else { throw MSWebsiteModel.Unsupported.version }
        let value = try JSONDecoder().decode(Descriptor.self, from: bytes)
        guard value.adapter == adapter, value.outfits.count == 4 else { throw MSWebsiteModel.Unsupported.version }
        return value
    }
    static func choices(_ data: Data) throws -> [MSWebsiteModel.OutfitChoice] {
        guard matches(data) else { throw MSWebsiteModel.Unsupported.version }
        let value = try JSONDecoder().decode(Descriptor.self, from: data)
        return value.outfits.map { .init(id: $0.id, title: "Coo · " + $0.id) }
    }
    private static func validatePNG(_ bytes: Data) throws {
        let source = try Pack.source(bytes)
        guard CGImageSourceGetType(source) as String? == "public.png", CGImageSourceGetCount(source) == 1 else { throw Pack.Invalid.image }
        let (width, height) = try Pack.dimensions(source, index: 0)
        guard width == 1920, height == 1280 else { throw Pack.Invalid.image }
        let p = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any]
        guard ((p?[kCGImagePropertyOrientation] as? NSNumber)?.intValue ?? 1) == 1 else { throw Pack.Invalid.image }
    }
    static func render(_ stage: URL, id: String, outfitID: String?, operation: MiniSightAssetOperation,
                       progress: ((MSWebsiteModel.Checkpoint) -> Void)?) throws -> String {
        try operation.check()
        let value = try descriptor(stage)
        let selected = outfitID ?? "plain"
        guard let outfit = value.outfits.first(where: { $0.id == selected }) else { throw MSWebsiteModel.Unsupported.version }
        let manifest = Pack.Manifest(schema: 1, id: id, clips: outfit.clips)
        try Pack.structure(manifest)
        let paths = Set(outfit.clips.flatMap { $0.frames.map(\.file) })
        for path in paths.sorted() {
            try operation.check()
            // Descriptor itself is pinned, but keep the copied resource authenticated
            // again at render time and bounded; no retained archive content is trusted.
            guard path.hasPrefix("frames/"), Pack.safePath(path) else { throw Pack.Invalid.path }
            let original = "originals/compiled/" + String(path.dropFirst("frames/".count))
            let bytes = try Pack.read(stage, "website/" + original, limit: 4194304)
            guard digest(bytes) == MSWebsiteCooBankIdentity.files[original] else { throw MSWebsiteModel.Unsupported.version }
            try validatePNG(bytes)
            try Pack.save(bytes, root: stage, path: path)
            // Checkpoint follows an actual atlas write (24 frames), not a synthetic
            // progress-only loop after all resources have already been copied.
            progress?(.frameWritten); try operation.check()
        }
        try Pack.save(JSONEncoder().encode(manifest), root: stage, path: "actions.json")
        let capabilities = MSWebsiteModel.Capabilities(schema: 1, adapter: adapter, outfitID: selected,
            dynamicExpressions: true, actions: outfit.capabilities, limitations: [
                "Coo 1.0.0 only: four exact mint/light skins recorded in originals/model.json; no arbitrary accessory combination, palette or dark-theme conversion.",
                "Offline finite source compilation of upstream kit/body.js and coo/coo.js; not a general website JavaScript or rig runtime.",
                "Original local legs, C-mouth, eyes and accessory hierarchy; no whale bones/face, no stage translation, tilt or squash baked into clips.",
                "No particles, shadow, sound, live gaze, arbitrary words or physics-equivalent looping; sleep/wake/land are bounded sampled clips.",
                "Music uses original dance art only; existing runtime rhythm gates remain responsible for selection and timing."
            ])
        try Pack.save(JSONEncoder().encode(capabilities), root: stage, path: "website-capabilities.json")
        return selected
    }
}
