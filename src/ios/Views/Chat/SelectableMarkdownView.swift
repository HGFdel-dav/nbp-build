import AVFoundation
import Combine
import CoreText
import Photos
import SwiftUI
import UIKit

private let imgLogger = AppLogger(category: "MinisImage")
private let attachLogger = AppLogger(category: "AttachDebug")
/// [T-ios-resign-first-responder-graph-reentry] Deferred responder-chain walks.
private let responderLogger = AppLogger(category: "MarkdownResponder")

// MARK: - minis:// URL encoding [T-minis-url-fullwidth-pipe-ios]

/// Percent-encode the path of a `minis://` destination that contains raw,
/// unencoded bytes (e.g. a filename with U+FF5C `｜`, CJK, emoji the LLM emitted
/// unencoded inside a minis:// link), returning a parseable URL (or nil if it
/// still can't be formed). Used by both the link path (SelectableMarkdownTheme)
/// and the image path (ImageAttachment), so it lives at file scope.
// [V37-PROBECLAMP] 把 SwiftUI intrinsic-size probe 的合成线段宽钳到真实内容宽。
//
// 背景: UIHostingConfiguration 做 intrinsic-size 探测时, TextKit 会合成
// lineFrag.width = 10_000_000 (10M) 的"无限宽"线段, 目的是让 attachment
// 报告自己的理想宽、供 SwiftUI 做 max-width 发现。本项目 v22 已用
// .frame(maxWidth:) 接管了发现机制, 这个 10M 哨兵值在 iOS15 上只剩
// 一个副作用: 它经 attachmentBounds → makeView 一路写进 superview.frame,
// 把 UITextView 的父容器撑到屏宽的 2~256 倍。
//
// 日志实证 (minis-2026-10-03 5.log): sv0 宽度 100000 → 1616 → 1077.67
// → 984 → 817.67, 而 v18 每帧把 tcW 抢回 358 (poll=true 106 次,
// 全部 "390.0 -> 358.0" 单向) = 两引擎以 3.6 倍速拉锯 = "终端框卡一下"。
// 连带高度欠账 167pt / 71pt → 末行被拦腰裁断 = "上下一半一半"。
//
// 关键: 正常布局时 lineFrag.width 就是真实内容宽 (358), 钳位器原样返回,
// **行为完全不变**; 只有 >= 100_000 的 probe 值才被钳到真实宽。
private func ios15ClampProbeWidth(_ proposed: CGFloat, textContainer: NSTextContainer?) -> CGFloat {
    // 非 probe: 真实布局线段, 原样返回。
    guard proposed >= 100_000 else { return proposed }
    // probe: 取 textContainer 真实宽 (探测期 container 仍保持真实宽度,
    // 只有 proposedLineFragment 被合成, 与 v28 注释里的观察一致)。
    if let tcW = textContainer?.size.width, tcW > 0, tcW < 100_000 {
        return max(1, min(tcW, proposed))
    }
    // 拿不到 container 就退回一个保守值, 绝不能让 10M 逃出去。
    return min(proposed, 390.0 - 32.0)
}

func encodeRawMinisURL(_ destination: String) -> URL? {
    let prefix = "minis://"
    guard destination.hasPrefix(prefix) else { return URL(string: destination) }
    let rest = String(destination.dropFirst(prefix.count))
    let encoded = rest.split(separator: "/", omittingEmptySubsequences: false)
        .map { percentEncodePathSegmentIdempotent(String($0)) }
        .joined(separator: "/")
    return URL(string: prefix + encoded)
}

/// Encode a single path segment idempotently: DECODE any existing percent escapes
/// first, then re-encode once. Normalizes mixed inputs (partly raw, partly
/// already-encoded, e.g. `cover%EF%BD%9C某某`) to a single clean encoding instead
/// of double-encoding the already-escaped bytes (`%EF…`→`%25EF…`). Fully-raw and
/// fully-encoded inputs both round-trip to the same result.
func percentEncodePathSegmentIdempotent(_ seg: String) -> String {
    let decoded = seg.removingPercentEncoding ?? seg
    return decoded.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? seg
}

// MARK: - MinisToast

/// [T-toast-feedback] Lightweight, self-dismissing toast for one-shot action
/// feedback ("Saved", "Table copied", …). Window-level so it works from both
/// SwiftUI screens and UIKit views (e.g. the markdown table copy actions,
/// which run in a UILabel subclass with no SwiftUI context). Mirrors the
/// capsule style FileBrowserView already uses for its "Copied" toast.
enum MinisToast {
    /// Show a toast with an already-localized message. Safe from any thread.
    /// `systemImage` sets the leading icon (default: success checkmark); pass an
    /// error glyph like "exclamationmark.triangle.fill" for failures.
    /// `tint` colours the capsule so success and failure are distinguishable at
    /// a glance — a one-second white pill could not be read either way.
    static func show(_ message: String, duration: TimeInterval = 1.6,
                     systemImage: String = "checkmark.circle.fill",
                     tint: UIColor? = nil,
                     completion: ((Bool) -> Void)? = nil) {
        if Thread.isMainThread {
            present(message, duration: duration, systemImage: systemImage, tint: tint, completion: completion)
        } else {
            DispatchQueue.main.async {
                present(message, duration: duration, systemImage: systemImage, tint: tint, completion: completion)
            }
        }
    }

    private static func present(_ message: String, duration: TimeInterval,
                                systemImage: String = "checkmark.circle.fill",
                                tint: UIColor? = nil,
                                completion: ((Bool) -> Void)? = nil) {
        guard let window = keyWindow() else {
            completion?(false)
            return
        }

        let label = UILabel()
        label.text = message
        label.font = .preferredFont(forTextStyle: .subheadline)
        label.adjustsFontForContentSizeCategory = true
        label.textColor = .white
        label.numberOfLines = 1
        label.translatesAutoresizingMaskIntoConstraints = false

        let check = UIImageView(image: UIImage(systemName: systemImage))
        check.tintColor = .white
        check.contentMode = .scaleAspectFit
        check.translatesAutoresizingMaskIntoConstraints = false

        let capsule = UIView()
        capsule.backgroundColor = (tint ?? UIColor.black).withAlphaComponent(tint == nil ? 0.8 : 0.92)
        capsule.layer.cornerRadius = 18
        capsule.layer.cornerCurve = .continuous
        capsule.translatesAutoresizingMaskIntoConstraints = false
        capsule.alpha = 0

        capsule.addSubview(check)
        capsule.addSubview(label)
        window.addSubview(capsule)

        NSLayoutConstraint.activate([
            check.leadingAnchor.constraint(equalTo: capsule.leadingAnchor, constant: 16),
            check.centerYAnchor.constraint(equalTo: capsule.centerYAnchor),
            check.widthAnchor.constraint(equalToConstant: 16),
            check.heightAnchor.constraint(equalToConstant: 16),
            label.leadingAnchor.constraint(equalTo: check.trailingAnchor, constant: 8),
            label.trailingAnchor.constraint(equalTo: capsule.trailingAnchor, constant: -16),
            label.topAnchor.constraint(equalTo: capsule.topAnchor, constant: 10),
            label.bottomAnchor.constraint(equalTo: capsule.bottomAnchor, constant: -10),
            capsule.centerXAnchor.constraint(equalTo: window.centerXAnchor),
            // [T-toast-top] Show it from the top edge: a bottom toast covered the
            // composer and read as part of the input bar rather than a notice.
            capsule.topAnchor.constraint(equalTo: window.safeAreaLayoutGuide.topAnchor, constant: 8),
            capsule.leadingAnchor.constraint(greaterThanOrEqualTo: window.leadingAnchor, constant: 24),
            capsule.trailingAnchor.constraint(lessThanOrEqualTo: window.trailingAnchor, constant: -24),
        ])

        UIView.animate(withDuration: 0.25, animations: { capsule.alpha = 1 }) { finished in
            completion?(finished && capsule.superview === window && capsule.window === window)
            UIView.animate(withDuration: 0.3, delay: duration, options: [.curveEaseIn]) {
                capsule.alpha = 0
            } completion: { _ in
                capsule.removeFromSuperview()
            }
        }
    }

    private static func keyWindow() -> UIWindow? {
        let windows = UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
            .flatMap { $0.windows }
        return windows.first { $0.isKeyWindow } ?? windows.first
    }
}

// MARK: - Custom Attributed String Keys

extension NSAttributedString.Key {
    static let inlineCodeBackground = NSAttributedString.Key("minisInlineCodeBackground")
    static let inlineCodeText = NSAttributedString.Key("minisInlineCodeText")
    static let blockquoteDepth = NSAttributedString.Key("minisBlockquoteDepth")
}

// MARK: - Media Extension Sets

private let nativeImageExts: Set<String> = ["png", "jpg", "jpeg", "gif", "webp", "bmp", "tiff", "svg"]
private let nativeVideoExts: Set<String> = ["mp4", "mov", "m4v", "avi", "mkv", "webm"]
private let nativeAudioExts: Set<String> = ["mp3", "m4a", "wav", "aac", "ogg", "flac"]

// MARK: - Media Image Cache

final class NativeMediaImageCache {
    static let shared = NativeMediaImageCache()
    private let cache = NSCache<NSString, UIImage>()
    /// Persistent record of image pixel sizes, keyed by canonical source URL.
    /// Used by `ImageAttachment.attachmentBounds` to compute the correct
    /// attachment height *before* the bitmap is loaded, so the cell self-sizes
    /// to the final layout on the very first pass — instead of locking at the
    /// 200pt placeholder, then losing the trailing markdown text below the
    /// image to clipsToBounds when the late `invalidateCellSizeIfNeeded` grow
    /// is rejected by SwiftUI's UIHostingConfiguration cache.
    ///
    /// Backed by UserDefaults so cold starts (the symptom case: app killed →
    /// re-entered conversation, or message-list session re-load from disk)
    /// already have the size on the very first attachmentBounds call.
    /// [AttachHang preload-bounds]
    private static let defaultsKey = "MinisImageSizes_v1"
    private var sizes: [String: CGSize]
    private let sizesLock = NSLock()
    private init() {
        cache.countLimit = 50
        // Hydrate from UserDefaults. Stored as ["src": "wxh"] (string-encoded
        // so the dictionary serialises cleanly through plist encoding).
        var loaded: [String: CGSize] = [:]
        if let raw = UserDefaults.standard.dictionary(forKey: Self.defaultsKey) as? [String: String] {
            for (k, v) in raw {
                let parts = v.split(separator: "x")
                if parts.count == 2,
                   let w = Double(parts[0]),
                   let h = Double(parts[1]) {
                    loaded[k] = CGSize(width: w, height: h)
                }
            }
        }
        self.sizes = loaded
    }

    func image(for key: String) -> UIImage? { cache.object(forKey: key as NSString) }
    func set(_ image: UIImage, for key: String) { cache.setObject(image, forKey: key as NSString) }

    // MARK: - [T-ios-failed-image-refetch-storm] Negative (failure) cache
    //
    // A broken HTTP(S) image URL has no per-instance retry budget across cell
    // reuse: scrolling recycles the cell, CACHE-WIPE recreates the
    // ImageAttachment with retriesRemaining reset, so the SAME failing URL
    // re-fetches on every recycle. Each failed fetch fires onLoad → updateAttachment
    // Views → re-render → re-fetch, a main-thread storm that shows up as the
    // residual scroll-deceleration jank on image-heavy sessions (device log:
    // 28 MinisImage + 19 AttachHotPath events on a single 115ms landing frame,
    // all the same FAILED url). Record failures process-wide with a short TTL
    // so a recycled cell doesn't re-hit the network; the TTL lets a transient
    // network error recover later (a fresh attempt after the window).
    private var failedSources: [String: CFAbsoluteTime] = [:]
    private let failedLock = NSLock()
    /// How long a failed source stays suppressed before a retry is allowed.
    private let failureTTL: CFAbsoluteTime = 60

    /// True if `src` failed to load within the last `failureTTL` seconds.
    func isRecentlyFailed(_ src: String) -> Bool {
        failedLock.lock(); defer { failedLock.unlock() }
        guard let t = failedSources[src] else { return false }
        if CFAbsoluteTimeGetCurrent() - t > failureTTL {
            failedSources.removeValue(forKey: src)  // expired — allow a fresh attempt
            return false
        }
        return true
    }

    /// Record that `src` failed to produce an image (negative-cache it).
    func recordFailure(_ src: String) {
        failedLock.lock(); failedSources[src] = CFAbsoluteTimeGetCurrent(); failedLock.unlock()
    }

    /// Clear a source's failure record (call on a successful load so a URL that
    /// recovered isn't suppressed by a stale entry).
    func clearFailure(_ src: String) {
        failedLock.lock(); failedSources.removeValue(forKey: src); failedLock.unlock()
    }

    /// Lookup the recorded pixel size for a source URL (canonical form, no
    /// fingerprint suffix). Returns nil if we've never loaded this URL.
    func size(forSource src: String) -> CGSize? {
        sizesLock.lock(); defer { sizesLock.unlock() }
        return sizes[src]
    }
    /// Record a source URL → pixel-size mapping. Call once after a successful
    /// image decode. Persists to UserDefaults so cold starts can use it.
    func recordSize(_ size: CGSize, forSource src: String) {
        sizesLock.lock()
        if sizes[src] == size {
            sizesLock.unlock()
            return
        }
        sizes[src] = size
        let snapshot = sizes
        sizesLock.unlock()
        // Encode and persist outside the lock (UserDefaults can be slow).
        let encoded: [String: String] = snapshot.mapValues { "\($0.width)x\($0.height)" }
        UserDefaults.standard.set(encoded, forKey: Self.defaultsKey)
    }
}

// MARK: - Downsample Helper

/// Downsample image data. maxPixelSize controls the longest edge in pixels.
func downsampleImageData(_ data: Data, maxPixelSize: CGFloat = 2048) -> UIImage? {
    let opts: [CFString: Any] = [kCGImageSourceShouldCache: false]
    guard let source = CGImageSourceCreateWithData(data as CFData, opts as CFDictionary) else { return nil }
    let downsampleOpts: [CFString: Any] = [
        kCGImageSourceCreateThumbnailFromImageAlways: true,
        kCGImageSourceShouldCacheImmediately: true,
        kCGImageSourceCreateThumbnailWithTransform: true,
        kCGImageSourceThumbnailMaxPixelSize: maxPixelSize,
    ]
    guard let cg = CGImageSourceCreateThumbnailAtIndex(source, 0, downsampleOpts as CFDictionary) else {
        return UIImage(data: data)
    }
    return UIImage(cgImage: cg)
}

/// [T-ios-image-single-writer] The `maxPixelSize` for decoding a chat-transcript
/// image at DISPLAY size, computed from the header dimensions in `data`.
///
/// Chat images render at ≤ `ImageAttachment.maxImageWidth` points wide, so the
/// sharpest bitmap the screen can ever show is `maxWidth × screenScale` pixels
/// wide. Decoding straight to that target replaces the old two-stage pipeline
/// (decode at a generic 2048 cap, then re-decode from disk at ~2× display width
/// from inside `attachmentBounds`) whose second stage was both a memory
/// double-spend and the placeholder-stuck race described at that call site.
///
/// `CGImageSourceThumbnailMaxPixelSize` caps the LONGEST side, so a tall
/// portrait image capped naively at the width target would come out soft: for
/// aspect > 1 the cap is scaled up so the WIDTH still lands on the target,
/// bounded by the old 2048 ceiling so a pathological strip image cannot blow
/// the decode budget. Wide images cap at the width target directly — strictly
/// less memory than the old 2048 first stage, and at 3× scale strictly sharper
/// than the old second stage (which targeted 2× display width).
///
/// `screenScale` is passed in (not read from UIScreen here) so callers off the
/// main thread stay warning-free; capture it before detaching.
func displayTargetPixels(for data: Data, screenScale: CGFloat) -> CGFloat {
    let widthTargetPx = 400.0 * max(screenScale, 1)   // ImageAttachment.maxImageWidth
    let hardCap: CGFloat = 2048
    let opts = [kCGImageSourceShouldCache: false] as CFDictionary
    guard let src = CGImageSourceCreateWithData(data as CFData, opts),
          let props = CGImageSourceCopyPropertiesAtIndex(src, 0, opts) as? [CFString: Any],
          let w = (props[kCGImagePropertyPixelWidth] as? NSNumber)?.doubleValue,
          let h = (props[kCGImagePropertyPixelHeight] as? NSNumber)?.doubleValue,
          w > 0, h > 0 else {
        // Unreadable header — fall back to the historical generic cap.
        return hardCap
    }
    // EXIF orientations 5-8 swap displayed axes; use the displayed width.
    var dispW = w, dispH = h
    if let o = (props[kCGImagePropertyOrientation] as? NSNumber)?.uint32Value, (5...8).contains(o) {
        swap(&dispW, &dispH)
    }
    let aspect = dispH / dispW
    let longestForSharpWidth = aspect > 1 ? widthTargetPx * aspect : widthTargetPx
    return min(longestForSharpWidth, hardCap)
}

// MARK: - SelectableMarkdownTheme

/// [T-inline-code-dark-bg-ios] Inline-code span background, shared by the
/// theme and the layout manager's fillBackgroundRectArray (the actual paint
/// site) so the two can never drift. Light stays EXACTLY .systemGray6
/// (#F2F2F7); dark lifts to #3A3A3C (systemGray4's dark value) — systemGray6
/// resolves to #1C1C1E in dark, indistinguishable from the near-black chat
/// background, which made inline code read as bare orange text.
private let minisInlineCodeBackgroundColor = UIColor { traits in
    traits.userInterfaceStyle == .dark
        ? UIColor(red: 0x3A / 255.0, green: 0x3A / 255.0, blue: 0x3C / 255.0, alpha: 1)
        : .systemGray6
}

/// Mirrors the `.minisChat` MarkdownUI theme using UIKit types.
struct SelectableMarkdownTheme {
    let baseFontSize: CGFloat
    let codeBlockCornerRadius: CGFloat = 8
    let inlineCodeCornerRadius: CGFloat = 5

    init(baseFontSize: CGFloat? = nil) {
        self.baseFontSize = baseFontSize ?? 16.5
    }

    var baseFont: UIFont { .systemFont(ofSize: baseFontSize) }
    var labelColor: UIColor { .label }
    var secondaryLabelColor: UIColor { .secondaryLabel }
    var accentColor: UIColor { .systemOrange }
    var linkColor: UIColor { .systemBlue }
    var codeBlockBackground: UIColor {
        UIColor { $0.userInterfaceStyle == .dark ? UIColor(white: 0.15, alpha: 1) : .black }
    }
    /// [T-codeblock-no-box] 左侧竖条的颜色（替代原来的整块底色）
    var codeBlockBarColor: UIColor {
        UIColor { $0.userInterfaceStyle == .dark
            ? UIColor(white: 1.0, alpha: 0.18)
            : UIColor(white: 0.0, alpha: 0.14) }
    }

    var codeBlockTextColor: UIColor {
        UIColor { $0.userInterfaceStyle == .dark ? UIColor(red: 0.55, green: 0.95, blue: 0.55, alpha: 1) : .systemGreen }
    }
    var inlineCodeBackground: UIColor { minisInlineCodeBackgroundColor }
    var inlineCodeColor: UIColor { .systemOrange }
    var blockquoteBarColor: UIColor { UIColor.systemOrange.withAlphaComponent(0.5) }
    var tableBorderColor: UIColor { UIColor.label.withAlphaComponent(0.25) }

    func headingFont(level: Int) -> UIFont {
        let size: CGFloat
        let weight: UIFont.Weight
        switch level {
        case 1: size = baseFontSize * 1.5; weight = .bold
        case 2: size = baseFontSize * 1.3; weight = .bold
        case 3: size = baseFontSize * 1.15; weight = .semibold
        case 5: size = baseFontSize * 0.875; weight = .semibold
        case 6: size = baseFontSize * 0.85; weight = .semibold
        default: size = baseFontSize; weight = .semibold // H4 and fallback
        }
        return .systemFont(ofSize: size, weight: weight)
    }

    var inlineCodeFont: UIFont { inlineCodeFont(matching: nil) }

    /// [T-md-inline-code-context-font] Inline code sized RELATIVE to the text
    /// it sits in — 0.845× the CONTEXT font, the exact ratio body text has
    /// always used (0.845 × baseFontSize), so paragraph rendering is
    /// unchanged while a code span inside an H1/H2 scales with the heading
    /// instead of rendering at body size and reading sunken/undersized.
    func inlineCodeFont(matching contextFont: UIFont?) -> UIFont {
        let size = (contextFont?.pointSize ?? baseFontSize) * 0.845
        if let menlo = UIFont(name: "Menlo", size: size) {
            let descriptor = menlo.fontDescriptor.addingAttributes([
                .cascadeList: [UIFontDescriptor(fontAttributes: [.name: "PingFang SC"])]
            ])
            return UIFont(descriptor: descriptor, size: size)
        }
        return .monospacedSystemFont(ofSize: size, weight: .regular)
    }

    var codeBlockFont: UIFont {
        let size = baseFontSize * 0.85
        // Use Menlo as the base monospaced font, with PingFang SC as CJK fallback.
        // PingFang SC's CJK glyphs are exactly 2x the width of Menlo's ASCII glyphs
        // at the same point size, enabling proper table alignment in code blocks.
        if let menlo = UIFont(name: "Menlo", size: size) {
            let descriptor = menlo.fontDescriptor.addingAttributes([
                .cascadeList: [UIFontDescriptor(fontAttributes: [.name: "PingFang SC"])]
            ])
            return UIFont(descriptor: descriptor, size: size)
        }
        return .monospacedSystemFont(ofSize: size, weight: .regular)
    }
}

/// Renders markdown blocks into an NSAttributedString using a fresh MarkdownNSRenderer.
/// Intended for one-shot rendering of completed messages (e.g. caching in AIChatViewModel).
@MainActor
func renderMarkdownBlocks(_ blocks: [BlockNode]) -> NSAttributedString {
    let renderer = MarkdownNSRenderer(baseFontSize: FontSettings.shared.scaledMessage(16.5))
    return renderer.render(blocks: blocks)
}

// MARK: - MarkdownNSRenderer

/// Converts `[BlockNode]` → `NSMutableAttributedString` for display in a UITextView.
fileprivate final class MarkdownNSRenderer {
    private(set) var theme: SelectableMarkdownTheme

    /// Assistant message this renderer belongs to. Set by `SelectableMarkdownView`
    /// before each `render(blocks:)` call so inline image attachments can route
    /// tap gestures back to a paged gallery of all sibling images in the message.
    /// nil for contexts that don't provide a message (e.g. standalone previews).
    var messageId: UUID?
    /// Block identity for table slot-cache disambiguation. Set per render()
    /// call; when non-nil the slot key is simply messageId:blockId — immune
    /// to content collisions between tables with identical rows.
    var blockId: UUID?

    init(baseFontSize: CGFloat? = nil) {
        self.theme = SelectableMarkdownTheme(baseFontSize: baseFontSize)
    }

    func updateFontSize(_ size: CGFloat) {
        theme = SelectableMarkdownTheme(baseFontSize: size)
    }
    private var bodyLineSpacing: CGFloat { theme.baseFontSize * 0.25 }
    /// minisChat list item: .em(0.25) top margin
    private var listItemTopMargin: CGFloat { theme.baseFontSize * 0.25 }
    /// minisChat headings: .em(1) top and bottom
    private var headingTopMargin: CGFloat { theme.baseFontSize }
    private var headingBottomMargin: CGFloat { theme.baseFontSize }

    /// Reuse existing media attachments across re-renders to avoid reload flicker during streaming.
    var imageAttachmentCache: [String: ImageAttachment] = [:]
    var videoAttachmentCache: [String: VideoAttachment] = [:]
    var audioAttachmentCache: [String: AudioAttachment] = [:]
    /// Reuse code block attachments by index to preserve ObjectIdentifier across streaming re-renders.
    var codeBlockAttachmentCache: [Int: CodeBlockAttachment] = [:]
    /// Content hashes for code blocks, keyed by sequential index.
    var codeBlockContentHashes: [Int: Int] = [:]
    /// Reuse table attachments by content hash so the same table layout
    /// can be reused even when re-rendered in a different message slot
    /// or after the renderer was wiped for an unrelated reason.
    ///
    /// HangFix(2026-05-14): the previous `[Int: …]` keyed by streaming
    /// index meant that whenever `isNewMessage` triggered a renderer wipe
    /// (e.g. when the cell is reused with a different assistant message),
    /// every TableAttachment was rebuilt and its `cachedLayout` reset to
    /// nil — forcing typesetter to run a full per-cell `boundingRect`
    /// pass on each `attachmentBounds` query. On a 6-table message that
    /// was 27 s of main-thread typesetter pin (ips Minis-2026-05-14-094312).
    /// Keying by contentHash lets re-rendered identical tables hit the
    /// previously-built attachment + its `cachedLayout`.
    var tableAttachmentCache: [Int: TableAttachment] = [:]
    /// LRU eviction order for `tableAttachmentCache` so the cache can't
    /// grow without bound when the user scrolls through long history.
    /// Most-recently-touched contentHash sits at the end.
    var tableAttachmentLRU: [Int] = []
    private let tableAttachmentCacheCap = 64
    /// HangFix(2026-05-14) — per-slot identity preservation for in-progress
    /// streaming tables. When a table at the same `tableIndex` keeps
    /// growing row-by-row, its content hash changes every flush but it's
    /// the *same* visual table. Calling `update()` on the existing
    /// TableAttachment instance preserves NSTextAttachment identity, which
    /// keeps `updateUIView`'s prefix-equality fast path alive and lets
    /// `updateAttachmentViews` swap only the affected TableScrollView in
    /// place rather than tearing down every attachment view. Without this,
    /// every streamed token rebuilds every attachment subview → flicker +
    /// O(N) work per flush.
    /// Key: "<messageUUID>:<tableIndex>". Without messageId, two different
    /// messages that both have a table at idx=2 would falsely share a
    /// slot during render — the new message's first render would call
    /// `update()` on the previous message's table data. Tracking by
    /// (messageId, idx) keeps streaming-growth detection scoped to the
    /// single message that's actually growing.
    var tableSlotCache: [String: TableAttachment] = [:]
    /// Map TableAttachment instance → its current contentHash key in
    /// `tableAttachmentCache` so we can re-key when `update()` mutates an
    /// in-place attachment. Keyed by ObjectIdentifier hashValue.
    var tableAttachmentReverseKey: [ObjectIdentifier: Int] = [:]
    var mathAttachmentCache: [String: MathAttachment] = [:]
    private var codeBlockIndex = 0
    private var tableIndex = 0

    private struct RenderedBlock {
        let attributed: NSAttributedString
        let topMargin: CGFloat?
        let bottomMargin: CGFloat?
        let isBlockAttachment: Bool

        init(attributed: NSAttributedString, topMargin: CGFloat?, bottomMargin: CGFloat?, isBlockAttachment: Bool = false) {
            self.attributed = attributed
            self.topMargin = topMargin
            self.bottomMargin = bottomMargin
            self.isBlockAttachment = isBlockAttachment
        }
    }

    func render(blocks: [BlockNode]) -> NSAttributedString {
        codeBlockIndex = 0
        tableIndex = 0
        let t0 = CFAbsoluteTimeGetCurrent()
        let tableCountBefore = tableAttachmentCache.count

        let result = renderBlockSequence(blocks, listDepth: 0, quoteDepth: 0, tightSpacing: false).attributed
        let elapsed = (CFAbsoluteTimeGetCurrent() - t0) * 1000

        // Only log noisy cases to keep signal-to-noise high: slow renders, or
        // renders that touched tables (streaming table bug suspect).
        if elapsed >= 20 || tableIndex > 0 {
            let level = elapsed >= 100 ? "🔥" : ""
            // [T-ios-markdown-rerender-burst] Include messageId + rendererPtr so
            // we can distinguish "1 textView rendering N times" from "N
            // different textViews rendering the same content" (cell reuse vs
            // SwiftUI re-invalidation of the same coordinator).
            let mid = messageId?.uuidString.prefix(8) ?? "?"
            let rId = String(ObjectIdentifier(self).hashValue & 0xFFFFFF, radix: 16)
            Self.rendererLogger.info("[RND]\(level) mid=\(mid) rnd=\(rId) blocks=\(blocks.count) tables=\(tableIndex) codeBlocks=\(codeBlockIndex) attrLen=\(result.length) \(String(format: "%.1f", elapsed))ms tableCache=\(tableCountBefore)→\(tableAttachmentCache.count)")
        }
        return result
    }

    fileprivate static let rendererLogger = AppLogger(category: "MarkdownRenderer")

    // MARK: Block Rendering

    private func renderBlock(_ block: BlockNode, listDepth: Int, quoteDepth: Int) -> RenderedBlock {
        switch block {
        case .paragraph(let content):
            return renderParagraph(content, quoteDepth: quoteDepth)
        case .heading(let level, let content):
            return renderHeading(level: level, content: content, quoteDepth: quoteDepth)
        case .codeBlock(let fenceInfo, let content):
            return renderCodeBlockAttachment(fenceInfo: fenceInfo, content: content, quoteDepth: quoteDepth)
        case .blockquote(let children):
            return renderBlockquote(children: children, listDepth: listDepth, quoteDepth: quoteDepth)
        case .bulletedList(let isTight, let items):
            return renderBulletedList(isTight: isTight, items: items, listDepth: listDepth, quoteDepth: quoteDepth)
        case .numberedList(let isTight, let start, let items):
            return renderNumberedList(isTight: isTight, start: start, items: items, listDepth: listDepth, quoteDepth: quoteDepth)
        case .taskList(let isTight, let items):
            return renderTaskList(isTight: isTight, items: items, listDepth: listDepth, quoteDepth: quoteDepth)
        case .table(let alignments, let rows):
            return renderTableAttachment(alignments: alignments, rows: rows)
        case .thematicBreak:
            return renderThematicBreakAttachment()
        case .htmlBlock(let content):
            return renderHTMLBlock(content, quoteDepth: quoteDepth)
        case .mathBlock(let content):
            return renderMathBlockAttachment(latex: content)
        }
    }

    private func renderBlockSequence(_ blocks: [BlockNode], listDepth: Int, quoteDepth: Int, tightSpacing: Bool) -> RenderedBlock {
        mergeRenderedBlocks(
            blocks.map { renderBlock($0, listDepth: listDepth, quoteDepth: quoteDepth) },
            tightSpacing: tightSpacing
        )
    }

    private func mergeRenderedBlocks(_ blocks: [RenderedBlock], tightSpacing: Bool) -> RenderedBlock {
        guard let first = blocks.first else {
            return RenderedBlock(attributed: NSAttributedString(), topMargin: nil, bottomMargin: nil)
        }

        let result = NSMutableAttributedString(attributedString: first.attributed)
        for i in 1..<blocks.count {
            let previous = blocks[i - 1]
            let current = blocks[i]
            let suppressBottom = tightSpacing && !previous.isBlockAttachment && !current.isBlockAttachment
            let previousBottom = suppressBottom ? 0 : (previous.bottomMargin ?? 0)
            let spacing = max(current.topMargin ?? 0, previousBottom)
            // Apply spacing as paragraphSpacing on the last paragraph of the accumulated result
            addSpacingAfterBlock(result, spacing: spacing)
            result.append(blockSeparator(height: spacing))
            result.append(current.attributed)
        }

        return RenderedBlock(
            attributed: result,
            topMargin: first.topMargin,
            bottomMargin: blocks.last?.bottomMargin
        )
    }

    private func blockSeparator(height: CGFloat) -> NSAttributedString {
        // Strategy: inject paragraphSpacing (after) on the previous block's trailing \n,
        // rather than trying to create an independent spacer paragraph.
        // This is handled by addSpacingAfterLastParagraph on the previous block.
        // Here we just return a plain \n to separate paragraphs.
        let separator = NSMutableAttributedString(string: "\n")
        let style = NSMutableParagraphStyle()
        style.minimumLineHeight = 0
        style.maximumLineHeight = 0.01
        style.lineSpacing = 0
        separator.addAttributes([
            .font: UIFont.systemFont(ofSize: 0.01),
            .paragraphStyle: style,
        ], range: NSRange(location: 0, length: 1))
        return separator
    }

    /// Sets `paragraphSpacing` on the last paragraph of the attributed string
    /// so TextKit adds space after it.
    private func addSpacingAfterBlock(_ attrStr: NSMutableAttributedString, spacing: CGFloat) {
        guard attrStr.length > 0 else { return }
        // Find the last paragraph's range
        let text = attrStr.string as NSString
        let lastParaRange = text.paragraphRange(for: NSRange(location: max(text.length - 1, 0), length: 0))
        let style: NSMutableParagraphStyle
        if let existing = attrStr.attribute(.paragraphStyle, at: lastParaRange.location, effectiveRange: nil) as? NSParagraphStyle {
            style = existing.mutableCopy() as! NSMutableParagraphStyle
        } else {
            style = NSMutableParagraphStyle()
        }
        style.paragraphSpacing = spacing
        attrStr.addAttribute(.paragraphStyle, value: style, range: lastParaRange)
    }

    // MARK: Paragraph

    private func renderParagraph(_ inlines: [InlineNode], quoteDepth: Int) -> RenderedBlock {
        var baseAttrs = baseAttributes(quoteDepth: quoteDepth)
        let style: NSMutableParagraphStyle
        if let existing = baseAttrs[.paragraphStyle] as? NSParagraphStyle {
            style = existing.mutableCopy() as! NSMutableParagraphStyle
        } else {
            style = NSMutableParagraphStyle()
        }
        style.lineSpacing = bodyLineSpacing
        baseAttrs[.paragraphStyle] = style
        return RenderedBlock(
            attributed: renderInlines(inlines, baseAttributes: baseAttrs),
            topMargin: 0,
            bottomMargin: 12
        )
    }

    // MARK: Heading

    private func renderHeading(level: Int, content: [InlineNode], quoteDepth: Int) -> RenderedBlock {
        var attrs = baseAttributes(quoteDepth: quoteDepth)
        attrs[.font] = theme.headingFont(level: level)
        let style = NSMutableParagraphStyle()
        // minisChat doesn't set relativeLineSpacing for headings
        style.lineSpacing = 0
        if quoteDepth > 0 {
            style.headIndent = CGFloat(quoteDepth) * Self.quoteIndentPerLevel
            style.firstLineHeadIndent = style.headIndent
        }
        attrs[.paragraphStyle] = style
        return RenderedBlock(
            attributed: renderInlines(content, baseAttributes: attrs),
            topMargin: headingTopMargin,
            bottomMargin: headingBottomMargin
        )
    }

    // MARK: Code Block (NSTextAttachment)

    private func renderCodeBlockAttachment(fenceInfo: String?, content: String, quoteDepth: Int = 0) -> RenderedBlock {
        // [T-ios-codeblock-default-text-lang] A fence with no info string (a bare
        // ``` block) has no language. Default it to "text" so every code block
        // shows a language label (and reserves the header space) uniformly —
        // an unlabeled block now reads as "text" instead of being blank.
        let parsedLang = fenceInfo?.split(separator: " ").first.map(String.init)
        let language = (parsedLang?.isEmpty == false) ? parsedLang : "text"
        let trimmed = content.hasSuffix("\n") ? String(content.dropLast()) : content
        let idx = codeBlockIndex
        codeBlockIndex += 1

        var hasher = Hasher()
        hasher.combine(trimmed)
        hasher.combine(language)
        let contentHash = hasher.finalize()

        let attachment: CodeBlockAttachment
        if let cached = codeBlockAttachmentCache[idx], codeBlockContentHashes[idx] == contentHash {
            // Exact same content — reuse object so TextKit skips attachmentBounds recalc
            cached.blockIndex = idx
            attachment = cached
        } else {
            // Content changed or first time — create fresh object so TextKit recalculates bounds.
            // The previous view will be updated in-place by updateAttachmentViews via codeBlockViewCache.
            attachment = CodeBlockAttachment(code: trimmed, language: language, theme: theme, quoteDepth: quoteDepth, contentFingerprint: contentHash)
            attachment.blockIndex = idx
            codeBlockAttachmentCache[idx] = attachment
            codeBlockContentHashes[idx] = contentHash
        }

        let result = NSMutableAttributedString(attachment: attachment)
        result.addAttribute(.font, value: theme.baseFont, range: NSRange(location: 0, length: result.length))
        return RenderedBlock(
            attributed: result,
            topMargin: 6,
            bottomMargin: 4,
            isBlockAttachment: true
        )
    }

    // MARK: Blockquote

    private func renderBlockquote(children: [BlockNode], listDepth: Int, quoteDepth: Int) -> RenderedBlock {
        let newDepth = quoteDepth + 1
        let renderedChildren = renderBlockSequence(children, listDepth: listDepth, quoteDepth: newDepth, tightSpacing: false)
        let result = NSMutableAttributedString(attributedString: renderedChildren.attributed)
        // Mark the entire range with blockquote depth for bar drawing
        let fullRange = NSRange(location: 0, length: result.length)
        if fullRange.length > 0 {
            // Only fill in ranges that are missing a depth or carry a
            // shallower one. Children have already been rendered at
            // `newDepth + 1`…, so a blanket addAttribute (replace semantics)
            // used to stomp a nested quote's depth=2 back down to the outer
            // depth=1 — the text still indented for two levels (paragraph
            // style records that separately) but only one bar was drawn.
            var deeperRanges: [NSRange] = []
            result.enumerateAttribute(.blockquoteDepth, in: fullRange, options: []) { value, range, _ in
                let existing = (value as? Int) ?? 0
                if existing < newDepth { deeperRanges.append(range) }
            }
            for range in deeperRanges {
                result.addAttribute(.blockquoteDepth, value: newDepth, range: range)
            }
            // minisChat blockquote uses secondaryText color
            result.addAttribute(.foregroundColor, value: theme.secondaryLabelColor, range: fullRange)
        }
        // Blockquote inherits margins from children (no explicit markdownMargin in minisChat)
        return RenderedBlock(
            attributed: result,
            topMargin: renderedChildren.topMargin,
            bottomMargin: renderedChildren.bottomMargin
        )
    }

    // MARK: Bulleted List

    private func renderBulletedList(isTight: Bool, items: [RawListItem], listDepth: Int, quoteDepth: Int) -> RenderedBlock {
        var renderedItems: [RenderedBlock] = []
        let itemStartIndent = CGFloat(quoteDepth) * Self.quoteIndentPerLevel + CGFloat(listDepth) * Self.listIndentPerLevel
        let itemContentIndent = itemStartIndent + Self.listIndentPerLevel

        // HangFix(2026-05-13, re-restored 2026-05-14 with .ips evidence) —
        // Bullet glyphs MUST be Unicode characters, NOT NSTextAttachments.
        // Build 13 reverted bullets to SF-symbol NSTextAttachments per
        // user request to restore visual size — within 90s of install the
        // device hit a fresh 0x8BADF00D watchdog (ips Minis-2026-05-14-
        // 163330). Main-thread frame #1: `NSConcreteTextStorage
        // attribute:atIndex:effectiveRange:` — fillLayoutHole scanning
        // attribute runs. A 6-item list produces 6 image-attachment runs;
        // typesetter cost is O(glyphs × runs) and explodes whenever
        // setSize: forces a full re-layout.
        //
        // To keep bullets visually prominent (the original complaint about
        // "list got smaller") without paying the attachment-run tax, render the
        // Unicode glyph at 1.25× baseFont with bold weight + a small
        // baseline offset so it reads as an emphasized punctuation mark.
        // Depth → glyph:
        //   0  filled circle   "•"  U+2022
        //   1  hollow circle   "◦"  U+25E6
        //   2+ filled square   "▪"  U+25AA
        let bulletGlyph: String
        switch listDepth {
        case 0: bulletGlyph = "\u{2022}"   // •
        case 1: bulletGlyph = "\u{25E6}"   // ◦
        default: bulletGlyph = "\u{25AA}"  // ▪
        }
        let bulletColor = quoteDepth > 0 ? theme.secondaryLabelColor : theme.labelColor
        var bulletAttrs = baseAttributes(quoteDepth: quoteDepth)
        bulletAttrs[.foregroundColor] = bulletColor
        // 1.25× bold makes the Unicode bullet read at roughly the same
        // visual weight as the prior SF-symbol filled circle.
        bulletAttrs[.font] = UIFont.systemFont(ofSize: theme.baseFontSize * 1.25, weight: .bold)
        // Small negative baseline offset so the bullet sits near the
        // body text's x-height rather than its cap-height.
        bulletAttrs[.baselineOffset] = -theme.baseFontSize * 0.05

        for item in items {
            let itemResult = NSMutableAttributedString()
            itemResult.append(NSAttributedString(string: bulletGlyph, attributes: bulletAttrs))
            itemResult.append(NSAttributedString(string: "  ", attributes: baseAttributes(quoteDepth: quoteDepth)))
            let child = renderListItemChildren(item.children, listDepth: listDepth + 1, quoteDepth: quoteDepth, isTight: isTight)
            itemResult.append(child.attributed)
            applyListIndent(
                to: itemResult,
                firstLineIndent: itemStartIndent,
                continuationIndent: itemContentIndent
            )
            renderedItems.append(
                RenderedBlock(
                    attributed: itemResult,
                    topMargin: listItemTopMargin,
                    bottomMargin: child.bottomMargin
                )
            )
        }
        let merged = mergeRenderedBlocks(renderedItems, tightSpacing: isTight)
        return RenderedBlock(
            attributed: merged.attributed,
            topMargin: merged.topMargin,
            bottomMargin: max(merged.bottomMargin ?? 0, 16)
        )
    }

    // MARK: Numbered List

    private func renderNumberedList(isTight: Bool, start: Int, items: [RawListItem], listDepth: Int, quoteDepth: Int) -> RenderedBlock {
        var renderedItems: [RenderedBlock] = []
        let itemStartIndent = CGFloat(quoteDepth) * Self.quoteIndentPerLevel + CGFloat(listDepth) * Self.listIndentPerLevel
        let itemContentIndent = itemStartIndent + Self.listIndentPerLevel

        for (i, item) in items.enumerated() {
            let number = "\(start + i). "
            let itemResult = NSMutableAttributedString(string: number, attributes: baseAttributes(quoteDepth: quoteDepth))
            let child = renderListItemChildren(item.children, listDepth: listDepth + 1, quoteDepth: quoteDepth, isTight: isTight)
            itemResult.append(child.attributed)
            applyListIndent(
                to: itemResult,
                firstLineIndent: itemStartIndent,
                continuationIndent: itemContentIndent
            )
            renderedItems.append(
                RenderedBlock(
                    attributed: itemResult,
                    topMargin: listItemTopMargin,
                    bottomMargin: child.bottomMargin
                )
            )
        }
        let merged = mergeRenderedBlocks(renderedItems, tightSpacing: isTight)
        return RenderedBlock(
            attributed: merged.attributed,
            topMargin: merged.topMargin,
            bottomMargin: max(merged.bottomMargin ?? 0, 16)
        )
    }

    // MARK: Task List

    private func renderTaskList(isTight: Bool, items: [RawTaskListItem], listDepth: Int, quoteDepth: Int) -> RenderedBlock {
        var renderedItems: [RenderedBlock] = []
        let itemStartIndent = CGFloat(quoteDepth) * Self.quoteIndentPerLevel + CGFloat(listDepth) * Self.listIndentPerLevel
        let itemContentIndent = itemStartIndent + Self.listIndentPerLevel

        for item in items {
            let checkbox = item.isCompleted ? "☑ " : "☐ "
            let itemResult = NSMutableAttributedString(string: checkbox, attributes: baseAttributes(quoteDepth: quoteDepth))
            let child = renderListItemChildren(item.children, listDepth: listDepth + 1, quoteDepth: quoteDepth, isTight: isTight)
            itemResult.append(child.attributed)
            applyListIndent(
                to: itemResult,
                firstLineIndent: itemStartIndent,
                continuationIndent: itemContentIndent
            )
            renderedItems.append(
                RenderedBlock(
                    attributed: itemResult,
                    topMargin: listItemTopMargin,
                    bottomMargin: child.bottomMargin
                )
            )
        }
        let merged = mergeRenderedBlocks(renderedItems, tightSpacing: isTight)
        return RenderedBlock(
            attributed: merged.attributed,
            topMargin: merged.topMargin,
            bottomMargin: max(merged.bottomMargin ?? 0, 16)
        )
    }

    private func renderListItemChildren(_ children: [BlockNode], listDepth: Int, quoteDepth: Int, isTight: Bool) -> RenderedBlock {
        renderBlockSequence(children, listDepth: listDepth, quoteDepth: quoteDepth, tightSpacing: isTight)
    }

    private func applyListIndent(to attributed: NSMutableAttributedString, firstLineIndent: CGFloat, continuationIndent: CGFloat) {
        guard attributed.length > 0 else { return }

        let text = attributed.string as NSString
        let total = NSRange(location: 0, length: text.length)
        var cursor = total.location
        var isFirstParagraph = true

        while cursor < NSMaxRange(total) {
            let paragraphRange = text.paragraphRange(for: NSRange(location: cursor, length: 0))
            let effectiveRange = NSIntersectionRange(paragraphRange, total)
            guard effectiveRange.length > 0 else { break }

            let style: NSMutableParagraphStyle
            if let existing = attributed.attribute(.paragraphStyle, at: effectiveRange.location, effectiveRange: nil) as? NSParagraphStyle {
                style = existing.mutableCopy() as! NSMutableParagraphStyle
            } else {
                style = NSMutableParagraphStyle()
            }
            style.lineSpacing = max(style.lineSpacing, bodyLineSpacing)
            style.headIndent = max(style.headIndent, continuationIndent)
            if isFirstParagraph {
                style.firstLineHeadIndent = max(style.firstLineHeadIndent, firstLineIndent)
                isFirstParagraph = false
            } else {
                style.firstLineHeadIndent = max(style.firstLineHeadIndent, continuationIndent)
            }
            attributed.addAttribute(.paragraphStyle, value: style, range: effectiveRange)

            cursor = NSMaxRange(paragraphRange)
        }
    }

    // MARK: Table (NSTextAttachment)

    private func renderTableAttachment(alignments: [RawTableColumnAlignment], rows: [RawTableRow]) -> RenderedBlock {
        let idx = tableIndex
        tableIndex += 1

        var hasher = Hasher()
        hasher.combine(alignments)
        hasher.combine(rows)
        let contentHash = hasher.finalize()

        // [ios_session_open_last_cell_occluded] Slot key. The slot cache (Step 2
        // below) keeps a TableAttachment's identity stable while its content GROWS
        // during streaming, so a still-arriving table updates in place instead of
        // rebuilding every token. It must therefore be keyed by something that:
        //   (a) stays the SAME as one table streams in, but
        //   (b) DIFFERS between two genuinely distinct tables in the same message.
        //
        // The old key was "messageId:tableIndex". `tableIndex` resets to 0 at the
        // top of every `render(blocks:)` call — and in the V3 cell-per-block list
        // each assistant block (each table) is rendered by its OWN render() call,
        // so every table got tableIndex == 0. Two different tables in one message
        // therefore collided on "messageId:0", shared one attachment via Step 2,
        // and `update()`-overwrote each other → the on-screen table showed another
        // table's content (correct on first paint, swapped after a reuse pass):
        // two distinct tables in one message both keyed "<msgId>:0", same slot,
        // same shared TableAttachment, content flipping between them.
        //
        // Fix: always include tableIndex in the slot key. tableIndex
        // increments within a single render() call, so two tables in the
        // same block (same render pass) always get distinct keys — even if
        // their content is byte-for-byte identical.
        //
        // When blockId is available (V3 cell-per-block), include it to
        // also disambiguate tables across blocks that happen to share the
        // same tableIndex (e.g. each block's render() resets idx to 0).
        //
        // tableIndex resets per render() call, which is the right scope:
        // a streaming re-render of the same block sees the same table at
        // the same idx, so the slot key stays stable for in-place update.
        let slotKey = "\(messageId?.uuidString ?? "nil"):\(blockId?.uuidString ?? "_"):\(idx)"

        let attachment: TableAttachment
        // Step 1: same-content cache (any slot, any message). Lets the
        // SAME identical table that already lives in another cell share
        // its precomputed `cachedLayout` — the historical-message hang
        // fix from the 27s ips capture.
        if let cached = tableAttachmentCache[contentHash] {
            attachment = cached
            // Refresh LRU position.
            if let pos = tableAttachmentLRU.firstIndex(of: contentHash) {
                tableAttachmentLRU.remove(at: pos)
            }
            tableAttachmentLRU.append(contentHash)
            // Also pin this attachment to the current (message,slot) so
            // subsequent streaming growth at this slot updates it in
            // place rather than creating a new attachment instance.
            tableSlotCache[slotKey] = cached
            tableAttachmentReverseKey[ObjectIdentifier(cached)] = contentHash
            Self.rendererLogger.info("[RND] table#\(idx) CACHE HIT rows=\(rows.count) cols=\(alignments.count) hash=\(contentHash)")
        } else if let slotAttachment = tableSlotCache[slotKey] {
            // Step 2: streaming growth — same (message,slot), new content
            // hash. Mutate in place to keep NSTextAttachment identity
            // stable so the updateUIView prefix-equality fast path stays
            // alive and updateAttachmentViews swaps only this attachment's
            // TableScrollView (not every attachment view in the cell).
            // Without this, every streamed token would rebuild every
            // attachment subview — flicker + O(N) work per flush.
            slotAttachment.update(alignments: alignments, rows: rows)
            attachment = slotAttachment
            // Re-key the by-content cache: drop the old hash entry (if
            // any), insert under the new hash, refresh LRU.
            if let oldHash = tableAttachmentReverseKey[ObjectIdentifier(slotAttachment)] {
                if let pos = tableAttachmentLRU.firstIndex(of: oldHash) {
                    tableAttachmentLRU.remove(at: pos)
                }
                tableAttachmentCache.removeValue(forKey: oldHash)
            }
            tableAttachmentCache[contentHash] = slotAttachment
            tableAttachmentLRU.append(contentHash)
            tableAttachmentReverseKey[ObjectIdentifier(slotAttachment)] = contentHash
            Self.rendererLogger.info("[RND] table#\(idx) CACHE UPDATE rows=\(rows.count) cols=\(alignments.count) newHash=\(contentHash)")
        } else {
            // Step 3: brand new — neither same content nor same slot
            // recognized. Create a fresh TableAttachment.
            attachment = TableAttachment(alignments: alignments, rows: rows, theme: theme)
            tableAttachmentCache[contentHash] = attachment
            tableAttachmentLRU.append(contentHash)
            tableSlotCache[slotKey] = attachment
            tableAttachmentReverseKey[ObjectIdentifier(attachment)] = contentHash
            // LRU evict — keep the by-content cache bounded.
            while tableAttachmentLRU.count > tableAttachmentCacheCap {
                let evict = tableAttachmentLRU.removeFirst()
                if let dropped = tableAttachmentCache.removeValue(forKey: evict) {
                    tableAttachmentReverseKey.removeValue(forKey: ObjectIdentifier(dropped))
                    // Drop matching slot entries that point at the same
                    // attachment we just evicted — keeps tableSlotCache
                    // consistent with tableAttachmentCache.
                    for (slot, att) in tableSlotCache where att === dropped {
                        tableSlotCache.removeValue(forKey: slot)
                    }
                }
            }
            Self.rendererLogger.info("[RND] table#\(idx) CACHE MISS rows=\(rows.count) cols=\(alignments.count) newHash=\(contentHash) cacheSize=\(tableAttachmentCache.count)")
        }

        // Wrap the table attachment with U+2028 (LINE SEPARATOR) on both
        // sides. This forces TextKit1 to place the attachment in its own
        // line fragment and prevents `_fillLayoutHole` from trying to merge
        // it with adjacent content. Without these separators, when a tall
        // table (observed at ≥ 9 rows ~ 400pt) arrives via streaming,
        // TextKit1's line-break-fitting routine enters an infinite loop
        // inside `_performTextKit1LayoutCalculation` and hangs the main
        // thread long enough to trip the 10s scene-update watchdog
        // (0x8BADF00D). The U+2028 wrap was verified to work around this
        // on iOS 26 TextKit1. Replace with TextKit2 long-term.
        let result = NSMutableAttributedString()
        let separatorPara = NSMutableParagraphStyle()
        separatorPara.paragraphSpacing = 0
        separatorPara.paragraphSpacingBefore = 0
        separatorPara.lineSpacing = 0
        // Tiny font collapses the U+2028 line fragment to ~0pt. The separator's
        // only job is to force TextKit1 to place the table attachment in its own
        // line fragment (workaround for the 9+-row _fillLayoutHole hang); it
        // should not contribute visible vertical space. Previously used
        // theme.baseFont (16.5pt), which ate ~20pt above and below every table.
        let sepAttrs: [NSAttributedString.Key: Any] = [
            .font: UIFont.systemFont(ofSize: 0.01),
            .paragraphStyle: separatorPara,
        ]
        result.append(NSAttributedString(string: "\u{2028}", attributes: sepAttrs))
        let attachPart = NSMutableAttributedString(attachment: attachment)
        attachPart.addAttribute(.font, value: theme.baseFont, range: NSRange(location: 0, length: attachPart.length))
        result.append(attachPart)
        result.append(NSAttributedString(string: "\u{2028}", attributes: sepAttrs))
        return RenderedBlock(
            attributed: result,
            topMargin: theme.baseFontSize * 0.6,
            bottomMargin: theme.baseFontSize * 0.6,
            isBlockAttachment: true
        )
    }

    // MARK: Thematic Break (NSTextAttachment)

    private func renderThematicBreakAttachment() -> RenderedBlock {
        let attachment = ThematicBreakAttachment(theme: theme)
        let result = NSMutableAttributedString(attachment: attachment)
        result.addAttribute(.font, value: theme.baseFont, range: NSRange(location: 0, length: result.length))
        return RenderedBlock(attributed: result, topMargin: 16, bottomMargin: 16, isBlockAttachment: true)
    }

    // MARK: HTML Block

    private func renderHTMLBlock(_ content: String, quoteDepth: Int) -> RenderedBlock {
        var attrs = baseAttributes(quoteDepth: quoteDepth)
        let style: NSMutableParagraphStyle
        if let existing = attrs[.paragraphStyle] as? NSParagraphStyle {
            style = existing.mutableCopy() as! NSMutableParagraphStyle
        } else {
            style = NSMutableParagraphStyle()
        }
        style.lineSpacing = bodyLineSpacing
        attrs[.paragraphStyle] = style
        return RenderedBlock(
            attributed: NSAttributedString(string: content, attributes: attrs),
            topMargin: 0,
            bottomMargin: 16
        )
    }

    // MARK: Media Attachments (inline .image nodes rendered as block-level attachments)

    private func renderImageAttachment(source: String) -> NSAttributedString {
        let attachment: ImageAttachment
        if let cached = imageAttachmentCache[source] {
            AppLogger(category: "AttachHotPath").info("[IMG][RENDER] REUSE src=\(ImageAttachment.shortSrc(source)) ptr=\(ObjectIdentifier(cached).hashValue & 0xFFFFFF) loaded=\(cached.loadedImage != nil)")
            imgLogger.info("[MinisImage][RenderAttach] REUSE cached attachment src=\(source) loaded=\(cached.loadedImage != nil) imgSize=\(cached.loadedImage.map { "\($0.size.width)x\($0.size.height)" } ?? "nil")")
            // Keep messageId fresh on reused attachments — the same renderer
            // instance may survive across different messages during cell reuse.
            cached.messageId = messageId
            // Fingerprint check: if the underlying file has been rewritten
            // since we last loaded (size or mtime changed), drop the
            // cached bitmap so the next draw re-reads from disk.
            let currentFp = minisMediaCacheKey(for: source)
            if let loadedFp = cached.loadedFingerprint, loadedFp != currentFp {
                AppLogger(category: "AttachHotPath").info("[IMG][RENDER] FINGERPRINT-DROP src=\(ImageAttachment.shortSrc(source)) old=\(loadedFp) new=\(currentFp) — bitmap invalidated, will reload")
                imgLogger.info("[MinisImage][RenderAttach] FINGERPRINT CHANGED src=\(source) old=\(loadedFp) new=\(currentFp) — invalidating cached image")
                cached.invalidateLoadedImage()
            }
            attachment = cached
        } else {
            AppLogger(category: "AttachHotPath").info("[IMG][RENDER] CREATE src=\(ImageAttachment.shortSrc(source)) cacheCount=\(self.imageAttachmentCache.count) — fresh ImageAttachment, ObjectIdentifier changed, view WILL be rebuilt")
            imgLogger.info("[MinisImage][RenderAttach] CREATE new ImageAttachment src=\(source) cacheCount=\(self.imageAttachmentCache.count)")
            attachment = ImageAttachment(source: source, theme: theme, messageId: messageId)
            imageAttachmentCache[source] = attachment
        }
        let result = NSMutableAttributedString(attachment: attachment)
        result.addAttribute(.font, value: theme.baseFont, range: NSRange(location: 0, length: result.length))
        return result
    }

    private func renderVideoAttachment(source: String) -> NSAttributedString {
        let attachment: VideoAttachment
        if let cached = videoAttachmentCache[source] {
            attachment = cached
        } else {
            attachment = VideoAttachment(source: source, theme: theme)
            videoAttachmentCache[source] = attachment
        }
        let result = NSMutableAttributedString(attachment: attachment)
        result.addAttribute(.font, value: theme.baseFont, range: NSRange(location: 0, length: result.length))
        return result
    }

    private func renderAudioAttachment(source: String) -> NSAttributedString {
        let attachment: AudioAttachment
        if let cached = audioAttachmentCache[source] {
            attachment = cached
        } else {
            attachment = AudioAttachment(source: source, theme: theme)
            audioAttachmentCache[source] = attachment
        }
        let result = NSMutableAttributedString(attachment: attachment)
        result.addAttribute(.font, value: theme.baseFont, range: NSRange(location: 0, length: result.length))
        return result
    }

    // MARK: Inline Rendering

    /// Build the URL stored in a markdown link's `.link` attribute, undoing a
    /// double percent-encoding when present.
    ///
    /// [T-ios-file-preview-stale-cache] file_write returns a singly-encoded
    /// minis_url (e.g. `minis://workspace/GitHub%E7%83%AD….md`). When the model
    /// embeds it in `[text](url)` and it passes through the markdown render
    /// pipeline, the literal `%` can get re-encoded to `%25`, yielding a
    /// double-encoded destination (`…%25E7…`). `URL(string:).path` then only
    /// peels one layer, leaving `%E7…`, which matches no file on disk — so the
    /// tap falls through to the parent workspace folder (the reported `.bin`
    /// folder symptom) instead of previewing the file. Detect that case and
    /// decode one extra layer before building the URL, so the `.link` carries
    /// the correct singly-encoded URL the tap handler / resolver expects. The
    /// resolver-side `subPathCandidates` tolerance stays as a backstop.
    private func normalizedLinkURL(from destination: String) -> URL? {
        let fallback = URL(string: destination)
        // Only minis:// links are affected; everything else is untouched.
        guard destination.hasPrefix("minis://") else {
            return fallback
        }
        // [T-minis-url-fullwidth-pipe-ios] URL(string:) returned nil — on iOS
        // Foundation this happens when the destination carries raw non-ASCII in
        // the path (e.g. a filename with U+FF5C `｜`, CJK, emoji that the LLM
        // emitted unencoded inside a minis:// link). The link would otherwise be
        // dead (no .link attribute → not tappable). Percent-encode the path
        // portion segment-by-segment and retry. Idempotent: a segment that is
        // ALREADY validly encoded is left untouched, so an already-%EF%BD%9C URL
        // is never double-encoded (it also wouldn't reach here, since URL(string:)
        // accepts it — this is belt-and-suspenders).
        guard let base = fallback else {
            return encodeRawMinisURL(destination)
        }
        // A correctly singly-encoded minis_url decodes cleanly: `base.path`
        // contains no stray `%`. A double-encoded one (`%25E7…`) peels only one
        // layer here, leaving a literal `%E7…` in `.path`. That residual `%` is
        // the double-encoding signal — decode one more layer. A filename that
        // legitimately contains `%` is recovered to the same path either way
        // (the `%XX` of a real byte can't reappear), and the resolve-time
        // existence check (subPathCandidates) remains the final disambiguator.
        guard base.path.contains("%"),
              let once = destination.removingPercentEncoding,
              once.hasPrefix("minis://"),
              let fixed = URL(string: once) else {
            return base
        }
        return fixed
    }


    private func renderInlines(_ inlines: [InlineNode], baseAttributes attrs: [NSAttributedString.Key: Any]) -> NSAttributedString {
        let result = NSMutableAttributedString()
        for inline in inlines {
            result.append(renderInline(inline, attributes: attrs))
        }
        return result
    }

    /// [T-ios-inline-code-long-path-wrap] Insert zero-width spaces after the
    /// separators inside an inline code span so TextKit can wrap a long token.
    ///
    /// Problem: a path like `/tmp/android_backup_user_feedback_triage_2026.md` is
    /// a single unbreakable "word" under `.byWordWrapping` except at `/`. On a
    /// narrow screen TextKit therefore breaks after `/tmp/` — leaving half the
    /// first line empty and a full-width background pill around four visible
    /// characters — and then, since the 45-char remainder still overflows, it
    /// falls back to breaking mid-token, stranding a character or two on a
    /// third line. That is exactly the reported rendering.
    ///
    /// Fix: give TextKit legal break opportunities at the separators a reader
    /// already perceives as segment boundaries (`/ _ - .`), so a long span
    /// fills each line and breaks where a human would. U+200B is zero-width, so
    /// the rendered span is pixel-identical when it does NOT need to wrap —
    /// verified equal to 3 decimal places against the unmodified string — and
    /// short spans keep laying out on one line exactly as before.
    ///
    /// Copy safety: `plainTextWithTables` (the single choke point for selection
    /// copy, Read Selection and Add to Chat Input) already strips U+200B and
    /// U+200A, because the CJK emphasis pre-pass [T-md-cjk-emphasis-pairs]
    /// injects the same character. Tap-to-copy is unaffected either way — it
    /// reads the pristine string from `.inlineCodeText`, which is deliberately
    /// still set from the ORIGINAL `code`, not this padded form.
    ///
    /// Scope: body inline code only. Table-cell inline code (`renderCellInline`)
    /// is left alone — cell width is driven by measured content rather than a
    /// fixed container, so it has neither the symptom nor the same wrap model.
    static func breakableInlineCode(_ code: String) -> String {
        // Nothing to gain on spans that cannot overflow a line; skip the work
        // and keep the string byte-identical for the overwhelmingly common case.
        guard code.count > 24 else { return code }
        var out = ""
        out.reserveCapacity(code.count * 2)
        for ch in code {
            out.append(ch)
            // Only after a separator, never before: breaking before `/` would
            // orphan the separator onto the next line, which reads worse.
            if ch == "/" || ch == "_" || ch == "-" || ch == "." {
                out.append("\u{200B}")
            }
        }
        return out
    }

    private func renderInline(_ node: InlineNode, attributes attrs: [NSAttributedString.Key: Any]) -> NSAttributedString {
        switch node {
        case .text(let text):
            return NSAttributedString(string: text, attributes: attrs)

        case .code(let code):
            var codeAttrs = attrs
            // [T-md-inline-code-context-font] Scale to the surrounding font
            // (heading vs body) and center the code span's x-height on the
            // context's x-height — Menlo's x-height ratio differs from SF's,
            // so pure baseline alignment reads visually low in big headings.
            let contextFont = attrs[.font] as? UIFont
            let codeFont = theme.inlineCodeFont(matching: contextFont)
            codeAttrs[.font] = codeFont
            if let ctx = contextFont {
                let offset = (ctx.xHeight - codeFont.xHeight) / 2
                if abs(offset) > 0.25 { codeAttrs[.baselineOffset] = offset }
            }
            codeAttrs[.foregroundColor] = theme.inlineCodeColor
            codeAttrs[.inlineCodeBackground] = true
            codeAttrs[.inlineCodeText] = code
            // Set .backgroundColor to trigger fillBackgroundRectArray in MinisLayoutManager
            // The actual color is drawn there with rounded corners; this just triggers the callback.
            codeAttrs[.backgroundColor] = theme.inlineCodeBackground
            // Add hair spaces for visual padding inside the background highlight.
            return NSAttributedString(string: "\u{200A}\(Self.breakableInlineCode(code))\u{200A}",
                                      attributes: codeAttrs)

        case .emphasis(let children):
            var emphAttrs = attrs
            if let font = attrs[.font] as? UIFont {
                emphAttrs[.font] = font.withTraits(.traitItalic)
            }
            return renderInlines(children, baseAttributes: emphAttrs)

        case .strong(let children):
            var strongAttrs = attrs
            if let font = attrs[.font] as? UIFont {
                let descriptor = font.fontDescriptor.addingAttributes([
                    .traits: [UIFontDescriptor.TraitKey.weight: UIFont.Weight.bold]
                ])
                strongAttrs[.font] = UIFont(descriptor: descriptor, size: font.pointSize)
            }
            return renderInlines(children, baseAttributes: strongAttrs)

        case .strikethrough(let children):
            var strikeAttrs = attrs
            strikeAttrs[.strikethroughStyle] = NSUnderlineStyle.single.rawValue
            return renderInlines(children, baseAttributes: strikeAttrs)

        case .link(let destination, let children):
            var linkAttrs = attrs
            if let url = normalizedLinkURL(from: destination) {
                linkAttrs[.link] = url
            }
            linkAttrs[.foregroundColor] = theme.linkColor
            linkAttrs[.underlineStyle] = NSUnderlineStyle.single.rawValue
            return renderInlines(children, baseAttributes: linkAttrs)

        case .image(let source, let children):
            let ext = URL(string: source)?.pathExtension.lowercased() ?? ""
            let altText = children.plainText
            imgLogger.info("[MinisImage][InlineParse] .image node src=\(source) ext=\(ext) alt=\(altText)")
            if nativeAudioExts.contains(ext) {
                return renderAudioAttachment(source: source)
            } else if nativeVideoExts.contains(ext) {
                return renderVideoAttachment(source: source)
            } else if nativeImageExts.contains(ext) || ext.isEmpty {
                imgLogger.info("[MinisImage][InlineParse] routing to IMAGE attachment src=\(source)")
                return renderImageAttachment(source: source)
            } else {
                // Unknown extension — render as image attachment (best guess)
                imgLogger.info("[MinisImage][InlineParse] unknown ext=\(ext), routing to IMAGE attachment (best guess) src=\(source)")
                return renderImageAttachment(source: source)
            }

        case .html(let html):
            return NSAttributedString(string: html, attributes: attrs)

        case .softBreak:
            return NSAttributedString(string: " ", attributes: attrs)

        case .lineBreak:
            return NSAttributedString(string: "\n", attributes: attrs)

        case .inlineMath(let latex):
            return renderInlineMathAttachment(latex: latex)
        }
    }

    // MARK: Helpers

    /// Per-depth indent: 3pt bar + 10pt leading padding (matches minisChat blockquote padding)
    private static let quoteIndentPerLevel: CGFloat = 13
    private static let listIndentPerLevel: CGFloat = 24

    private func baseAttributes(quoteDepth: Int) -> [NSAttributedString.Key: Any] {
        var attrs: [NSAttributedString.Key: Any] = [
            .font: theme.baseFont,
            .foregroundColor: quoteDepth > 0 ? theme.secondaryLabelColor : theme.labelColor,
        ]
        if quoteDepth > 0 {
            attrs[.blockquoteDepth] = quoteDepth
            let style = NSMutableParagraphStyle()
            let indent = CGFloat(quoteDepth) * Self.quoteIndentPerLevel
            style.headIndent = indent
            style.firstLineHeadIndent = indent
            style.lineSpacing = bodyLineSpacing
            attrs[.paragraphStyle] = style
        }
        return attrs
    }

    // MARK: Math Attachments

    private func renderMathBlockAttachment(latex: String) -> RenderedBlock {
        let key = "D:\(Int(theme.baseFontSize)):" + latex
        let attachment: MathAttachment
        if let cached = mathAttachmentCache[key] {
            attachment = cached
        } else {
            attachment = MathAttachment(latex: latex, isBlock: true, theme: theme)
            mathAttachmentCache[key] = attachment
        }
        let result = NSMutableAttributedString(attachment: attachment)
        result.addAttribute(.font, value: theme.baseFont, range: NSRange(location: 0, length: result.length))
        return RenderedBlock(attributed: result, topMargin: bodyLineSpacing, bottomMargin: bodyLineSpacing, isBlockAttachment: true)
    }

    private func renderInlineMathAttachment(latex: String) -> NSAttributedString {
        let key = "I:\(Int(theme.baseFontSize)):" + latex
        let attachment: MathAttachment
        if let cached = mathAttachmentCache[key] {
            attachment = cached
        } else {
            attachment = MathAttachment(latex: latex, isBlock: false, theme: theme)
            mathAttachmentCache[key] = attachment
        }
        let result = NSMutableAttributedString(attachment: attachment)
        result.addAttribute(.font, value: theme.baseFont, range: NSRange(location: 0, length: result.length))
        return result
    }
}

// MARK: - UIFont+Traits

private extension UIView {
    /// Walk the responder chain to find the nearest UIViewController.
    func nearestViewController() -> UIViewController? {
        var responder: UIResponder? = self
        while let r = responder {
            if let vc = r as? UIViewController { return vc }
            responder = r.next
        }
        return nil
    }

    /// Walk the superview chain to find the nearest UIScrollView.
    func enclosingScrollView() -> UIScrollView? {
        var current = self.superview
        while let v = current {
            if let sv = v as? UIScrollView { return sv }
            current = v.superview
        }
        return nil
    }
}

private extension UIFont {
    func withTraits(_ traits: UIFontDescriptor.SymbolicTraits) -> UIFont {
        let combined = fontDescriptor.symbolicTraits.union(traits)
        guard let descriptor = fontDescriptor.withSymbolicTraits(combined) else { return self }
        return UIFont(descriptor: descriptor, size: 0)
    }
}

// MARK: - Code Block Attachment

final class CodeBlockAttachment: NSTextAttachment {
    var code: String
    let language: String?
    let theme: SelectableMarkdownTheme
    let quoteDepth: Int
    /// Sequential index for view reuse across re-renders (set by MarkdownNSRenderer).
    var blockIndex: Int = 0
    /// [CodeGenDedup] Hash of (code, language), computed once by the renderer
    /// at creation. Folded into the invalidateCellSizeIfNeeded dedupe
    /// fingerprint so in-place code growth during streaming — which changes
    /// neither textStorage.length nor width — still defeats [SKIP-DEDUPE]
    /// and re-invalidates the host cell's height (the TableGenDedup
    /// counterpart for code blocks).
    let contentFingerprint: Int

    /// Left inset for blockquote nesting (matches text indent).
    var leftInset: CGFloat { CGFloat(quoteDepth) * 13 }

    init(code: String, language: String?, theme: SelectableMarkdownTheme, quoteDepth: Int = 0, contentFingerprint: Int = 0) {
        self.code = code
        self.language = language
        self.theme = theme
        self.quoteDepth = quoteDepth
        self.contentFingerprint = contentFingerprint
        super.init(data: nil, ofType: nil)
        // Provide a transparent image so UIKit doesn't draw a default placeholder
        self.image = Self.transparentImage
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    private static let transparentImage: UIImage = {
        UIGraphicsImageRenderer(size: CGSize(width: 1, height: 1)).image { _ in }
    }()

    static let topMargin: CGFloat = 6
    static let bottomMargin: CGFloat = 4

    /// Associated-object key retaining the copy-tap gesture target
    /// for the button's lifetime (see makeView).
    static var copyTapHandlerKey: UInt8 = 0

    /// Target object for the fallback tap gesture on the copy button —
    /// UITapGestureRecognizer needs an @objc target/action pair.
    final class CodeCopyTapHandler: NSObject {
        private let perform: () -> Void
        init(perform: @escaping () -> Void) { self.perform = perform }
        @objc func handleTap() { perform() }
    }

    /// [T-ios17-codeblock-copy-dead] Reference box for the double-fire guard:
    /// with both the control event AND the fallback gesture bound (see
    /// makeView), a version where the control path still works would invoke
    /// the copy twice per tap without it.
    final class CopyDebounce { var last = Date.distantPast }

    /// Cached content height from sizeThatFits, keyed by code hash + width.
    private var cachedContentHeight: (hash: Int, height: CGFloat)?

    /// Measure actual code text height using the same approach as makeView.
    private func measureCodeHeight() -> CGFloat {
        let codeHash = code.hashValue
        if let cached = cachedContentHeight, cached.hash == codeHash {
            return cached.height
        }
        let codeStyle = NSMutableParagraphStyle()
        codeStyle.lineSpacing = 4
        codeStyle.lineBreakMode = .byClipping
        let attrStr = NSAttributedString(string: code, attributes: [
            .font: theme.codeBlockFont,
            .paragraphStyle: codeStyle,
        ])
        let tv = UITextView()
        tv.isScrollEnabled = false
        tv.textContainerInset = UIEdgeInsets(top: 0, left: 8, bottom: 0, right: 8)
        tv.textContainer.lineFragmentPadding = 0
        tv.textContainer.lineBreakMode = .byClipping
        tv.attributedText = attrStr
        let h = tv.sizeThatFits(CGSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)).height
        cachedContentHeight = (hash: codeHash, height: h)
        return h
    }

    // [V565-CODEBLOCK] 终端框高度账 —— 纯诊断, 一行几何都不碰。
    //
    // 【v46 探针为什么测不到这里】v46 只 as? TableAttachment, 而本类是
    // CodeBlockAttachment, 二者是平级兄弟(都直接继承 NSTextAttachment)。
    // v56.2 装机日志里那 31 条 `attWant=0.0 attCached=-1.0` 就是证据:
    // 累计高 0、缓存 -1 ⇒ 该帧附件全是代码块, v46 计数器恒为初值。
    // ⇒ 之前说"终端框问题数据不够"是错的, 准确说法是**根本没测**。
    //
    // 【四个量各自能证伪一个修法】
    //   cH  = 本方法返回的总高 —— 排版在文本流里给它留的位置
    //   raw = measureCodeHeight() 自然高(不限宽测量, 故永不折行)
    //   cap = 400 - topOffset - 12 的硬上限
    //   vcH = makeView 出来的容器真实高(框架层), -1 = 还没 makeView
    //   判读:
    //     raw > cap          ⇒ 内容超上限被截进内部滚动区(终端框"卡显示")
    //     vcH >= 0 且 vcH != cH ⇒ 框架高度与排版高度两个来源打架(空白过大)
    //     vcH < 0            ⇒ 排版问过高度但从未建视图 ⇒ 建视图路径没跑到
    //   0.5s 节流, 与 V41/V44/V45/V46 同周期。
    var attV565ViewH: CGFloat = -1
    var attV565ViewW: CGFloat = -1

    override func attachmentBounds(for textContainer: NSTextContainer?, proposedLineFragment lineFrag: CGRect, glyphPosition position: CGPoint, characterIndex charIndex: Int) -> CGRect {
        // [V60-ZHAO-CB] 代码块宽三级 fallback(zhaoxiufei 3ccdff6 同款):
        // lineFrag 垃圾宽(0 或 1e5+)时退到容器宽, 再退到屏宽-32,
        // 代码块不再按垃圾宽量高 → 末行裁断/大空白随之消失。
        let containerWidth = textContainer?.size.width ?? 0
        let effectiveWidth: CGFloat
        if lineFrag.width > 0 && lineFrag.width < 100_000 {
            effectiveWidth = lineFrag.width
        } else if containerWidth > 0 && containerWidth < 100_000 {
            effectiveWidth = containerWidth
        } else {
            effectiveWidth = UIScreen.main.bounds.width - 32
        }
        let topOffset: CGFloat = (language != nil && !language!.isEmpty) ? 28 : 12
        let contentHeight = measureCodeHeight()
        let bottomPadding: CGFloat = 12
        let maxCodeHeight: CGFloat = 400 - topOffset - bottomPadding
        let scrollHeight = min(contentHeight, maxCodeHeight)
        let totalHeight = topOffset + scrollHeight + bottomPadding
        let height = totalHeight + Self.topMargin + Self.bottomMargin

        // ---- [V565-CODEBLOCK] 诊断段: 纯读 + 打日志, 零赋值影响 ----
        // ★不得改 height/width —— 判据会校验本段零赋值, 改了就失去意义。
        do {
            struct _V565Log { static var last: CFTimeInterval = 0; static var n: UInt = 0 }
            let _v565now = CACurrentMediaTime()
            if _v565now - _V565Log.last > 0.5 {
                _V565Log.last = _v565now
                _V565Log.n &+= 1
                // 真实视图高度: 从 keyWindow 沿子树上溯找本 attachment 建的
                // wrapper 代价太高且会强引用视图, 改为由 makeView 侧写入
                // attV565ViewH(见下), 这里只读。
                NSLog("[V565-CODEBLOCK] cH=%.1f raw=%.1f cap=%.1f clip=%d lines=%d "
                      + "chars=%d fragW=%.1f viewH=%.1f viewW=%.1f cachedRaw=%.1f n=%u",
                      Double(height), Double(contentHeight), Double(maxCodeHeight),
                      contentHeight > maxCodeHeight ? 1 : 0,
                      self.attV565LineCount, code.count,
                      Double(effectiveWidth), Double(attV565ViewH), Double(attV565ViewW),
                      Double(self.attV565CachedRaw), _V565Log.n)
            }
        }

        return CGRect(x: 0, y: 0, width: effectiveWidth, height: height)
    }

    // [V565-CODEBLOCK] 只读诊断量: 缓存里的自然高(判断缓存是否过期)
    // 与行数(把 raw 换算成"几行"才能和 cap 比)。
    var attV565CachedRaw: CGFloat { cachedContentHeight?.height ?? -1 }
    /// 终端输出的行数 = 自然高 / 单行行高, 由 topOffset 的 28/12 反推不稳,
    /// 这里直接数换行符 + 1, 语义明确且不依赖字体度量。
    var attV565LineCount: Int {
        var n = 1
        for ch in code.unicodeScalars where ch == "\n" { n += 1 }
        return n
    }

    /// [T-codeblock-hide-idle-scrollbars] Turn each scroll axis' indicator —
    /// and its bounce — off when that axis has nothing to scroll.
    ///
    /// The scroll view is created with both indicators and both bounces on
    /// unconditionally, so a 3-line snippet that fits entirely inside the box
    /// still showed a vertical scrollbar and rubber-banded when dragged. Most
    /// code blocks fit, so the common case was the wrong one.
    ///
    /// Compared against `scrollHeight`, NOT `bounds.height`: the frame is
    /// `scrollHeight + bottomPadding` tall with a matching `contentInset.bottom`,
    /// so the genuinely usable height is `scrollHeight`. Using the frame height
    /// would count that padding as usable space and call a block scroll-free
    /// when its last line is actually clipped.
    ///
    /// The 0.5pt tolerance absorbs sub-pixel noise from `sizeThatFits`, which
    /// otherwise leaves a scrollbar on a block that fits exactly.
    private static func syncScrollability(_ scrollView: UIScrollView,
                                          contentSize: CGSize,
                                          visibleWidth: CGFloat,
                                          scrollHeight: CGFloat) {
        let canScrollV = contentSize.height > scrollHeight + 0.5
        let canScrollH = contentSize.width > visibleWidth + 0.5
        scrollView.showsVerticalScrollIndicator = canScrollV
        scrollView.showsHorizontalScrollIndicator = canScrollH
        // Bouncing on an axis that cannot scroll reads as a glitch, and the
        // rubber-band also competes with the enclosing message list's pan.
        scrollView.alwaysBounceVertical = canScrollV
        scrollView.alwaysBounceHorizontal = canScrollH
        // When NEITHER axis can move, stop scrolling entirely rather than
        // leaving an inert scroll view in the way. Its pan recognizer would
        // still claim the touch and then do nothing with it, which is what
        // makes dragging the message list over a code block feel like it
        // catches — the list only starts moving after the finger leaves the
        // block. `isScrollEnabled = false` removes the recognizer from
        // arbitration, so the pan reaches the list immediately.
        //
        // Text selection inside the block is unaffected: that is the
        // UITextView's own long-press/selection gestures, not this pan.
        scrollView.isScrollEnabled = canScrollV || canScrollH
        // [T-codeblock-offset-reset] A reused block (codeBlockViewCache /
        // updateExistingView) can shrink to content that fits. Its old
        // scroll position would then stay applied with scrolling switched
        // off: the content shows clipped and cannot be scrolled back.
        var offset = scrollView.contentOffset
        if !canScrollH { offset.x = 0 }
        if !canScrollV { offset.y = 0 }
        if offset != scrollView.contentOffset { scrollView.contentOffset = offset }
    }

    func makeView(width: CGFloat) -> UIView {
        let wrapper = UIView()
        wrapper.backgroundColor = .clear

        // [V60-ZHAO-CB] 实参宽 sane 化 + 最小 50 兜底(zhaoxiufei 3ccdff6 同款)
        let usableWidth = width > 0 && width < 100_000 ? width : (UIScreen.main.bounds.width - 32)
        let inset = leftInset
        let contentWidth = max(usableWidth - inset, 50)

        let container = UIView()
        // [T-codeblock-no-box] 不再画整块灰底圆角框：聊天气泡里每个代码块都
        // 变成一个独立的深色卡片，连着几块就像堆了一屏盒子。改成只留左侧
        // 3pt 竖条 + 透明背景 —— 几何、高度、复制按钮、语言标签全都不动，
        // 只换外观，因此不影响 attachmentBounds 和 cell 高度估算。
        container.backgroundColor = .clear
        container.layer.cornerRadius = 0
        container.clipsToBounds = false

        var topOffset: CGFloat = 12

        // Language label
        if let language, !language.isEmpty {
            let langLabel = UILabel()
            langLabel.text = language.lowercased()
            langLabel.font = .systemFont(ofSize: 11, weight: .medium)
            langLabel.textColor = .white.withAlphaComponent(0.4)
            langLabel.frame = CGRect(x: 12, y: 8, width: contentWidth - 60, height: 16)
            container.addSubview(langLabel)
            topOffset = 28
        }

        // 左侧竖条：替代原来的整块底色，用来把代码和正文分开
        let bar = UIView()
        bar.backgroundColor = theme.codeBlockBarColor
        bar.layer.cornerRadius = 1.5
        container.addSubview(bar)

        // Scrollable code area (own the pan gesture here for reliable horizontal scroll)
        let scrollView = UIScrollView()
        scrollView.showsHorizontalScrollIndicator = true
        scrollView.showsVerticalScrollIndicator = true
        scrollView.alwaysBounceHorizontal = true
        scrollView.alwaysBounceVertical = true
        scrollView.clipsToBounds = true
        // [T-chat-statusbar-scrolltotop-mistap] Opt OUT of the status-bar tap
        // here, so that the message list can reliably opt IN.
        //
        // This looks like the setting that was reverted on the collection view,
        // but it does the opposite job. UIKit scrolls NOTHING when more than
        // one eligible (`scrollsToTop == true`) scroll view is visible — it
        // cannot tell which one the user meant. Every rendered code block is
        // its own scroll view, so leaving this at the default would make the
        // gesture work only while no code block happened to be on screen, and
        // silently do nothing otherwise.
        //
        // Keeping it off leaves the message list as the sole candidate, which
        // is what makes "tap the status bar -> jump to the top of the chat"
        // behave the same way every time. It costs nothing: a status-bar tap is
        // never a request to scroll a code snippet.
        scrollView.scrollsToTop = false

        let codeTextView = UITextView()
        codeTextView.isEditable = false
        codeTextView.isSelectable = true
        codeTextView.isScrollEnabled = false // scrollView handles scrolling
        codeTextView.backgroundColor = .clear
        codeTextView.textContainerInset = UIEdgeInsets(top: 0, left: 8, bottom: 0, right: 8)
        codeTextView.textContainer.lineFragmentPadding = 0
        codeTextView.textContainer.lineBreakMode = .byClipping
        // [IOS15-FIX-STORM] 代码块横滚, 不需要容器宽跟随 frame。默认
        // widthTracksTextView=true 时, 递归排版探针把 frame 宽瞬态设成离谱值
        // (589.3/456.0), 容器宽去追 -> 每次探针触发 CoreText 重排风暴 (实测 5791
        // 次 setSize:)。关掉跟随并固定容器宽为足够大的值(=不换行), frame 仍按
        // sizeThatFits 的自然内容宽显示, 探针不再驱动重排。
        codeTextView.textContainer.widthTracksTextView = false
        codeTextView.textContainer.size.width = 10000

        let codeStyle = NSMutableParagraphStyle()
        codeStyle.lineSpacing = 4
        codeStyle.lineBreakMode = .byClipping
        let codeAttr = NSAttributedString(string: code, attributes: [
            .font: theme.codeBlockFont,
            .foregroundColor: theme.codeBlockTextColor,
            .paragraphStyle: codeStyle,
        ])
        codeTextView.attributedText = codeAttr

        // Measure content size (unconstrained width)
        let fitting = codeTextView.sizeThatFits(CGSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude))
        let contentHeight = fitting.height
        let fittingWidth = fitting.width
        codeTextView.frame = CGRect(x: 0, y: 0, width: fittingWidth, height: contentHeight)

        let maxCodeHeight: CGFloat = 400 - topOffset - 12
        let scrollHeight = min(contentHeight, maxCodeHeight)
        let bottomPadding: CGFloat = 12
        scrollView.frame = CGRect(x: 0, y: topOffset, width: contentWidth, height: scrollHeight + bottomPadding)
        scrollView.contentInset = UIEdgeInsets(top: 0, left: 0, bottom: bottomPadding, right: 0)
        scrollView.scrollIndicatorInsets = .zero
        scrollView.addSubview(codeTextView)
        scrollView.contentSize = CGSize(width: fittingWidth, height: contentHeight)
        Self.syncScrollability(scrollView,
                               contentSize: scrollView.contentSize,
                               visibleWidth: contentWidth,
                               scrollHeight: scrollHeight)

        // Auto-scroll to bottom during streaming
        let bottomY = scrollView.contentSize.height - scrollView.bounds.height
        if bottomY > 0 {
            scrollView.contentOffset = CGPoint(x: 0, y: bottomY)
        }

        container.addSubview(scrollView)

        let totalHeight = topOffset + scrollHeight + bottomPadding
        container.frame = CGRect(x: inset, y: 0, width: contentWidth, height: totalHeight)
        // 左侧竖条：高度跟随容器（流式增长时自动拉伸）
        bar.frame = CGRect(x: 0, y: 4, width: 3, height: max(8, totalHeight - 8))
        bar.autoresizingMask = [.flexibleHeight]
        // [V565-CODEBLOCK] 把框架层真实高度回报给 attachmentBounds 的诊断段,
        // 好让日志并排打出「排版给的位置 cH」与「实际画的框 viewH」。
        // ★这是本探针**唯一**的写入点, 且写的是本对象自己的字段 ——
        //   不改任何几何、不触发任何 invalidate。
        attV565ViewH = wrapper.frame.height
        attV565ViewW = container.frame.width

        // Copy button — 44x44 hit area per Apple HIG, icon stays small visually
        let iconConfig = UIImage.SymbolConfiguration(pointSize: 9, weight: .medium)
        let copyButton = UIButton(type: .system)
        copyButton.setImage(UIImage(systemName: "doc.on.doc", withConfiguration: iconConfig), for: .normal)
        copyButton.tintColor = .white.withAlphaComponent(0.5)
        copyButton.frame = CGRect(x: contentWidth - 44, y: 0, width: 44, height: 44)
        let debounce = CopyDebounce()
        let performCopy: () -> Void = { [weak codeTextView, weak copyButton] in
            // [T-ios17-codeblock-copy-dead] Double-fire guard: on versions
            // where the control event still works, a single tap now arrives
            // through BOTH the control path and the fallback gesture below.
            // The copy itself is idempotent, but guard anyway so the action
            // runs exactly once per physical tap.
            guard Date().timeIntervalSince(debounce.last) > 0.3 else { return }
            debounce.last = Date()
            // Read directly from the UITextView so we always copy the latest
            // content, even after updateExistingView replaced the attributed text.
            UIPasteboard.general.string = codeTextView?.text
            copyButton?.setImage(UIImage(systemName: "checkmark", withConfiguration: iconConfig), for: .normal)
            copyButton?.tintColor = .systemGreen
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
                copyButton?.setImage(UIImage(systemName: "doc.on.doc", withConfiguration: iconConfig), for: .normal)
                copyButton?.tintColor = .white.withAlphaComponent(0.5)
            }
        }
        copyButton.addAction(UIAction { _ in performCopy() }, for: .touchUpInside)
        // [T-ios16-codeblock-copy-regression] [T-ios17-codeblock-copy-dead]
        // ALWAYS also bind an independent tap gesture on the button, on every
        // OS version. History of this line:
        //   • iOS 16: .touchUpInside stopped firing (regressed between TF26
        //     and TF28) — the host text view's gesture/interaction graph
        //     cancels the control's touches. Fallback added, gated <17 on the
        //     assumption "iOS 17+ button works".
        //   • iOS 17: field report proved that assumption wrong — same dead
        //     button. The likely toucher is visible one screen up:
        //     addInteraction(_:) DROPS UIContextMenuInteraction on iOS 16 but
        //     KEEPS it on 17+, so 17 is exactly the version where the
        //     interaction's gesture graph exists AND no fallback was bound
        //     (18+ reworked the text-interaction stack and doesn't cancel).
        // A UITapGestureRecognizer attached to the button recognizes through
        // the gesture system rather than the control-event path, so it
        // survives the cancellation on every affected version. The version
        // gate is gone for good: it encoded a per-version guess that has now
        // been wrong twice, and the debounce in performCopy makes the
        // double-bind harmless where the control path does work.
        let tapHandler = CodeCopyTapHandler(perform: performCopy)
        let tap = UITapGestureRecognizer(target: tapHandler, action: #selector(CodeCopyTapHandler.handleTap))
        tap.cancelsTouchesInView = false
        copyButton.addGestureRecognizer(tap)
        objc_setAssociatedObject(copyButton, &Self.copyTapHandlerKey, tapHandler, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
        container.addSubview(copyButton)

        container.frame.origin.y = Self.topMargin
        wrapper.addSubview(container)
        wrapper.frame = CGRect(x: 0, y: 0, width: width, height: totalHeight + Self.topMargin + Self.bottomMargin)

        return wrapper
    }

    /// Update the code text in an existing view created by `makeView(width:)` without recreating.
    func updateExistingView(_ wrapper: UIView) {
        guard let container = wrapper.subviews.first else { return }
        guard let scrollView = container.subviews.first(where: { $0 is UIScrollView }) as? UIScrollView else { return }
        guard let codeTextView = scrollView.subviews.first(where: { $0 is UITextView }) as? UITextView else { return }

        let codeStyle = NSMutableParagraphStyle()
        codeStyle.lineSpacing = 4
        codeStyle.lineBreakMode = .byClipping
        let codeAttr = NSAttributedString(string: code, attributes: [
            .font: theme.codeBlockFont,
            .foregroundColor: theme.codeBlockTextColor,
            .paragraphStyle: codeStyle,
        ])
        codeTextView.attributedText = codeAttr

        let fitting = codeTextView.sizeThatFits(CGSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude))
        codeTextView.frame.size = fitting
        scrollView.contentSize = fitting

        // Recalculate heights to match attachmentBounds logic
        let topOffset: CGFloat = (language != nil && !language!.isEmpty) ? 28 : 12
        let maxCodeHeight: CGFloat = 400 - topOffset - 12
        let scrollHeight = min(fitting.height, maxCodeHeight)
        let bottomPadding: CGFloat = 12
        // [V60-ZHAO-CB] 流式增高时容器宽最小 50 兜底(zhaoxiufei 3ccdff6 同款)
        let scrollWidth = max(container.frame.width, 50)
        let newScrollFrame = CGRect(x: 0, y: topOffset, width: scrollWidth, height: scrollHeight + bottomPadding)
        let totalHeight = topOffset + scrollHeight + bottomPadding

        // [CodeBlockGrow] Animate the visible code-frame growing taller as more
        // lines stream in, instead of snapping. The wrapper's LOGICAL height is
        // set immediately (synchronously) because the caller reads
        // `view.frame.size.height` right after this returns to lay out the
        // TextKit attachment slot + the enclosing cell — animating that would
        // desync the code frame from the text flow. Only the wrapper's visible
        // children (the rounded background container + its scroll view) animate
        // their height, so the box smoothly extends while layout stays exact.
        // [T-codeblock-hide-idle-scrollbars] Re-evaluate on every update: a block
        // that fitted a moment ago starts scrolling once streaming pushes it past
        // maxCodeHeight, and a re-render with less content goes back to fitting.
        Self.syncScrollability(scrollView,
                               contentSize: fitting,
                               visibleWidth: container.frame.width,
                               scrollHeight: scrollHeight)

        let heightGrew = totalHeight > container.frame.size.height + 0.5
        wrapper.frame.size.height = totalHeight + Self.topMargin + Self.bottomMargin
        let applyChildFrames = {
            scrollView.frame = newScrollFrame
            container.frame.size.height = totalHeight
        }
        if heightGrew {
            UIView.animate(withDuration: 0.20,
                           delay: 0,
                           options: [.curveEaseOut, .allowUserInteraction, .beginFromCurrentState],
                           animations: applyChildFrames)
        } else {
            applyChildFrames()
        }

        // Auto-scroll to bottom during streaming
        let bottomY = scrollView.contentSize.height - scrollView.bounds.height
        if bottomY > 0 {
            scrollView.contentOffset = CGPoint(x: scrollView.contentOffset.x, y: bottomY)
        }
    }
}

// MARK: - Table Attachment

final class TableAttachment: NSTextAttachment {
    private(set) var alignments: [RawTableColumnAlignment]
    private(set) var rows: [RawTableRow]
    let theme: SelectableMarkdownTheme
    /// Handler for opening URLs from links in table cells.
    var onOpenURL: ((URL) -> Void)?

    /// Shared NSDataDetector used to find bare URLs that the markdown
    /// parser left as `.text` (cmark-gfm autolink misses on CJK / full-
    /// width adjacency). Compiled once — initializer can throw, hence
    /// the `try?`. Reused across every table cell in the app.
    static let linkDataDetector: NSDataDetector? = {
        try? NSDataDetector(types: NSTextCheckingResult.CheckingType.link.rawValue)
    }()
    /// Set when `update(...)` mutates content in place. Tells the parent
    /// updateAttachmentViews path that the existing rendered TableScrollView
    /// needs to be rebuilt to reflect the new rows/alignments. Mirrors
    /// `ImageAttachment.needsViewRebuild`. Reset by the consumer after the
    /// view is recreated.
    var needsViewRebuild: Bool = false
    /// Set when the content/layout changed in place; updateUIView reads this
    /// to invalidate just the attachment's character range in the parent
    /// UITextView's layoutManager (instead of the whole document).
    var needsLayoutInvalidation: Bool = false

    /// Horizontal scroll offset the user last reached on this table,
    /// re-applied inside every freshly-built view so the left/right scroll
    /// position survives streaming redraws. In-memory only (lives on this
    /// attachment, which keeps its object identity across streaming
    /// `update(...)` calls); never persisted.
    ///
    /// [T-ios-table-hscroll-offset-lost] This is PERSISTENT, not one-shot:
    /// the previous consume-once `pendingScrollOffset` + async restore lost
    /// the position whenever the next streaming rebuild fired before the
    /// async restore landed — the capture then read a transient offset of 0,
    /// declined to re-capture, and the restore targeted the already-removed
    /// old view. Now the live TableScrollView pushes every user-driven
    /// offset change here (see `onUserScroll` wiring in `makeView`), and
    /// `makeView` re-applies it synchronously without clearing it.
    var preservedScrollOffset: CGPoint?

    /// Walk a `makeView`-produced wrapper to its inner TableScrollView so the
    /// rebuild path can read/restore `contentOffset`. The wrapper holds exactly
    /// one TableScrollView subview (see `makeView`).
    static func tableScrollView(in wrapper: UIView) -> TableScrollView? {
        if let direct = wrapper as? TableScrollView { return direct }
        return wrapper.subviews.compactMap { $0 as? TableScrollView }.first
    }

    /// Monotonic counter bumped on every `update(...)`. The parent textView's
    /// `invalidateCellSizeIfNeeded` includes the sum of all TableAttachments'
    /// generations in its dedup fingerprint — without this, a streaming
    /// table whose rows/cols change but whose surrounding text (and thus
    /// `textStorage.length`) doesn't would be skipped by the
    /// "storageLen+width unchanged → no remeasure" early-exit, leaving the
    /// layout manager with the original (smaller) attachment bounds and
    /// producing the "table renders single-column / extra rows missing"
    /// symptom we hit during the watchdog repro.
    private(set) var contentGeneration: UInt64 = 0

    init(alignments: [RawTableColumnAlignment], rows: [RawTableRow], theme: SelectableMarkdownTheme) {
        self.alignments = alignments
        self.rows = rows
        self.theme = theme
        super.init(data: nil, ofType: nil)
        self.image = Self.transparentImage
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    /// Replace the table's content while keeping the same NSTextAttachment
    /// object identity. Crucial during streaming markdown: when only the table
    /// grows (e.g. one more cell character per token), preserving identity
    /// keeps the SelectableMarkdownView fast-path's prefix `isEqual` check
    /// happy, so we no longer fall back to `ensureLayout` over the entire
    /// message every chunk.
    func update(alignments: [RawTableColumnAlignment], rows: [RawTableRow]) {
        // [T-ios-table-hscroll-stream-interrupt] No-op when the content is
        // identical. The caller's hash-based routing normally sends equal
        // content to the cache-hit path instead of here, but if it ever
        // lands here, setting needsViewRebuild would tear down (and cancel
        // any in-flight horizontal scroll on) an already up-to-date
        // TableScrollView for nothing.
        if alignments == self.alignments && rows == self.rows { return }
        // HangFix(2026-05-14) — During streaming, this method fires on every
        // token chunk while a partial table is on screen. Wiping cachedLayout
        // unconditionally means each subsequent attachmentBounds callback
        // (TextKit1 calls it many times per fillLayoutHole pass) re-runs a
        // full per-cell NSAttributedString.boundingRect measurement. Even
        // a 4-row × 2-col table at small attrLen amplifies into seconds of
        // main-thread time when the typesetter loops on width probing.
        //
        // The previous-pass layout is still visually accurate if no new row
        // arrived (only cell content grew), AND it's still close-enough to
        // accurate even when one row was appended (the typesetter will fix
        // up the final size on the next real layout). We retain it in both
        // cases — the cell will re-measure naturally when `computeLayout`
        // gets called on a different width or when an actual size change
        // forces it. The transient stale height for one frame is invisible
        // versus a 1-2s hang on every streaming chunk.
        let oldRowCount = self.rows.count
        let oldColCount = self.alignments.count
        self.alignments = alignments
        self.rows = rows
        let structureChanged = rows.count != oldRowCount || alignments.count != oldColCount

        // [T-ios-table-streaming-width] Check whether the cached column widths
        // are stale. The HangFix (2026-05-14) only invalidated on row/column
        // COUNT changes, but during streaming a row's content grows from
        // partial to complete (same row count). The cached column widths from
        // the partial content are too narrow → columns wrap / emoji get
        // clipped. We track the max character count per column at cache time;
        // when any column's widest cell grows longer, the cache is stale.
        // This is O(rows × cols) integer comparisons — no hashing, no layout,
        // no measurement — so it stays cheap on every streaming token.
        let colCount = alignments.count
        var currentMax = [Int](repeating: 0, count: colCount)
        for row in rows {
            for (ci, cell) in row.cells.enumerated() where ci < colCount {
                currentMax[ci] = max(currentMax[ci], cell.content.plainText.count)
            }
        }
        let contentGrew: Bool
        if cachedLayout == nil {
            contentGrew = false
        } else if currentMax.count != cachedMaxCharPerCol.count {
            contentGrew = true
        } else {
            contentGrew = zip(currentMax, cachedMaxCharPerCol).contains { $0 > $1 }
        }
        if structureChanged || contentGrew {
            self.cachedLayout = nil
        }
        // Always mark for view rebuild so SelectableTableView's row VStack
        // can re-create row subviews with new cell content. Bounds reuse
        // is independent of view rebuild.
        self.needsViewRebuild = true
        // Layout invalidation needed when structure changes (rowHeights array
        // shape) or content grew wider (column widths stale) — even when
        // cachedLayout was already nil, the textView layout manager needs to
        // know the attachment bounds changed.
        self.needsLayoutInvalidation = structureChanged || contentGrew
        self.contentGeneration &+= 1
    }

    /// Tab-separated plain text representation of the table (rows joined by `\n`).
    func plainText() -> String {
        let colCount = alignments.count
        return rows.map { row in
            row.cells.prefix(colCount).map { $0.content.plainText }.joined(separator: "\t")
        }.joined(separator: "\n")
        // [T-md-cjk-emphasis-pairs] Strip flanking-fix spacers (see
        // plainTextWithTables) so table copies stay clean too.
        .replacingOccurrences(of: "\u{200B}", with: "")
        .replacingOccurrences(of: "\u{200A}", with: "")
    }

    private static let transparentImage: UIImage = {
        UIGraphicsImageRenderer(size: CGSize(width: 1, height: 1)).image { _ in }
    }()

    /// Spacing controlled by RenderedBlock margins; no extra padding inside attachment
    static let verticalMargin: CGFloat = 0
    static let minRowHeight: CGFloat = 36
    static let cellPaddingH: CGFloat = 16
    static let cellPaddingV: CGFloat = 8

    /// Narrowest real (non-probe) attachment width observed process-wide, used as
    /// the height-measurement fallback for a first-appearance probe that races
    /// ahead of any real-width pass. Seeded below any real chat-bubble width so a
    /// probe never returns a height that clips the last table row.
    /// [ios_session_open_last_cell_occluded]
    nonisolated(unsafe) static var narrowestRealWidth: CGFloat = 380

    /// [V50-PINW] v18 段钉宽后的**目标净宽**(0 = 从未钉过)。
    ///
    /// 【为什么需要它】v49 归因(minis-2026-10-04 2.log): 钉宽 143/143 生效,
    /// 但下一 tick 就被 attachment 链按 `lineFrag.width`(= 脏宽 390) 推回。
    /// `lineFrag.width` 由 UIKit 合成, 读的是**当前** textContainer 宽 ——
    /// 而 v18 的钉宽写在 layoutSubviews 内, **时序上晚于** UIKit 问宽度,
    /// 于是 attachment 每次拿到的都是没被钉的 390(实测 usableWidth=389)。
    /// 测高链走 netW=358(147/147 零例外), 排版链走 389 ⇒ 两条链不同源,
    /// 行碎片按 389 排而 needH 按 358 算, 差出 75pt 空壳(用户看到的卡字)。
    ///
    /// 【形态与 narrowestRealWidth 同构】刻意沿用既有的
    /// `nonisolated(unsafe) static var` 形态 —— 它是本类里"跨实例共享
    /// 宽度口径"的既有先例(见其上方的 [ios_session_open_last_cell_occluded]
    /// 说明), 新通道照同样的规矩写, 不引入新的并发形态。
    /// `nonisolated(unsafe)` 在此是安全的: CGFloat 读写不撕裂, 且
    /// attachmentBounds 与 layoutSubviews 同在主线程。
    nonisolated(unsafe) static var ios15PinnedW: CGFloat = 0

    /// A standalone adaptive table is not in the collection view that set ios15PinnedW.
    fileprivate var exportTableWidth: CGFloat?

    /// Cached layout computed for a given width, reused by both attachmentBounds and makeView.
    private var cachedLayout: TableLayout?
    /// Per-column maximum cell character count at the time `cachedLayout` was
    /// computed. When any column's widest cell grows longer during streaming,
    /// the cached column widths may be too narrow → must recompute. Using
    /// character counts (not a full content hash) keeps the check O(cells)
    /// per token — cheaper than Hasher over all plainText.
    private var cachedMaxCharPerCol: [Int] = []

    // MARK: - [T-ios-attachbounds-cold-cache] Process-wide layout cache
    //
    // `cachedLayout` above is PER-INSTANCE. On scroll deceleration the
    // collection view recycles cells; the per-cell renderer wipes/rebuilds
    // attachments (isNewMessage CACHE-WIPE), so a TableAttachment landing into
    // view at decel-stop often starts with `cachedLayout == nil` and every
    // `attachmentBounds` typesetter probe is a cold miss → a burst of per-cell
    // `boundingRect` measurement on the landing frame (the 100–190ms decel
    // jank, confirmed via [ScrollDecel]+[AttachBoundsHot] device logs).
    //
    // `computeLayout` is a PURE function of (rows, alignments, theme font,
    // bucketed width). Cache its result process-wide keyed by that signature
    // so an identical table — same content, same width — that was measured by
    // ANY earlier cell is reused instantly instead of cold-measured again.
    // LRU-bounded; pure layout values (no view refs) so it's cheap to retain.
    private struct LayoutCacheKey: Hashable {
        let contentSig: Int
        let widthBucket: Int   // width snapped to 4pt to fold typesetter probe jitter
    }
    nonisolated(unsafe) private static var sharedLayoutCache: [LayoutCacheKey: TableLayout] = [:]
    nonisolated(unsafe) private static var sharedLayoutLRU: [LayoutCacheKey] = []
    private static let sharedLayoutCacheCap = 256
    nonisolated(unsafe) private static var sharedLayoutHits: Int = 0
    nonisolated(unsafe) private static var sharedLayoutMisses: Int = 0
    nonisolated(unsafe) private static var sharedLayoutLastFlush: CFAbsoluteTime = 0

    /// Stable content signature for the shared layout cache. Folds the full
    /// cell text + alignments + header-font size (layout depends on all three).
    private var layoutContentSignature: Int {
        var h = Hasher()
        h.combine(alignments)
        h.combine(theme.baseFontSize)
        if let exportTableWidth { h.combine(exportTableWidth) } // page-capped wrapping is export-only
        for row in rows {
            for cell in row.cells { h.combine(cell.content.plainText) }
            h.combine(0x1E)  // row separator so cell regrouping changes the hash
        }
        return h.finalize()
    }

    /// [V46-ATTACH] 只读访问器: 把 private 的 cachedLayout 的总高暴露给诊断段。
    /// 纯诊断用, **没有 setter** —— 结构上不可能从这里改缓存。
    var attV46CachedTotalH: CGFloat { cachedLayout?.totalHeight ?? -1 }
    /// [V46-ATTACH] 缓存自算宽度(0 = 从未算过)。用于判断缓存是不是在别的
    /// 宽度下留下的陈旧值(D1 的另一半)。
    var attV46CachedWidth: CGFloat { cachedLayout?.width ?? 0 }

    /// Discard the cached layout so the next `computeLayout` / `attachmentBounds`
    /// recomputes column widths and row heights for whatever width is current.
    /// Called from `layoutSubviews` when the textContainer width changes
    /// (rotation, size-class change) — without it the table reuses the original
    /// portrait-width columns and the visible table frame stays at the old
    /// width on the new orientation.
    func invalidateCachedLayoutForWidthChange() {
        cachedLayout = nil
        needsViewRebuild = true
        needsLayoutInvalidation = true
        contentGeneration &+= 1
    }

    struct TableLayout {
        let width: CGFloat
        let columnWidths: [CGFloat]
        let rowHeights: [CGFloat]
        let tableWidth: CGFloat
        var totalHeight: CGFloat { rowHeights.reduce(0, +) + 2 }
    }

    /// The single-line widths before the last column expands to fill its container.
    /// Sharing this measurement keeps adaptive exports in sync with chat layout.
    private func measuredColumnWidths(maximum: CGFloat = .infinity) -> [CGFloat] {
        let colCount = alignments.count
        var columnWidths = [CGFloat](repeating: 80, count: colCount)
        for (rowIdx, row) in rows.enumerated() {
            for (colIdx, cell) in row.cells.enumerated() where colIdx < colCount {
                let text = cell.content.plainText
                let font: UIFont = rowIdx == 0
                    ? .systemFont(ofSize: theme.baseFontSize, weight: .semibold)
                    : .systemFont(ofSize: theme.baseFontSize)
                let size = (text as NSString).size(withAttributes: [.font: font])
                let requested = ceil(size.width) + Self.cellPaddingH * 2 + 12
                columnWidths[colIdx] = min(maximum, max(columnWidths[colIdx], requested))
            }
        }
        return columnWidths
    }

    func naturalTableWidth() -> CGFloat {
        measuredColumnWidths().reduce(0, +)
    }

    func computeLayout(for width: CGFloat, persist: Bool = true) -> TableLayout {
        if let cached = cachedLayout, cached.width == width {
            return cached
        }

        // HangFix(2026-05-13) — if we already have a cached layout at a
        // *different* width, return the cached totalHeight at the new
        // width. The typesetter explicitly asks for attachment bounds at
        // many slightly different proposed widths during fillLayoutHole;
        // every miss currently runs a full per-cell `NSAttributedString
        // boundingRect` measurement, and a 6-table cell can clock several
        // hundred ms per pass. When fillLayoutHole loops on width probing
        // those passes stack up into the 1+second hang the user sees
        // whenever a table is on screen. Returning the cached height at
        // any width-near-enough satisfies the typesetter cheaply —
        // visually identical because table content didn't change.
        //
        // The only path that *needs* a fresh measurement is when the
        // attachment's data (`rows`/`alignments`) has been mutated, which
        // we handle by setting `cachedLayout = nil` inside `update(...)`.
        if let cached = cachedLayout, !cached.columnWidths.isEmpty {
            // [RotationTableFix] Only reuse the cached column widths when
            // the requested width is "close enough" to the canonical cached
            // width — within 25%. This preserves the HangFix's typesetter-
            // probe optimisation (those probes are within a few points of
            // the real width) while ensuring a real rotation (portrait 397
            // → landscape 899 ≈ 2.2×) recomputes columns. Without this
            // bound, a table cached at portrait width keeps the narrow
            // columns when the bubble expands to landscape, so the table
            // visually stays at the old width even though the cell bubble
            // is now twice as wide.
            let canonical = cached.width
            let relDelta = abs(canonical - width) / max(canonical, 1)
            if relDelta < 0.25 {
                // Reuse: build a new TableLayout that pretends to be sized for
                // the requested width but shares row heights and column ratios
                // with the cached one. Don't persist — keep the canonical
                // cached version intact.
                return TableLayout(
                    width: width,
                    columnWidths: cached.columnWidths,
                    rowHeights: cached.rowHeights,
                    tableWidth: cached.tableWidth
                )
            }
            // Fall through to a fresh column/row computation below — the
            // cached columns are too narrow/wide for the new requested
            // width (a rotation has happened).
        }

        // [T-ios-attachbounds-cold-cache] Per-instance cachedLayout missed
        // (this is a freshly-built / recycled attachment). Before paying for a
        // full per-cell measurement, try the process-wide cache: an identical
        // table at this width measured by any earlier cell can be reused as-is.
        // computeLayout is a pure function of content+width, so this is safe.
        let sharedKey = Self.LayoutCacheKey(contentSig: layoutContentSignature, widthBucket: Int((width / 4).rounded()))
        if let shared = Self.sharedLayoutCache[sharedKey] {
            Self.sharedLayoutHits &+= 1
            Self.flushSharedLayoutStatsIfNeeded()
            // Rebuild a layout at the exact requested width sharing the cached
            // column widths / row heights (width bucket folds ≤4pt jitter).
            let reused = TableLayout(width: width, columnWidths: shared.columnWidths, rowHeights: shared.rowHeights, tableWidth: shared.tableWidth)
            if persist {
                cachedLayout = reused
                Self.touchSharedLayoutLRU(sharedKey)
            }
            return reused
        }
        Self.sharedLayoutMisses &+= 1

        let colCount = alignments.count
        // [TableColumnCap] Per-column soft maximum at 500% of available width.
        // Only wrap when a single column requests more than 5× the container
        // — typical tables stay on one line per row even when much wider than
        // the viewport (horizontal scroll handles overflow). Without any cap
        // a stray prose line misclassified as a continuation row could blow
        // the column up to tens of thousands of points. Tighter caps (100%,
        // 200%) caused well-formed tables to wrap and produce uneven row
        // heights — user feedback 2026-05-13.
        var columnWidths = measuredColumnWidths(maximum: width * 5)

        var contentWidth = columnWidths.reduce(0, +)
        // An adaptive export cannot be scrolled. If the page cap is narrower
        // than the table, shrink the part above each column's minimum in
        // proportion, then measure heights with those actual cell widths.
        if exportTableWidth != nil, contentWidth > width, colCount > 0 {
            let minimum = min(80, floor(width / CGFloat(colCount)))
            if minimum >= Self.cellPaddingH * 2 + theme.baseFontSize {
                let reserved = minimum * CGFloat(colCount)
                let fraction = max(0, width - reserved) / (contentWidth - reserved)
                columnWidths = columnWidths.map { minimum + ($0 - minimum) * fraction }
                contentWidth = width
            }
        }
        let tableWidth = max(contentWidth, width)
        if tableWidth > contentWidth, colCount > 0 {
            columnWidths[colCount - 1] += tableWidth - contentWidth
        }

        // Calculate per-row heights based on text wrapping within column widths
        var rowHeights = [CGFloat](repeating: Self.minRowHeight, count: rows.count)
        for (rowIdx, row) in rows.enumerated() {
            for (colIdx, cell) in row.cells.enumerated() where colIdx < colCount {
                let font: UIFont = rowIdx == 0
                    ? .systemFont(ofSize: theme.baseFontSize, weight: .semibold)
                    : .systemFont(ofSize: theme.baseFontSize)
                let cellWidth = columnWidths[colIdx] - Self.cellPaddingH * 2
                let attrStr = renderCellInlines(cell.content, baseFont: font)
                let boundingRect = attrStr.boundingRect(
                    with: CGSize(width: cellWidth, height: .greatestFiniteMagnitude),
                    options: [.usesLineFragmentOrigin, .usesFontLeading],
                    context: nil
                )
                let needed = ceil(boundingRect.height) + Self.cellPaddingV * 2
                rowHeights[rowIdx] = max(rowHeights[rowIdx], needed)
            }
        }

        let layout = TableLayout(width: width, columnWidths: columnWidths, rowHeights: rowHeights, tableWidth: tableWidth)
        if persist {
            cachedLayout = layout
            // Snapshot per-column max char counts so `update()` can detect
            // when streaming content grew wider than what was measured here.
            var maxChars = [Int](repeating: 0, count: colCount)
            for row in rows {
                for (ci, cell) in row.cells.enumerated() where ci < colCount {
                    maxChars[ci] = max(maxChars[ci], cell.content.plainText.count)
                }
            }
            cachedMaxCharPerCol = maxChars
            // [T-ios-attachbounds-cold-cache] Populate the process-wide cache
            // (only for real, persisted widths — never the 32_768 probe, which
            // computeLayout never persists) so the NEXT recycled cell showing
            // this same table at this width skips the measurement entirely.
            Self.storeSharedLayout(layout, key: sharedKey)
        }
        Self.flushSharedLayoutStatsIfNeeded()
        return layout
    }

    // MARK: - [T-ios-attachbounds-cold-cache] Shared layout cache helpers

    private static func touchSharedLayoutLRU(_ key: LayoutCacheKey) {
        if let pos = sharedLayoutLRU.firstIndex(of: key) { sharedLayoutLRU.remove(at: pos) }
        sharedLayoutLRU.append(key)
    }

    private static func storeSharedLayout(_ layout: TableLayout, key: LayoutCacheKey) {
        sharedLayoutCache[key] = layout
        touchSharedLayoutLRU(key)
        while sharedLayoutLRU.count > sharedLayoutCacheCap, let oldest = sharedLayoutLRU.first {
            sharedLayoutLRU.removeFirst()
            sharedLayoutCache.removeValue(forKey: oldest)
        }
    }

    /// [T-ios-attachbounds-cold-cache] 1Hz hit/miss summary so we can confirm
    /// the cold-cache storm is gone (high hit ratio during decel) without
    /// per-call log spam. DEBUG-only.
    private static func flushSharedLayoutStatsIfNeeded() {
        #if DEBUG
        let now = CACurrentMediaTime()
        guard now - sharedLayoutLastFlush > 1.0, (sharedLayoutHits + sharedLayoutMisses) > 0 else { return }
        AppLogger(category: "AttachBoundsHot").info("[SharedLayoutCache] last1s hits=\(sharedLayoutHits) misses=\(sharedLayoutMisses) size=\(sharedLayoutCache.count)/\(sharedLayoutCacheCap)")
        sharedLayoutHits = 0
        sharedLayoutMisses = 0
        sharedLayoutLastFlush = now
        #endif
    }

    override func attachmentBounds(for textContainer: NSTextContainer?, proposedLineFragment lineFrag: CGRect, glyphPosition position: CGPoint, characterIndex charIndex: Int) -> CGRect {
        // Use a slightly reduced width to prevent UIKit NSLayoutManager from
        // entering an infinite _fillLayoutHole loop when the attachment spans
        // the full line fragment width.  Also snap to 1pt grid so tiny floating-
        // point variations between layout passes hit the cached layout.
        // [V50-UNIFY] 宽度同源: 优先用 v18 钉好的净宽, 而不是 UIKit 合成��
        // `lineFrag.width`(它在钉宽之前就被问, 实测恒为脏宽 390)。
        //
        // ★三条红线:
        //   R1 **probe 路径完全不走这里** —— `isOversizedProbe` 判定仍在下方
        //      原位, 100_000 哨兵与 32_768 钳位都没动 ⇒
        //      [ios_session_open_last_cell_occluded] 的"末行被裁"修复不回退。
        //   R2 只读 `ios15PinnedW`, **不改 `lineFrag.width` 的用法** ——
        //      那个 `floor(w)-1` 是 UIKit 防 `_fillLayoutHole` 的既有约定,
        //      动它会重演 v37 的 fillLayoutHole 11918ms 卡死。
        //   R3 回落必须干净: 钉宽通道为 0(从未钉过, 如 v49 之前的老路径)
        //      就原样用 `lineFrag.width`, 行为与本版之前完全一致。
        //
        // 为什么减 1: 保持与原式 `floor(w)-1` 同构 —— 那个 -1 是 UIKit
        // 约定的安全余量, 换成钉宽后仍要减, 否则表格会宽到触发 fillLayoutHole。
        // ★probe 判定必须**先于**本段求值(否则下面诊断读不到它, 且
        //   probe 路径会误用钉宽净宽 = R1 被破)。原判定保持在下方
        //   `isOversizedProbe` 那一行, 这里只做一次**不改变语义**的提前取值:
        //   表达式与下方逐字相同(>= 100_000), 不是新增判定。
        let _v50IsProbe = lineFrag.width >= 100_000
        let _v50Pinned = _v50IsProbe ? 0 : (exportTableWidth ?? Self.ios15PinnedW)
        let usableWidth: CGFloat = _v50Pinned > 1
            ? floor(_v50Pinned) - 1
            : floor(lineFrag.width) - 1
        if _v50Pinned > 1 {
            do {
                struct _UniDiag { static var last: CFTimeInterval = 0 }
                let _un = CACurrentMediaTime()
                if _un - _UniDiag.last > 0.5 {
                    _UniDiag.last = _un
                    NSLog("[V50-UNIFY] used=%.1f (pinned=%.1f) lineFrag=%.1f",
                          usableWidth, _v50Pinned, lineFrag.width)
                }
            }
        }
        guard usableWidth > 0 else {
            return CGRect(x: 0, y: 0, width: ios15ClampProbeWidth(lineFrag.width, textContainer: textContainer), height: Self.minRowHeight)
        }
        // [TableProbeFix] SwiftUI / UIHostingConfiguration's intrinsic-size
        // probing pass calls `attachmentBounds` with a synthesized lineFrag
        // width of `CGFloat.greatestFiniteMagnitude` (10_000_000pt). If we
        // cache the resulting layout — whose last column has been stretched
        // to fill ~10M points — the typesetter produces a glyph rect of
        // width 9_999_999 for the attachment, which then feeds `makeView`
        // and `updateAttachmentViews`. Clamp to 32_768pt and don't persist
        // the probe layout so subsequent real-width measurements aren't
        // poisoned.
        let isOversizedProbe = lineFrag.width >= 100_000
        let clampedWidth = isOversizedProbe ? min(usableWidth, 32_768) : usableWidth
        // [TableProbeHeightFix] The HEIGHT we return must reflect how the table
        // wraps at the REAL display width, not at the probe's 32_768pt. At 32_768
        // every column is wide enough that no cell wraps, so totalHeight collapses
        // to the single-line minimum — e.g. a 6-row table that is 238pt at the real
        // 369pt width measures only 218pt under the probe (one row's worth short).
        // SwiftUI's intrinsic-size probe consumes THIS returned height for the
        // cell's self-size, so on first appearance the table cell is laid out one
        // row too short and the bottom row is clipped until a scroll forces a
        // re-measure at the real width. Fix: on a probe, compute the height at a
        // realistic width, NOT the probe's 32_768pt. Width sources, in order:
        //   1. the real textContainer width — valid even during a probe (only the
        //      proposed lineFragment is synthesized to 10M, the container keeps its
        //      true width). This is the crucial first-appearance source: on the
        //      VERY first probe there is no cached layout yet, and the previous
        //      fallback (clampedWidth=32_768) still collapsed wrapping → one row
        //      short → the persistent "missing a row" the user still saw.
        //   2. the last real (non-probe) width we measured (cachedLayout).
        //   3. a conservative bubble-width cap as a last resort.
        // The RETURNED width stays the probe's clampedWidth so SwiftUI's max-width
        // discovery is unaffected. [ios_session_open_last_cell_occluded]
        let containerRealWidth: CGFloat? = {
            guard let w = textContainer?.size.width, w > 0, w < 100_000 else { return nil }
            return floor(w) - 1
        }()
        let lastRealWidth = cachedLayout.map { $0.width }.flatMap { $0 < 100_000 ? $0 : nil }
        // Remember the narrowest real width this attachment has ever been asked
        // about, across instances — the first non-probe pass records it, and any
        // probe that races AHEAD of that pass (the first-appearance case where
        // cachedLayout is still nil and textContainer reports no usable width)
        // falls back to it. A narrower width can only ADD wrapping (taller table),
        // so erring narrow guarantees we never return a height that is one row too
        // short — at worst the first frame reserves a little extra space, which a
        // later real-width measure trims. The seed (380) is < any real chat bubble
        // width on phone or pad, so it is a safe "never clip" floor.
        // [ios_session_open_last_cell_occluded]
        if !isOversizedProbe, usableWidth > 0 {
            Self.narrowestRealWidth = min(Self.narrowestRealWidth, usableWidth)
        }
        let heightWidth = isOversizedProbe
            ? (containerRealWidth ?? lastRealWidth ?? Self.narrowestRealWidth)
            : clampedWidth
        // TEMP(2026-05-13) — count attachmentBounds invocations + elapsed
        // time so a 1Hz hang on a 6-table cell shows up as e.g.
        // "[AttachBoundsHot] tables=6 calls=180 totalMs=850" — 6 tables ×
        // 30 calls/sec × ~4ms each. This pinpoints the typesetter feedback
        // loop: each fillLayoutHole inside `setFrame` re-asks every
        // attachment for its bounds, and our cache only helps when width
        // didn't change.
        let t0 = CACurrentMediaTime()
        // REPRO-DIAG(2026-05-16): record cache hit BEFORE the call (computeLayout
        // mutates cachedLayout on first miss, so we must check first).
        let _diagCacheHit = (cachedLayout?.width == heightWidth)
        // Persist only for genuine real-width measurements (never for a probe,
        // and never when we substituted a different width for height-only use).
        let layout = computeLayout(for: heightWidth, persist: !isOversizedProbe)
        let elapsed = CACurrentMediaTime() - t0
        Self.attachBoundsHotPath_record(elapsed: elapsed, cacheHit: _diagCacheHit, rows: rows.count, cols: alignments.count)
        let height = layout.totalHeight + Self.verticalMargin * 2
        // [IOS15-FIX-TABLE-PROBE v28] probe 返回宽 32768 在 iOS15 上把 superview
        // frame 撑爆 (log11: sv0 宽 32768 → 白色巨块盖住内容 + 表格显示不全)。
        // 钳到真实容器宽: iOS15 气泡宽已硬钉 358, 无需 SwiftUI max-width 发现。
        // [V38B-TABLEWIDTH] 表格返回宽的最终出口再钳一道。
        //
        // v37 只拦 >= 100_000 的 10M 哨兵值; 但表格在**非 probe** 路径下按
        // usableWidth = floor(lineFrag.width) - 1 自行算宽, 得到一个"看起来合法"
        // 的超宽值 —— minis-2026-10-03 6.log 实测 1096 (= 表格真实内容宽,
        // 不是哨兵值, 所以 v37 的守卫拦不住)。它进 superview.frame 后:
        //   TextKit 按 1096 排版不换行 → 高度算小 → 末行被裁 448pt (病根 A);
        //   每帧超宽↔正常宽拉锯 → 终端框卡顿 (病根 C)。
        //
        // 这里把上限从"哨兵值阈值"改成"真实容器宽": 表格是块级内容, 本就该按
        // 容器宽排版, 任何超过容器宽的返回值都是错的(容器内放不下)。
        // 正常路径 usableWidth <= containerRealWidth 时 max() 取原值, 行为不变。
        let _v38Cap: CGFloat = containerRealWidth ?? lastRealWidth ?? Self.narrowestRealWidth
        let returnWidth = min(usableWidth, max(1, _v38Cap))
        return CGRect(x: 0, y: 0, width: returnWidth, height: height)
    }

    // TEMP(2026-05-13) — bucket per-second invocation counts for
    // attachmentBounds. Flushed when the 1Hz fillLayoutHole loop hits.
    nonisolated(unsafe) private static var hotCallCount: Int = 0
    nonisolated(unsafe) private static var hotTotalMs: Double = 0
    nonisolated(unsafe) private static var hotLastFlush: CFAbsoluteTime = 0
    // REPRO-DIAG(2026-05-16): finer-grained counters — cache hit/miss and
    // max single-call ms so we can tell whether each call is fast (cache hit)
    // or expensive (computeLayout cell measurement on every call).
    nonisolated(unsafe) private static var hotCacheHits: Int = 0
    nonisolated(unsafe) private static var hotCacheMisses: Int = 0
    nonisolated(unsafe) private static var hotMaxMs: Double = 0
    nonisolated(unsafe) private static var hotSlowEmittedThisSec: Int = 0
    static func attachBoundsHotPath_record(elapsed: CFTimeInterval, cacheHit: Bool = false, rows: Int = 0, cols: Int = 0) {
        hotCallCount &+= 1
        let ms = elapsed * 1000
        hotTotalMs += ms
        if ms > hotMaxMs { hotMaxMs = ms }
        if cacheHit { hotCacheHits &+= 1 } else { hotCacheMisses &+= 1 }
        // REPRO-DIAG(2026-05-16): single-call slow path — anything ≥5ms is
        // unusual for cache-hit and worth investigating. Cap to 8 events/sec
        // so a true hang storm doesn't flood the log.
        if ms >= 5 && hotSlowEmittedThisSec < 8 {
            hotSlowEmittedThisSec &+= 1
            LoggingManager.shared.writeRawLine(
                category: "AttachBoundsHot",
                level: "WARN",
                message: "[TEMP-DIAG][AttachBoundsSlow] ms=\(String(format: "%.2f", ms)) cacheHit=\(cacheHit) rows=\(rows) cols=\(cols)"
            )
        }
        let now = CFAbsoluteTimeGetCurrent()
        if now - hotLastFlush >= 1.0, hotCallCount > 0 {
            // Emit when ≥20 calls OR ≥30ms cumulative in the last window.
            if hotCallCount >= 20 || hotTotalMs >= 30 {
                LoggingManager.shared.writeRawLine(
                    category: "AttachBoundsHot",
                    level: "WARN",
                    message: "[HangFix][AttachBoundsHot] TableAttachment.attachmentBounds calls=\(hotCallCount) totalMs=\(String(format: "%.1f", hotTotalMs)) avg=\(String(format: "%.2f", hotTotalMs / Double(hotCallCount)))ms max=\(String(format: "%.2f", hotMaxMs))ms hit=\(hotCacheHits) miss=\(hotCacheMisses) in last \(String(format: "%.1f", now - hotLastFlush))s"
                )
                LoggingManager.shared.flush()
            }
            hotCallCount = 0
            hotTotalMs = 0
            hotMaxMs = 0
            hotCacheHits = 0
            hotCacheMisses = 0
            hotSlowEmittedThisSec = 0
            hotLastFlush = now
        }
    }

    // MARK: - Inline rendering for table cells

    /// Renders an array of InlineNode into an NSAttributedString with proper styling
    /// (bold, italic, links, code, etc.) matching the project's standard link style.
    private func renderCellInlines(_ inlines: [InlineNode], baseFont: UIFont) -> NSAttributedString {
        let result = NSMutableAttributedString()
        for node in inlines {
            result.append(renderCellInline(node, font: baseFont))
        }
        return result
    }

    private func renderCellInline(_ node: InlineNode, font: UIFont) -> NSAttributedString {
        let attrs: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: UIColor.label]
        switch node {
        case .text(let text):
            return NSAttributedString(string: text, attributes: attrs)
        case .softBreak:
            return NSAttributedString(string: " ", attributes: attrs)
        case .lineBreak:
            return NSAttributedString(string: "\n", attributes: attrs)
        case .code(let code):
            var codeAttrs = attrs
            // [T-md-inline-code-context-font] Same context-relative rule as
            // body inline code, keyed to the cell's font.
            codeAttrs[.font] = theme.inlineCodeFont(matching: font)
            codeAttrs[.foregroundColor] = theme.inlineCodeColor
            // [T-ios-table-inline-code-rounded] Mark inline code with BOTH the
            // custom `.inlineCodeBackground` flag (drives the rounded painter)
            // and the standard `.backgroundColor` (the rect range the painter
            // keys off). Two cell render paths consume this:
            //   - Link cells -> TableCellTextView, now backed by a
            //     MinisLayoutManager whose fillBackgroundRectArray draws the
            //     same rounded rect as body inline code (theme.inlineCodeCornerRadius=5).
            //   - Link-inert cells -> TableCellLabel, which has no layout
            //     manager; it strips `.backgroundColor` (to avoid the square
            //     fill) and paints the rounded background itself in drawText.
            // Both resolve minisInlineCodeBackgroundColor at draw time and
            // repaint on trait changes, so light/dark stay correct.
            codeAttrs[.inlineCodeBackground] = true
            codeAttrs[.backgroundColor] = minisInlineCodeBackgroundColor
            return NSAttributedString(string: code, attributes: codeAttrs)
        case .html(let h):
            return NSAttributedString(string: h, attributes: attrs)
        case .emphasis(let children):
            let italicFont = font.withTraits(.traitItalic)
            return renderCellInlines(children, baseFont: italicFont)
        case .strong(let children):
            let descriptor = font.fontDescriptor.addingAttributes([
                .traits: [UIFontDescriptor.TraitKey.weight: UIFont.Weight.bold]
            ])
            let boldFont = UIFont(descriptor: descriptor, size: font.pointSize)
            return renderCellInlines(children, baseFont: boldFont)
        case .strikethrough(let children):
            let result = NSMutableAttributedString(attributedString: renderCellInlines(children, baseFont: font))
            result.addAttribute(.strikethroughStyle, value: NSUnderlineStyle.single.rawValue, range: NSRange(location: 0, length: result.length))
            return result
        case .link(let destination, let children):
            let result = NSMutableAttributedString(attributedString: renderCellInlines(children, baseFont: font))
            let range = NSRange(location: 0, length: result.length)
            if let url = URL(string: destination) {
                result.addAttribute(.link, value: url, range: range)
            }
            result.addAttribute(.foregroundColor, value: theme.linkColor, range: range)
            result.addAttribute(.underlineStyle, value: NSUnderlineStyle.single.rawValue, range: range)
            return result
        case .image(_, let children):
            return renderCellInlines(children, baseFont: font)
        case .inlineMath(let latex):
            // Render via MathAttachment so the formula appears as an inline
            // image. The attachment starts with a transparent 1×1 image;
            // MathRenderScheduler fills in `NSTextAttachment.image` on the
            // main queue (because `inlineDrawable = true`) and the hosting
            // cell view re-assigns its `attributedText` in `onLoad` so
            // UIKit redraws with the bitmap.
            let attach = MathAttachment(latex: latex, isBlock: false, theme: theme)
            attach.inlineDrawable = true
            let result = NSMutableAttributedString(attachment: attach)
            result.addAttribute(.font, value: font, range: NSRange(location: 0, length: result.length))
            return result
        }
    }

    /// Walks an attributed string and collects every `MathAttachment`
    /// it contains. Used to post-wire async `onLoad` refreshes after the
    /// cell view is created.
    private static func collectMathAttachments(in attrStr: NSAttributedString) -> [MathAttachment] {
        var out: [MathAttachment] = []
        attrStr.enumerateAttribute(.attachment,
                                   in: NSRange(location: 0, length: attrStr.length),
                                   options: []) { value, _, _ in
            if let math = value as? MathAttachment { out.append(math) }
        }
        return out
    }

    /// Kick off async rendering for every math attachment and arrange for
    /// `refresh` to fire once on the main queue after renders complete.
    /// Multiple onLoad callbacks are coalesced via a shared flag so hundreds
    /// of completions only trigger a single `refresh` per runloop tick.
    private static func wireMathAttachments(_ attachments: [MathAttachment],
                                            cellWidth: CGFloat,
                                            rowHeight: CGFloat,
                                            attrStr: NSAttributedString,
                                            refresh: @escaping () -> Void) {
        guard !attachments.isEmpty else { return }
        // Box holding a pending-refresh flag shared by all attachments in
        // this cell. Captured by each onLoad closure.
        final class RefreshState { var pending: Bool = false }
        let state = RefreshState()
        for attachment in attachments {
            attachment.onLoad = {
                guard !state.pending else { return }
                state.pending = true
                DispatchQueue.main.async {
                    state.pending = false
                    refresh()
                }
            }
            attachment.beginRenderingIfNeeded()
        }
    }

    /// Whether an InlineNode tree contains any `.link` nodes.
    private static func containsLinks(_ inlines: [InlineNode]) -> Bool {
        for node in inlines {
            switch node {
            case .link: return true
            case .emphasis(let ch), .strong(let ch), .strikethrough(let ch), .image(_, let ch):
                if containsLinks(ch) { return true }
            default: break
            }
        }
        return false
    }

    func makeView(width: CGFloat) -> UIView {
        let wrapper = UIView()
        wrapper.backgroundColor = .clear

        // CALayer.borderColor is a CGColor and CGColor doesn't track dynamic
        // UIColor traits — once we resolve `.cgColor`, it's frozen at the
        // light/dark mode that was active *at resolution time*. When this
        // attachment view is created off-window (typical for the first
        // streaming render of a table), the trait collection is the default
        // (light mode) and resolving `UIColor.label` at 25% alpha gives a
        // near-black border that disappears against the dark message
        // background. Re-entering the session creates the view while the
        // textView is on-window with the right trait collection, which is
        // why the border returns. Use a UIScrollView subclass that
        // re-applies the layer.borderColor in `traitCollectionDidChange`.
        let scrollView = TableScrollView()
        scrollView.borderColorProvider = { [theme] traits in
            theme.tableBorderColor.resolvedColor(with: traits).cgColor
        }
        scrollView.showsHorizontalScrollIndicator = true
        scrollView.showsVerticalScrollIndicator = false
        scrollView.alwaysBounceHorizontal = false
        scrollView.alwaysBounceVertical = false
        scrollView.isScrollEnabled = true

        let stack = UIStackView()
        stack.axis = .vertical
        stack.spacing = 0

        let layout = computeLayout(for: width)
        let colCount = alignments.count
        let columnWidths = layout.columnWidths
        let rowHeights = layout.rowHeights
        let tableWidth = layout.tableWidth

        // Build a closure that copies the entire table as tab-separated text.
        let copyTable: () -> Void = { [weak self] in
            guard let self else { return }
            UIPasteboard.general.string = self.plainText()
            // [T-toast-feedback] Confirm the copy succeeded.
            MinisToast.show(AppLocalized("Table copied"))
        }

        // [T-ios-copy-table-image] Render the FULL table (all rows/cols, not
        // just the visible scroll region) to a PNG and put it on the pasteboard.
        // We snapshot the `stack` view — it lays out every row at the real
        // `tableWidth × stackHeight`, so long/wide tables come out complete.
        // Captured weakly to avoid retaining the view tree past its lifetime;
        // a fresh image-renderer draws its layer hierarchy at screen scale over
        // the resolved table background + rounded border.
        // No dedicated table-background in the theme; use the system background
        // so the copied image is legible (adapts to light/dark) behind the
        // cell text, which carries its own foreground colors.
        let tableBg = UIColor.systemBackground
        let tableBorder = theme.tableBorderColor
        let copyTableImage: () -> Void = { [weak stack] in
            guard let stack, stack.bounds.width > 0, stack.bounds.height > 0 else { return }

            // [T-ios-copy-table-image] Clear any active text selection first so
            // the snapshot doesn't capture the blue selection highlight. The
            // selection lives in a promoted TableCellTextView somewhere under
            // `stack`; walk the subtree, drop its selection, and force a synchronous
            // redraw before rendering.
            func clearSelections(_ view: UIView) {
                if let tv = view as? UITextView {
                    tv.selectedTextRange = nil
                    tv.resignFirstResponder()
                }
                view.subviews.forEach(clearSelections)
            }
            clearSelections(stack)
            stack.layoutIfNeeded()

            let bounds = stack.bounds
            // Opaque + resolve the bg for the CURRENT light/dark trait so the
            // rounded corners (and any sub-pixel gaps) are filled with the right
            // color instead of leaving transparent corners that show white on a
            // light paste target.
            let bg = tableBg.resolvedColor(with: stack.traitCollection)
            let border = tableBorder.resolvedColor(with: stack.traitCollection)
            let fmt = UIGraphicsImageRendererFormat.default()
            fmt.opaque = true
            let renderer = UIGraphicsImageRenderer(bounds: bounds, format: fmt)
            let image = renderer.image { ctx in
                // Fill the ENTIRE rect (incl. the four corners outside the
                // rounded path) so there are no transparent/white corners.
                bg.setFill()
                ctx.fill(bounds)
                // Draw the table content (rows, cells, separators).
                stack.layer.render(in: ctx.cgContext)
                // Rounded outer border as visual chrome.
                let path = UIBezierPath(roundedRect: bounds.insetBy(dx: 0.25, dy: 0.25), cornerRadius: 8)
                border.setStroke()
                path.lineWidth = 0.5
                path.stroke()
            }
            UIPasteboard.general.image = image
            // [T-toast-feedback] Confirm the image copy succeeded.
            MinisToast.show(AppLocalized("Table image copied"))
        }

        var yOffset: CGFloat = 0
        for (rowIdx, row) in rows.enumerated() {
            let rowHeight = rowHeights[rowIdx]
            let rowView = UIView()
            rowView.translatesAutoresizingMaskIntoConstraints = false

            var x: CGFloat = 0
            for (colIdx, cell) in row.cells.enumerated() where colIdx < colCount {
                let cellContentWidth = columnWidths[colIdx] - Self.cellPaddingH * 2
                let cellFrame = CGRect(x: x + Self.cellPaddingH, y: 0, width: cellContentWidth, height: rowHeight)

                let alignment: NSTextAlignment
                switch alignments[colIdx] {
                case .center: alignment = .center
                case .right: alignment = .right
                default: alignment = .left
                }

                let baseFont: UIFont = rowIdx == 0
                    ? .systemFont(ofSize: theme.baseFontSize, weight: .semibold)
                    : .systemFont(ofSize: theme.baseFontSize)

                let attrStr = NSMutableAttributedString(attributedString: renderCellInlines(cell.content, baseFont: baseFont))
                let paraStyle = NSMutableParagraphStyle()
                paraStyle.alignment = alignment
                attrStr.addAttribute(.paragraphStyle, value: paraStyle, range: NSRange(location: 0, length: attrStr.length))

                // Detect tappable links and ensure they carry an `.link`
                // attribute on the rendered string. cmark-gfm autolink
                // usually upgrades bare URLs to `.link` nodes, but boundary
                // cases (URL adjacent to CJK characters, full-width
                // punctuation, table cell edges) can leave them as `.text`
                // — in which case the AST-based `containsLinks` returns
                // false AND there's no `.link` attribute in attrStr, so we
                // fall through to TableCellLabel (link-inert) and taps die.
                // Run NSDataDetector as a belt-and-suspenders pass to add
                // `.link` attributes for any URL the parser missed, then
                // route the cell to TableCellTextView so taps work.
                // [T-table-cell-link-bug 2026-05-25]
                var hasLinks = Self.containsLinks(cell.content)
                if !hasLinks {
                    attrStr.enumerateAttribute(.link,
                                                in: NSRange(location: 0, length: attrStr.length),
                                                options: []) { value, _, stop in
                        if value != nil { hasLinks = true; stop.pointee = true }
                    }
                }
                if !hasLinks, let detector = Self.linkDataDetector {
                    let plain = attrStr.string
                    let fullRange = NSRange(location: 0, length: (plain as NSString).length)
                    let matches = detector.matches(in: plain, options: [], range: fullRange)
                    for m in matches {
                        guard let url = m.url else { continue }
                        // Don't clobber an existing `.link` attribute (e.g.
                        // from a `[text](url)` node that happened to match).
                        if attrStr.attribute(.link, at: m.range.location, effectiveRange: nil) != nil {
                            continue
                        }
                        attrStr.addAttribute(.link, value: url, range: m.range)
                        attrStr.addAttribute(.foregroundColor, value: theme.linkColor, range: m.range)
                        attrStr.addAttribute(.underlineStyle, value: NSUnderlineStyle.single.rawValue, range: m.range)
                        hasLinks = true
                    }
                }

                // Collect math attachments so we can re-kick the cell's view
                // when the async SwiftMath render finishes. Without this the
                // cell shows a 1×1 transparent placeholder forever.
                let mathAttachments = Self.collectMathAttachments(in: attrStr)

                if hasLinks {
                    let tv = TableCellTextView()
                    tv.isEditable = false
                    tv.isScrollEnabled = false
                    tv.backgroundColor = .clear
                    tv.textContainerInset = .zero
                    tv.textContainer.lineFragmentPadding = 0
                    tv.linkTextAttributes = [
                        .foregroundColor: theme.linkColor,
                        .underlineStyle: NSUnderlineStyle.single.rawValue,
                    ]
                    tv.attributedText = attrStr

                    if let onOpenURL {
                        tv.onOpenURL = onOpenURL
                    }

                    tv.frame = cellFrame
                    let textSize = tv.sizeThatFits(CGSize(width: cellFrame.width, height: .greatestFiniteMagnitude))
                    tv.frame.origin.y = (rowHeight - textSize.height) / 2
                    rowView.addSubview(tv)

                    Self.wireMathAttachments(mathAttachments, cellWidth: cellFrame.width, rowHeight: rowHeight, attrStr: attrStr) { [weak tv] in
                        guard let tv else { return }
                        tv.attributedText = attrStr
                        let ts = tv.sizeThatFits(CGSize(width: cellFrame.width, height: .greatestFiniteMagnitude))
                        tv.frame.origin.y = (rowHeight - ts.height) / 2
                    }
                } else {
                    let label = TableCellLabel()
                    label.backgroundColor = .clear
                    label.numberOfLines = 0
                    label.attributedText = attrStr
                    label.selectableAttributedText = attrStr
                    label.copyTableAction = copyTable
                    label.copyTableImageAction = copyTableImage
                    label.frame = cellFrame
                    let textSize = label.sizeThatFits(CGSize(width: cellFrame.width, height: .greatestFiniteMagnitude))
                    label.frame.size.height = textSize.height
                    label.frame.origin.y = (rowHeight - textSize.height) / 2
                    rowView.addSubview(label)

                    Self.wireMathAttachments(mathAttachments, cellWidth: cellFrame.width, rowHeight: rowHeight, attrStr: attrStr) { [weak label] in
                        guard let label else { return }
                        label.attributedText = attrStr
                        label.selectableAttributedText = attrStr
                        let ts = label.sizeThatFits(CGSize(width: cellFrame.width, height: .greatestFiniteMagnitude))
                        label.frame.size.height = ts.height
                        label.frame.origin.y = (rowHeight - ts.height) / 2
                        label.setNeedsDisplay()
                    }
                }

                // Vertical separator — full height to connect across rows
                if colIdx < colCount - 1 {
                    let sep = UIView()
                    sep.backgroundColor = theme.tableBorderColor
                    sep.frame = CGRect(x: x + columnWidths[colIdx] - 0.25, y: 0, width: 0.5, height: rowHeight)
                    rowView.addSubview(sep)
                }
                x += columnWidths[colIdx]
            }

            // Horizontal separator between all rows (bottom edge of each row except last)
            if rowIdx < rows.count - 1 {
                let hSep = UIView()
                hSep.backgroundColor = theme.tableBorderColor
                hSep.frame = CGRect(x: 0, y: rowHeight - 0.25, width: tableWidth, height: 0.5)
                rowView.addSubview(hSep)
            }

            rowView.frame = CGRect(x: 0, y: yOffset, width: tableWidth, height: rowHeight)
            stack.addArrangedSubview(rowView)
            NSLayoutConstraint.activate([
                rowView.heightAnchor.constraint(equalToConstant: rowHeight),
                rowView.widthAnchor.constraint(equalToConstant: tableWidth),
            ])
            yOffset += rowHeight
        }

        let stackHeight = rowHeights.reduce(0, +)
        stack.frame = CGRect(x: 0, y: 0, width: tableWidth, height: stackHeight)
        scrollView.addSubview(stack)
        scrollView.contentSize = CGSize(width: tableWidth, height: stackHeight)
        scrollView.frame = CGRect(x: 0, y: Self.verticalMargin, width: width, height: stackHeight)

        // Border — borderColor is re-applied by TableScrollView on every
        // traitCollectionDidChange via `borderColorProvider`, so dark-mode
        // hosts always get the right resolved color even when the view was
        // initially created off-window.
        scrollView.layer.cornerRadius = 8
        scrollView.layer.borderWidth = 0.5
        scrollView.applyBorderColorForCurrentTraits()
        scrollView.clipsToBounds = true

        wrapper.addSubview(scrollView)
        wrapper.frame = CGRect(x: 0, y: 0, width: width, height: stackHeight + Self.verticalMargin * 2)

        // [T-ios-table-hscroll-offset-lost] Keep the attachment's persistent
        // offset in sync with every user-driven scroll on this view, then
        // restore it into the freshly-built view. Restore SYNCHRONOUSLY —
        // frame and contentSize are already final at this point — so a rapid
        // follow-up streaming rebuild reads the real position instead of a
        // transient 0 (the old consume-once + async-only restore lost the
        // offset exactly that way). The async re-clamp is belt-and-suspenders
        // for hosts that adjust bounds after attach. Never cleared: the next
        // rebuild needs the value again.
        scrollView.onUserScroll = { [weak self] offset in
            self?.preservedScrollOffset = offset
        }
        if let saved = preservedScrollOffset, saved.x > 0 {
            let applyClamped = { [weak scrollView] in
                guard let scrollView else { return }
                let maxX = max(0, scrollView.contentSize.width - scrollView.bounds.width)
                let x = min(max(0, saved.x), maxX)
                scrollView.contentOffset = CGPoint(x: x, y: 0)
            }
            applyClamped()
            DispatchQueue.main.async(execute: applyClamped)
        }

        return wrapper
    }

}

/// UIScrollView subclass that re-resolves its `layer.borderColor` whenever
/// the active trait collection changes. CGColor values frozen from a
/// dynamic UIColor at view-creation time would otherwise lock in whichever
/// appearance was active when the attachment was first laid out — typically
/// before the view enters the window, so light-mode `UIColor.label`
/// resolves and renders nearly invisible against a dark message background.
final class TableScrollView: UIScrollView, UIScrollViewDelegate {
    /// Closure called every time the trait collection changes; should
    /// return a CGColor resolved for the supplied trait collection.
    var borderColorProvider: ((UITraitCollection) -> CGColor)?

    /// [T-ios-table-hscroll-stream-interrupt] One-shot callback fired when a
    /// user scroll interaction fully ends (finger lifted with no momentum, or
    /// deceleration settled). Armed by updateAttachmentViews when a streaming
    /// rebuild of this table was deferred because the view was mid-gesture;
    /// the callback replays the deferred rebuild. Cleared before invocation
    /// so a later interaction with no pending rebuild fires nothing.
    var onInteractionEnded: (() -> Void)?

    /// [T-ios-table-hscroll-offset-lost] Reports every USER-driven offset
    /// change (finger down or momentum) so the owning TableAttachment can
    /// persist the position across streaming rebuilds. Programmatic
    /// setContentOffset calls (e.g. the makeView restore) don't fire this —
    /// they run with isTracking/isDragging/isDecelerating all false — so a
    /// clamped restore can never overwrite the user's real position.
    var onUserScroll: ((CGPoint) -> Void)?

    override init(frame: CGRect) {
        super.init(frame: frame)
        delegate = self
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    func scrollViewDidScroll(_ scrollView: UIScrollView) {
        if isTracking || isDragging || isDecelerating {
            onUserScroll?(contentOffset)
        }
    }

    func scrollViewDidEndDragging(_ scrollView: UIScrollView, willDecelerate decelerate: Bool) {
        if !decelerate { fireInteractionEnded() }
    }

    func scrollViewDidEndDecelerating(_ scrollView: UIScrollView) {
        fireInteractionEnded()
    }

    private func fireInteractionEnded() {
        guard let callback = onInteractionEnded else { return }
        onInteractionEnded = nil
        callback()
    }

    override func traitCollectionDidChange(_ previousTraitCollection: UITraitCollection?) {
        super.traitCollectionDidChange(previousTraitCollection)
        applyBorderColorForCurrentTraits()
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        // The trait collection becomes meaningful only after the view is
        // attached to a window; resolve once at that moment so the border
        // is correct on the very first frame the user sees.
        applyBorderColorForCurrentTraits()
    }

    func applyBorderColorForCurrentTraits() {
        guard let provider = borderColorProvider else { return }
        layer.borderColor = provider(traitCollection)
    }
}

/// Minimal UITextView subclass for table cells with tappable links.
/// Intercepts link taps and routes them through the same openURL handler
/// used by the main markdown text view.
private final class TableCellTextView: UITextView, UITextViewDelegate {
    var onOpenURL: ((URL) -> Void)?
    /// Called when the text view resigns first responder (selection dismissed).
    var onResignFirstResponder: (() -> Void)?
    /// Closure that copies the entire table. Set by TableCellLabel when promoting.
    var copyTableAction: (() -> Void)?
    /// [T-ios-copy-table-image] Closure that copies the full table as a PNG image.
    var copyTableImageAction: (() -> Void)?

    override init(frame: CGRect, textContainer: NSTextContainer?) {
        super.init(frame: frame, textContainer: textContainer)
        self.delegate = self
    }

    /// [T-ios-table-inline-code-rounded] TextKit1 stack backed by a
    /// MinisLayoutManager so inline-code spans (marked with
    /// `.inlineCodeBackground`) draw the same rounded background as body
    /// inline code via fillBackgroundRectArray. The default UITextView layout
    /// manager only paints square `.backgroundColor`.
    convenience init() {
        let textStorage = NSTextStorage()
        let layoutManager = MinisLayoutManager()
        let textContainer = NSTextContainer()
        textContainer.lineFragmentPadding = 0
        textContainer.widthTracksTextView = true
        layoutManager.addTextContainer(textContainer)
        textStorage.addLayoutManager(layoutManager)
        self.init(frame: .zero, textContainer: textContainer)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    // [T-ios-table-cell-image-menu] iOS 16 ONLY: drop the system
    // UIContextMenuInteraction so a promoted table cell never pops the
    // "Copy Image" / "Save to Camera Roll" preview menu for the cell's inline
    // attachments. Same rationale as SelectableMarkdownTextView.addInteraction;
    // iOS 17+ keeps the (handled) system menu.
    override func addInteraction(_ interaction: any UIInteraction) {
        if #unavailable(iOS 17.0), interaction is UIContextMenuInteraction {
            return
        }
        super.addInteraction(interaction)
    }

    // [T-ios-preapply-endediting] Responder changes are synchronous again.
    // The deferred-resign guard that used to live here (c1fd59e1f) returned
    // `false` mid-batch-update, which violates UIKit's rebase contract and
    // fired the NSInternalInconsistencyException in
    // _resignOrRebaseFirstResponderViewWithIndexPathMapping: (TestFlight
    // 1.13(15)). The invariant is now enforced one level up: applySnapshot
    // calls endEditing BEFORE the structural apply, so by the time a batch
    // update runs there is no first responder to resign or rebase — which
    // also removes the AttributeGraph re-entry the deferral was built for.
    // `become` registers this view as the tracked responder so that gate
    // knows when it must act.
    override func becomeFirstResponder() -> Bool {
        let cv = findCollectionView()
        cv?.offsetLocked = true
        let result = super.becomeFirstResponder()
        cv?.offsetLocked = false
        if result { cv?.trackedTextResponder = self }
        return result
    }

    override func resignFirstResponder() -> Bool {
        let cv = findCollectionView()
        if cv?.isApplyingSnapshot == true {
            // Should be unreachable: applySnapshot ends editing before the
            // apply. If some path still gets here, run `super` synchronously —
            // the pre-c1fd59e1f behavior. In this window a synchronous super
            // is an OCCASIONAL AttributeGraph crash while returning false is a
            // GUARANTEED rebase assertion, so synchronous strictly dominates.
            // WARN so any hit is visible in logs.
            responderLogger.warning("[Responder] table-cell resignFirstResponder DURING applySnapshot — pre-apply endEditing missed this responder")
        }
        cv?.offsetLocked = true
        let result = super.resignFirstResponder()
        cv?.offsetLocked = false
        if cv?.trackedTextResponder === self { cv?.trackedTextResponder = nil }
        onResignFirstResponder?()
        return result
    }

    private func findCollectionView() -> NoAnimationCollectionView? {
        var view: UIView? = superview
        while let v = view {
            if let cv = v as? NoAnimationCollectionView { return cv }
            view = v.superview
        }
        return nil
    }

    // MARK: Edit menu — append "Copy Table" + "Add to Chat Input" alongside the standard items.

    override func canPerformAction(_ action: Selector, withSender sender: Any?) -> Bool {
        // Allow our own table commands first — copyTableImage's selector name
        // contains "image", so it must be whitelisted BEFORE the iOS-16 image
        // filter below or it would be swallowed.
        if action == #selector(copyTable) { return copyTableAction != nil }
        if action == #selector(copyTableImage) { return copyTableImageAction != nil }
        if action == #selector(addSelectionToChatInput(_:)) {
            return selectedRange.length > 0
        }
        if action == #selector(readSelectedAloud) { return selectedRange.length > 0 }
        if action == #selector(readAllAloud) { return !text.isEmpty }
        // Read-only: never offer edit actions. Also block system Speak
        // (we provide our own TTS via VoiceOutputPlayer).
        let blocked: Set<String> = ["paste:", "cut:", "delete:", "_addShortcut:",
                                     "_speak:", "_accessibilitySpeak:"]
        let actionName = NSStringFromSelector(action)
        if actionName.contains("speak") || actionName.contains("Speak") { return false }
        if blocked.contains(actionName) { return false }
        // iOS 16: a table cell that lays out an inline NSTextAttachment with a
        // transparent placeholder image makes UIKit add system "Copy Image" /
        // "Save to Camera Roll" / "Share Image" items — with a black preview,
        // since the placeholder is 1×1 transparent. Copying that is meaningless
        // (the real action is "Copy Table Image"). Filter the system image
        // selectors so only the text/table actions remain. iOS 17+ uses
        // UIEditMenuInteraction and doesn't surface these. Mirrors the same
        // guard in SelectableMarkdownTextView.canPerformAction.
        if actionName.localizedCaseInsensitiveContains("image") {
            return false
        }
        return super.canPerformAction(action, withSender: sender)
    }

    @objc func copyTable() {
        copyTableAction?()
    }

    @objc func copyTableImage() {
        copyTableImageAction?()
    }

    @objc func readSelectedAloud() {
        guard selectedRange.length > 0,
              let range = Range(selectedRange, in: text) else { return }
        VoiceOutputPlayer.shared.stopAll()
        Self.activateReadAloudState()
        VoiceOutputPlayer.shared.enqueueSegmented(String(text[range]), sessionId: VoiceOutputPlayer.manualOwnerId)
    }

    @objc func readAllAloud() {
        VoiceOutputPlayer.shared.stopAll()
        Self.activateReadAloudState()
        VoiceOutputPlayer.shared.enqueueSegmented(text, sessionId: VoiceOutputPlayer.manualOwnerId)
    }

    /// Menu-triggered read-aloud bypasses AIChatViewModel's reply-TTS flow, so
    /// mirror `readReplyFromStart`'s pre-flight here: force the global
    /// read-replies switch ON (runtime state + persisted pref, un-muting if
    /// needed) and push "reading" to the capsule — via the active chat VM when
    /// one is registered, else directly on the global state object.
    static func activateReadAloudState() {
        let state = VoiceOutputState.shared
        if !state.isEnabled { state.isEnabled = true }   // didSet persists to prefs
        if state.isMuted { state.isMuted = false }
        if let vm = state.activeController as? AIChatViewModel {
            vm.isReadingAloud = true
            vm.speechPaused = false
            vm.syncSpeechStateToGlobal(registerActive: true)
        } else {
            state.syncState(reading: true, paused: false,
                            speed: VoiceOutputPreferences.speedMultiplier)
        }
    }

    /// Same as SelectableMarkdownTextView.addSelectionToChatInput — posts a
    /// `chatInputAppendRequested` notification with the selected cell text.
    /// AIChatView listens and routes to `AIChatViewModel.appendToInputText`.
    @objc func addSelectionToChatInput(_ sender: Any?) {
        guard selectedRange.length > 0,
              let range = Range(selectedRange, in: text) else { return }
        let snippet = String(text[range])
        NotificationCenter.default.post(
            name: .chatInputAppendRequested,
            object: nil,
            userInfo: ["text": snippet]
        )
        resignFirstResponder()
    }

    override func buildMenu(with builder: UIMenuBuilder) {
        super.buildMenu(with: builder)
        // Build ONE inline menu so the order is explicit and stable, then insert
        // it after the system edit menu. Desired order (top→bottom):
        //   Add to Chat Input  →  Copy Table  →  Copy Table Image
        // i.e. the high-frequency "Add to Chat Input" sits first, with the table
        // copy actions after it. [T-ios-copy-table-menu-order]
        var children: [UICommand] = []
        if selectedRange.length > 0 {
            children.append(
                UICommand(
                    title: AppLocalized("Add to Chat Input"),
                    image: UIImage(systemName: "text.insert"),
                    action: #selector(addSelectionToChatInput(_:))
                )
            )
        }
        if copyTableAction != nil {
            children.append(
                UICommand(
                    title: AppLocalized("Copy Table"),
                    image: UIImage(systemName: "tablecells"),
                    action: #selector(copyTable)
                )
            )
            // [T-ios-copy-table-image] Offer copying the whole table as an image.
            if copyTableImageAction != nil {
                children.append(
                    UICommand(
                        title: AppLocalized("Copy Table Image"),
                        image: UIImage(systemName: "tablecells.badge.ellipsis"),
                        action: #selector(copyTableImage)
                    )
                )
            }
        }
        // TTS actions — read selected or read all via VoiceOutputPlayer.
        if selectedRange.length > 0 {
            children.append(
                UICommand(
                    title: AppLocalized("Read Selected Aloud"),
                    image: UIImage(systemName: "speaker.wave.2"),
                    action: #selector(readSelectedAloud)
                )
            )
        }
        children.append(
            UICommand(
                title: AppLocalized("Read All Aloud"),
                image: UIImage(systemName: "play.circle"),
                action: #selector(readAllAloud)
            )
        )
        // Remove system Speak menu if present.
        builder.remove(menu: .speech)
        let menu = UIMenu(title: "", options: .displayInline, children: children)
        builder.insertSibling(menu, afterMenu: .standardEdit)
    }

    func textView(_ textView: UITextView, shouldInteractWith URL: URL, in characterRange: NSRange, interaction: UITextItemInteraction) -> Bool {
        if interaction == .invokeDefaultAction, let onOpenURL {
            onOpenURL(URL)
            return false
        }
        return true
    }
}

/// Lightweight UILabel used for table cells without links.
/// On long-press the label is swapped out for a UITextView so the user can select text,
/// then swapped back when the selection is dismissed — keeping the steady-state cost
/// at ~1-2 KB instead of ~35 KB per UITextView.
private final class TableCellLabel: UILabel, UIGestureRecognizerDelegate, UIContextMenuInteractionDelegate {
    /// The attributed string to hand off to the UITextView when activated.
    var selectableAttributedText: NSAttributedString?
    /// Closure that copies the entire parent table. Set during `makeView`.
    var copyTableAction: (() -> Void)?
    /// [T-ios-copy-table-image] Closure that copies the full table as a PNG image.
    var copyTableImageAction: (() -> Void)?
    /// Currently promoted UITextView (if any). Kept to clean up on dealloc/reuse.
    private weak var activeTextView: TableCellTextView?
    /// Window-level tap gesture used to dismiss the promoted text view.
    private var dismissTap: UITapGestureRecognizer?

    override init(frame: CGRect) {
        super.init(frame: frame)
        isUserInteractionEnabled = true
        let lp = UILongPressGestureRecognizer(target: self, action: #selector(handleLongPress(_:)))
        lp.minimumPressDuration = 0.4
        addGestureRecognizer(lp)

        // Double-tap selects the cell text and shows the edit menu — mirrors
        // the long-press and right-click flows so users on iPad without a
        // trackpad can reach Copy quickly.
        let dt = UITapGestureRecognizer(target: self, action: #selector(handleDoubleTap(_:)))
        dt.numberOfTapsRequired = 2
        addGestureRecognizer(dt)

        // Right-click (external mouse / trackpad secondary) promotes the cell
        // to a selectable UITextView so the native edit menu can appear.
        addInteraction(UIContextMenuInteraction(delegate: self))
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    deinit {
        removeDismissTap()
        activeTextView?.removeFromSuperview()
    }

    // MARK: Rounded inline-code background

    // [T-ios-table-inline-code-rounded] The label has no NSLayoutManager, so
    // the body painter (fillBackgroundRectArray) can't reach it. Setting the
    // standard `.backgroundColor` would paint SQUARE corners. Instead we strip
    // `.backgroundColor` from the displayed text (keeping `.inlineCodeBackground`
    // as the range marker) and paint rounded rects ourselves in drawText.
    // `selectableAttributedText` is left untouched — the promoted UITextView
    // keeps `.backgroundColor` so its MinisLayoutManager painter still fires.

    override var attributedText: NSAttributedString? {
        get { super.attributedText }
        set { super.attributedText = newValue.map(Self.strippingSquareCodeBackground) }
    }

    /// Returns a copy with `.backgroundColor` removed from any inline-code
    /// range (ranges carrying `.inlineCodeBackground`), leaving other
    /// background colors — if any — intact.
    private static func strippingSquareCodeBackground(_ attr: NSAttributedString) -> NSAttributedString {
        let full = NSRange(location: 0, length: attr.length)
        var hasCode = false
        attr.enumerateAttribute(.inlineCodeBackground, in: full, options: []) { value, _, stop in
            if value != nil { hasCode = true; stop.pointee = true }
        }
        guard hasCode else { return attr }
        let mutable = NSMutableAttributedString(attributedString: attr)
        attr.enumerateAttribute(.inlineCodeBackground, in: full, options: []) { value, range, _ in
            if value != nil { mutable.removeAttribute(.backgroundColor, range: range) }
        }
        return mutable
    }

    override func drawText(in rect: CGRect) {
        paintInlineCodeBackgrounds()
        super.drawText(in: rect)
    }

    /// Lay the attributed text out in a transient TextKit1 stack matching the
    /// label's bounds, then fill a rounded rect behind each inline-code range.
    private func paintInlineCodeBackgrounds() {
        guard let attr = super.attributedText, attr.length > 0,
              let ctx = UIGraphicsGetCurrentContext() else { return }
        let full = NSRange(location: 0, length: attr.length)
        var codeRanges: [NSRange] = []
        attr.enumerateAttribute(.inlineCodeBackground, in: full, options: []) { value, range, _ in
            if value != nil { codeRanges.append(range) }
        }
        guard !codeRanges.isEmpty else { return }

        let storage = NSTextStorage(attributedString: attr)
        let manager = NSLayoutManager()
        let container = NSTextContainer(size: CGSize(width: bounds.width, height: .greatestFiniteMagnitude))
        container.lineFragmentPadding = 0
        container.maximumNumberOfLines = numberOfLines
        container.lineBreakMode = lineBreakMode
        manager.addTextContainer(container)
        storage.addLayoutManager(manager)
        manager.ensureLayout(for: container)

        // Vertically center the laid-out text the same way UILabel does so the
        // painted rects line up with the glyphs super draws.
        let usedHeight = manager.usedRect(for: container).height
        let yOffset = max(0, (bounds.height - usedHeight) / 2)

        let bgColor = minisInlineCodeBackgroundColor.resolvedColor(with: traitCollection)
        ctx.saveGState()
        ctx.setFillColor(bgColor.cgColor)
        for range in codeRanges {
            let glyphRange = manager.glyphRange(forCharacterRange: range, actualCharacterRange: nil)
            manager.enumerateEnclosingRects(forGlyphRange: glyphRange,
                                            withinSelectedGlyphRange: NSRange(location: NSNotFound, length: 0),
                                            in: container) { rectPtr, _ in
                let r = rectPtr.offsetBy(dx: 0, dy: yOffset).insetBy(dx: -1, dy: -0.5)
                guard r.width > 2 else { return }
                let path = UIBezierPath(roundedRect: r, cornerRadius: 5)
                ctx.addPath(path.cgPath)
            }
        }
        ctx.fillPath()
        ctx.restoreGState()
    }

    @objc private func handleLongPress(_ gesture: UILongPressGestureRecognizer) {
        guard gesture.state == .began else { return }
        promoteToTextView()
    }

    @objc private func handleDoubleTap(_ gesture: UITapGestureRecognizer) {
        guard gesture.state == .ended else { return }
        promoteToTextView()
    }

    // MARK: UIContextMenuInteractionDelegate

    /// Right-click (external mouse / trackpad) promotes the cell to a
    /// selectable UITextView with its text already selected — matching the
    /// long-press flow. Returning nil suppresses UIKit's default context menu
    /// so UITextView's native edit menu (Copy / Look Up / etc.) takes over.
    func contextMenuInteraction(
        _ interaction: UIContextMenuInteraction,
        configurationForMenuAtLocation location: CGPoint
    ) -> UIContextMenuConfiguration? {
        promoteToTextView()
        return nil
    }

    /// Replace this label with a selectable UITextView and immediately activate selection.
    private func promoteToTextView() {
        guard let parent = superview, activeTextView == nil else { return }

        let tv = TableCellTextView()
        tv.isEditable = false
        tv.isScrollEnabled = false
        tv.backgroundColor = .clear
        tv.textContainer.lineFragmentPadding = 0
        tv.attributedText = selectableAttributedText ?? attributedText

        // Give the text view a taller frame than the label so the selection
        // handles have enough touch area. Vertically pad around the text so
        // the content stays visually centered at the label's original position.
        let extraPad: CGFloat = 12
        tv.frame = CGRect(
            x: frame.origin.x,
            y: frame.origin.y - extraPad,
            width: frame.width,
            height: frame.height + extraPad * 2
        )
        tv.textContainerInset = UIEdgeInsets(top: extraPad, left: 0, bottom: extraPad, right: 0)

        // When the user taps away or the copy menu closes, the text view resigns
        // first responder. Swap back to the lightweight label at that point.
        tv.onResignFirstResponder = { [weak self] in
            self?.demoteTextView()
        }

        // Pass through the "Copy Table" action so it appears in the edit menu.
        tv.copyTableAction = copyTableAction
        tv.copyTableImageAction = copyTableImageAction

        activeTextView = tv
        isHidden = true
        parent.addSubview(tv)

        // Register the custom menu items, then select all and show the menu.
        // Order matches buildMenu: Add to Chat Input → Copy Table → Copy Table
        // Image. [T-ios-copy-table-menu-order]
        UIMenuController.shared.menuItems = [
            UIMenuItem(title: AppLocalized("Add to Chat Input"), action: #selector(TableCellTextView.addSelectionToChatInput(_:))),
            UIMenuItem(title: AppLocalized("Copy Table"), action: #selector(TableCellTextView.copyTable)),
            // [T-ios-copy-table-image]
            UIMenuItem(title: AppLocalized("Copy Table Image"), action: #selector(TableCellTextView.copyTableImage)),
        ]

        // Select all text after a run-loop turn so TextKit finishes layout.
        DispatchQueue.main.async { [weak self, weak tv] in
            guard let tv else { return }
            tv.becomeFirstResponder()
            tv.selectedRange = NSRange(location: 0, length: tv.attributedText?.length ?? 0)

            // Show the edit menu over the text view.
            UIMenuController.shared.showMenu(from: tv, rect: tv.bounds)

            // Install the dismiss-tap after a short delay so it doesn't
            // immediately interfere with the menu presentation.
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [weak self] in
                self?.installDismissTap()
            }
        }
    }

    /// Adds a tap recognizer to the window so that tapping *anywhere* outside
    /// the edit menu dismisses the promoted text view.
    private func installDismissTap() {
        guard let window = activeTextView?.window, dismissTap == nil else { return }
        let tap = UITapGestureRecognizer(target: self, action: #selector(handleDismissTap(_:)))
        tap.cancelsTouchesInView = false
        tap.delegate = self
        window.addGestureRecognizer(tap)
        dismissTap = tap
    }

    private func removeDismissTap() {
        if let tap = dismissTap {
            tap.view?.removeGestureRecognizer(tap)
            dismissTap = nil
        }
    }

    @objc private func handleDismissTap(_ gesture: UITapGestureRecognizer) {
        // Let the text view resign naturally — this triggers demoteTextView()
        // via onResignFirstResponder. Calling demoteTextView() directly here
        // would remove the text view before a menu action (e.g. Copy) completes.
        activeTextView?.resignFirstResponder()
    }

    // MARK: UIGestureRecognizerDelegate

    func gestureRecognizer(
        _ gestureRecognizer: UIGestureRecognizer,
        shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer
    ) -> Bool {
        true
    }

    override func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
        // Don't let the dismiss tap fire while the edit menu is visible —
        // otherwise it kills the text view before Copy can execute.
        if gestureRecognizer === dismissTap, UIMenuController.shared.isMenuVisible {
            return false
        }
        return true
    }

    /// Remove the promoted UITextView and show the label again.
    private func demoteTextView() {
        removeDismissTap()
        activeTextView?.onResignFirstResponder = nil
        activeTextView?.removeFromSuperview()
        activeTextView = nil
        isHidden = false
        UIMenuController.shared.menuItems = nil
    }
}

// MARK: - Thematic Break Attachment

final class ThematicBreakAttachment: NSTextAttachment {
    let theme: SelectableMarkdownTheme

    init(theme: SelectableMarkdownTheme) {
        self.theme = theme
        super.init(data: nil, ofType: nil)
        self.image = Self.transparentImage
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    private static let transparentImage: UIImage = {
        UIGraphicsImageRenderer(size: CGSize(width: 1, height: 1)).image { _ in }
    }()

    /// Spacing controlled by RenderedBlock margins; no extra padding inside attachment
    static let verticalMargin: CGFloat = 0

    override func attachmentBounds(for textContainer: NSTextContainer?, proposedLineFragment lineFrag: CGRect, glyphPosition position: CGPoint, characterIndex charIndex: Int) -> CGRect {
        CGRect(x: 0, y: 0, width: ios15ClampProbeWidth(lineFrag.width, textContainer: textContainer), height: 1 + Self.verticalMargin * 2)
    }

    func makeView(width: CGFloat) -> UIView {
        let totalHeight = 1 + Self.verticalMargin * 2
        let container = UIView(frame: CGRect(x: 0, y: 0, width: width, height: totalHeight))
        let line = UIView(frame: CGRect(x: 0, y: Self.verticalMargin, width: width, height: 1))
        line.backgroundColor = theme.secondaryLabelColor.withAlphaComponent(0.3)
        container.addSubview(line)
        return container
    }
}

// MARK: - Math Attachment

final class MathAttachment: NSTextAttachment {
    let latex: String
    let isBlock: Bool
    let theme: SelectableMarkdownTheme
    private(set) var renderedImage: UIImage?
    private(set) var renderedSize: CGSize = .zero
    /// [issue #117-4] Baseline offset from the rendered image's bottom edge,
    /// straight out of SwiftMath's typesetter. 0 = unknown (Unicode fallback),
    /// in which case `attachmentBounds` falls back to an approximation.
    private(set) var renderedBaselineFromBottom: CGFloat = 0
    private var didAttemptRender = false
    private var isKaTeXPending = false
    /// Both SwiftMath and KaTeX failed — show raw LaTeX fallback.
    private(set) var renderFailed = false
    var onLoad: (() -> Void)?

    init(latex: String, isBlock: Bool, theme: SelectableMarkdownTheme) {
        self.latex = latex
        self.isBlock = isBlock
        self.theme = theme
        super.init(data: nil, ofType: nil)
        self.image = Self.transparentImage
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    private static let transparentImage: UIImage = {
        UIGraphicsImageRenderer(size: CGSize(width: 1, height: 1)).image { _ in }
    }()

    private static let inlinePlaceholderHeight: CGFloat = 20
    private static let blockPlaceholderHeight: CGFloat = 44

    /// [T-ios-math-sync-render-at-measure] One-shot guard so a failed sync
    /// render is not retried on every glyph pass (render() does not cache
    /// failures, so retrying would re-parse per typeset).
    private var didAttemptSyncRender = false

    override func attachmentBounds(for textContainer: NSTextContainer?, proposedLineFragment lineFrag: CGRect, glyphPosition position: CGPoint, characterIndex charIndex: Int) -> CGRect {
        // [T-ios-math-sync-render-at-measure] Render HERE, synchronously, before
        // ever answering with a placeholder.
        //
        // Why: the placeholder heights (44pt block / 20pt inline) participate in
        // the FIRST measurement of the cell, and that number is cached above us
        // by SwiftUI's hosting-configuration view graph — a cache that only
        // invalidates on a SwiftUI-visible state change, which a UIKit-side
        // async render completion is not. Six successive fixes cleared every
        // cache we own (layout memo 22df168cf, TextKit re-typeset c7ee9f16a,
        // representable size cache 48043be1e) and the device number never
        // moved: cell 6166 vs canvas 7154.7, both before and after, because
        // every fresh parse re-measured with placeholders and every correction
        // dead-ended at the SwiftUI layout cache. The only durable fix is for
        // the first measure to be RIGHT.
        //
        // Why this is affordable: SwiftMathRenderer.render is synchronous and
        // NSCache-backed (256 entries, keyed latex+mode+fontSize). The
        // scheduler's own telemetry on the failing device: 55 formulas in
        // 123ms wall, avg 0.62ms — and that work was ALREADY being done
        // moments after the measure; this moves it before the measure and the
        // cache makes every later parse of the same formula free. KaTeX
        // (WebView, truly async) stays on the scheduler path: if sync render
        // fails we fall through to the placeholder exactly as before.
        // Main-thread only — MTMathUILabel is UIKit.
        if renderedImage == nil, !renderFailed, !isKaTeXPending,
           !didAttemptSyncRender {
            if Thread.isMainThread {
                didAttemptSyncRender = true
                // Mirror performRender's chain exactly. This MUST include
                // renderFallback: SwiftMath cannot render CJK, so render()
                // returns nil for precisely the formulas this bug ships with
                // (`N_{A流}`, `公司整体股权市值 = …`) — instrumented on device:
                // every CJK formula logged "sync render FAILED" while ASCII
                // (`P_A`, `R`) rendered, which is why the placeholder height
                // still won the first measure. renderFallback is equally
                // synchronous and NSCache-backed ("F:" key).
                let result = SwiftMathRenderer.render(latex: latex, displayMode: isBlock, fontSize: theme.baseFontSize)
                    ?? SwiftMathRenderer.renderFallback(latex: latex, displayMode: isBlock, fontSize: theme.baseFontSize)
                if let result {
                    applyResult(result)
                    // Scheduler no longer needs to touch this attachment.
                    didAttemptRender = true
                    MathAttachment.syncRenderHits &+= 1
                    if MathAttachment.syncRenderHits <= 5 || MathAttachment.syncRenderHits % 50 == 0 {
                        AppLogger(category: "MathSync").info("[MathSync] SYNC-RENDERED #\(MathAttachment.syncRenderHits) h=\(String(format: "%.1f", result.image.size.height)) isBlock=\(self.isBlock) latex=\(self.latex.prefix(24))")
                    }
                } else {
                    AppLogger(category: "MathSync").info("[MathSync] sync render FAILED (falls to scheduler) latex=\(self.latex.prefix(24))")
                }
            } else {
                // [T-ios-math-sync-render-at-measure] Diagnostic: if measures
                // reach attachmentBounds OFF-MAIN, the sync path can never help
                // them and the placeholder participates in that measurement.
                MathAttachment.offMainSkips &+= 1
                if MathAttachment.offMainSkips <= 5 || MathAttachment.offMainSkips % 50 == 0 {
                    AppLogger(category: "MathSync").info("[MathSync] OFF-MAIN skip #\(MathAttachment.offMainSkips) — placeholder used in this measurement thread=\(Thread.current)")
                }
            }
        }
        if let img = renderedImage {
            let imgW = min(img.size.width, lineFrag.width)
            let imgH = img.size.height
            if isBlock {
                return CGRect(x: 0, y: 0, width: ios15ClampProbeWidth(lineFrag.width, textContainer: textContainer), height: imgH)
            } else {
                // [issue #117-4] TRUE BASELINE ALIGNMENT.
                //
                // attachmentBounds' y is the offset from the surrounding text's
                // baseline to the image's BOTTOM edge (positive = up). So to
                // seat the formula's own baseline on the text baseline, the
                // bottom edge must sit `baselineFromBottom` BELOW it:
                //
                //     y = -baselineFromBottom
                //
                // and everything follows from the typesetter: `x` (no descender)
                // renders with a baseline at the image bottom → y ≈ 0, sitting
                // flush on the line; `y`/`p` carry a real descent → the tail
                // drops below the baseline exactly as in running text; `x²` gets
                // its extra height entirely above → the base `x` lands on the
                // baseline, pixel-aligned with a standalone `x`; an inline
                // fraction's denominator descends below the baseline, which is
                // the correct TeX behaviour (the fraction bar rides the math
                // axis ≈0.25em above the baseline) and NOT something to "fix" —
                // TextKit grows the line fragment to fit it.
                //
                // The previous cap-height/x-height centring could not express
                // any of this: it pinned a fixed fraction of the image height
                // regardless of where the content's baseline actually was,
                // leaving a 0–4pt residual that varied with the formula
                // (≈+2.4pt for bare lowercase, ≈+4pt with descenders, ≈0 with
                // superscripts).
                // >0 rather than >=0: an exactly-zero descent is also how
                // "unknown" is spelled (the Unicode fallback), and a formula
                // whose real descent rounds to 0 is indistinguishable from the
                // baseline sitting at the image bottom — which is what the
                // y=0 branch below produces anyway for that case.
                if renderedBaselineFromBottom > 0 {
                    return CGRect(x: 0, y: -renderedBaselineFromBottom, width: imgW, height: imgH)
                }
                // Unknown baseline (Unicode fallback bitmap — drawn by UIKit,
                // not SwiftMath). Approximate: that path draws a single text
                // line with 1pt top padding, so its baseline sits one descender
                // plus that padding up from the bottom.
                let fallbackFont = UIFont.systemFont(ofSize: theme.baseFontSize)
                let approxBaseline = min(abs(fallbackFont.descender) + 1, imgH)
                return CGRect(x: 0, y: -approxBaseline, width: imgW, height: imgH)
            }
        }
        if renderFailed {
            let fallbackFont = UIFont.monospacedSystemFont(ofSize: theme.baseFontSize * 0.85, weight: .regular)
            if isBlock {
                let constraintSize = CGSize(width: ios15ClampProbeWidth(lineFrag.width, textContainer: textContainer), height: .greatestFiniteMagnitude)
                let textHeight = (latex as NSString).boundingRect(with: constraintSize, options: [.usesLineFragmentOrigin], attributes: [.font: fallbackFont], context: nil).height
                return CGRect(x: 0, y: 0, width: ios15ClampProbeWidth(lineFrag.width, textContainer: textContainer), height: max(ceil(textHeight), Self.blockPlaceholderHeight))
            } else {
                // [T-ios-math-inline-fallback-width] Measure the actual fallback
                // text width so the label doesn't overflow. The old hardcoded 40pt
                // caused "G(..." truncation artifacts when the LaTeX string was
                // wider than 40pt.
                let textSize = (latex as NSString).size(withAttributes: [.font: fallbackFont])
                let w = min(ceil(textSize.width) + 4, lineFrag.width)
                let h = max(ceil(textSize.height), Self.inlinePlaceholderHeight)
                // [issue #117-4] Baseline-align the raw-LaTeX label too. This
                // branch draws monospaced TEXT, so its baseline is one
                // descender up from the bottom of the drawn line; `h` may have
                // been floored up to the placeholder height, and that extra
                // padding lands below the text, so count it in.
                let lineHeight = ceil(textSize.height)
                let baselineFromBottom = abs(fallbackFont.descender) + max(0, h - lineHeight)
                return CGRect(x: 0, y: -baselineFromBottom, width: w, height: h)
            }
        }
        if isBlock {
            return CGRect(x: 0, y: 0, width: ios15ClampProbeWidth(lineFrag.width, textContainer: textContainer), height: Self.blockPlaceholderHeight)
        }
        return CGRect(x: 0, y: 0, width: 40, height: Self.inlinePlaceholderHeight)
    }

    /// Enqueue this attachment for async rendering. Idempotent — subsequent
    /// calls are no-ops once `didAttemptRender` is set. The actual render work
    /// is batched by `MathRenderScheduler` so a document with hundreds of
    /// formulas doesn't block the main thread. See `performRender()` for the
    /// synchronous render body.
    func beginRenderingIfNeeded() {
        MathAttachment.beginCount &+= 1
        if MathAttachment.beginCount <= 3 || MathAttachment.beginCount % 50 == 0 {
            AppLogger(category: "MathSched").info("[MathSched] beginRenderingIfNeeded #\(MathAttachment.beginCount) rendered=\(renderedImage != nil) attempted=\(didAttemptRender) katex=\(isKaTeXPending) isBlock=\(isBlock) latex=\(latex.prefix(30))")
        }
        guard renderedImage == nil, !didAttemptRender, !isKaTeXPending else { return }
        didAttemptRender = true
        MathRenderScheduler.shared.enqueue(self)
    }

    nonisolated(unsafe) static var beginCount: Int = 0
    // [T-ios-math-sync-render-at-measure] diagnostics
    nonisolated(unsafe) static var syncRenderHits: Int = 0
    nonisolated(unsafe) static var offMainSkips: Int = 0

    /// Synchronous render body. Called by `MathRenderScheduler` on the main
    /// thread from inside a yielding batch loop — do not call directly.
    func performRender() {
        if let result = SwiftMathRenderer.render(latex: latex, displayMode: isBlock, fontSize: theme.baseFontSize) {
            applyResult(result)
        } else if let fallback = SwiftMathRenderer.renderFallback(latex: latex, displayMode: isBlock, fontSize: theme.baseFontSize) {
            applyResult(fallback)
        } else {
            renderFailed = true
        }
        onLoad?()
    }

    private func applyResult(_ result: SwiftMathRenderResult) {
        renderedImage = result.image
        renderedSize = result.size
        renderedBaselineFromBottom = result.baselineFromBottom
        if inlineDrawable {
            self.image = result.image
        }
    }

    /// When true, `performRender` writes the rendered image into
    /// `NSTextAttachment.image` so UILabel / UITextView draw the formula
    /// via TextKit. Main-flow attachments leave this false and rely on a
    /// dedicated UIImageView overlay built in `updateAttachmentViews`.
    var inlineDrawable: Bool = false

    /// [T-ios-math-invisible-dark-mode] Drop the rendered bitmap so the next
    /// pass re-renders it in the current interface style.
    ///
    /// The image bakes in a concrete text color (it must — see
    /// `SwiftMathRenderer.interfaceStyle`), which makes it style-specific.
    /// `SwiftMathRenderer`'s own NSCache is already keyed by style, but THIS
    /// object holds a rendered image directly, and the Theme picker only flips
    /// `window.overrideUserInterfaceStyle` (ContentView.swift:6948) — nothing
    /// re-parses the markdown. Without this reset, formulas already on screen
    /// when the user switches theme keep their old-color bitmap and go blank.
    ///
    /// Deliberately keeps `renderFailed`: a formula SwiftMath cannot parse
    /// fails identically in both styles, and re-attempting it on every theme
    /// flip would just re-run the parse to reach the same answer.
    func invalidateRenderForInterfaceStyleChange() {
        guard renderedImage != nil else { return }
        renderedImage = nil
        renderedSize = .zero
        renderedBaselineFromBottom = 0
        didAttemptRender = false
        didAttemptSyncRender = false
        if inlineDrawable { self.image = nil }
        needsViewRebuild = true
    }

    /// [T-ios-math-invisible-dark-mode] Set when the cached bitmap was dropped
    /// and the overlay view built from it must be discarded too.
    ///
    /// BLOCK formulas don't draw through TextKit — `updateAttachmentViews`
    /// builds a dedicated `UIImageView` overlay per attachment and reuses it
    /// while the attachment's object identity is unchanged. That reuse check
    /// asks "is there a rendered image but no image view?", which a
    /// just-invalidated attachment fails (its image is nil), so the overlay
    /// holding the OLD-color bitmap survived and display formulas stayed blank
    /// after a live theme switch even though inline ones re-rendered correctly.
    /// Mirrors `ImageAttachment.needsViewRebuild`, which exists for the same
    /// reason (a file rewritten under a stable attachment identity).
    var needsViewRebuild: Bool = false

    func makeView(width: CGFloat) -> UIView {
        // Attempt render if not yet done (e.g. attachment reappeared after recycle)
        if renderedImage == nil && !didAttemptRender && !isKaTeXPending {
            beginRenderingIfNeeded()
        }

        if let img = renderedImage {
            let imgW = img.size.width
            let imgH = img.size.height
            let imgView = UIImageView(image: img)
            imgView.contentMode = .scaleAspectFit
            if isBlock {
                let clampedW = min(imgW, width)
                let container = UIView(frame: CGRect(x: 0, y: 0, width: width, height: imgH))
                imgView.frame = CGRect(x: (width - clampedW) / 2, y: 0, width: clampedW, height: imgH)
                container.addSubview(imgView)
                return container
            } else {
                // Use actual image size — the passed-in width may be stale from
                // placeholder bounds if SwiftMath rendered synchronously after the
                // layout pass already computed attachment bounds with nil image.
                imgView.frame = CGRect(x: 0, y: 0, width: imgW, height: imgH)
                return imgView
            }
        }
        // Placeholder while KaTeX renders, or final fallback: raw LaTeX
        let label = UILabel()
        label.text = latex
        label.font = .monospacedSystemFont(ofSize: theme.baseFontSize * 0.85, weight: .regular)
        label.textColor = theme.secondaryLabelColor
        label.numberOfLines = 0
        if isBlock {
            label.textAlignment = .center
            let fittingSize = label.sizeThatFits(CGSize(width: width, height: .greatestFiniteMagnitude))
            let height = max(ceil(fittingSize.height), Self.blockPlaceholderHeight)
            label.frame = CGRect(x: 0, y: 0, width: width, height: height)
        } else {
            label.sizeToFit()
            label.frame = CGRect(x: 0, y: 0, width: min(label.frame.width, width), height: max(label.frame.height, Self.inlinePlaceholderHeight))
        }
        return label
    }
}

// MARK: - Image Attachment

final class ImageAttachment: NSTextAttachment {
    let source: String
    let theme: SelectableMarkdownTheme
    /// Assistant message this attachment belongs to, for resolving all sibling
    /// images in the same message when the user taps to preview. nil for
    /// contexts that aren't aware of a message (e.g. standalone previews).
    var messageId: UUID?
    /// Fingerprint (size+mtime) of the file that produced `loadedImage`.
    /// When the renderer reuses a cached attachment for the same source
    /// string, it compares this against the current on-disk fingerprint
    /// and clears `loadedImage` if they differ — so in-place rewrites of
    /// the underlying file get picked up on the next render.
    fileprivate var loadedFingerprint: String?
    /// Set by `invalidateLoadedImage` when the on-disk file changed, so
    /// `updateAttachmentViews` rebuilds the `UIImageView` instead of
    /// reusing the previous view (which still holds the stale bitmap in
    /// its `UIImageView.image` property).
    fileprivate var needsViewRebuild: Bool = false
    private(set) var loadedImage: UIImage?
    /// Resolved file URL of the loaded source (kept for preview/inspection).
    private var resolvedFileURL: URL?
    /// [T-ios-image-single-writer] Monotonic load generation. Every dispatch of
    /// an async load (and every invalidation) bumps it; an async completion
    /// whose captured generation no longer matches is STALE and must be
    /// dropped on the floor instead of writing `loadedImage`.
    ///
    /// This is what makes out-of-order completions impossible by construction.
    /// The predecessor design had up to three concurrent writers racing on
    /// `loadedImage` (initial load, cache adoption, and N bounds-time
    /// re-downsample tasks fired by width-bucket oscillation), guarded only by
    /// a marker that was written BEFORE the async work and never rolled back
    /// on failure — one silently-dropped task and the attachment was locked on
    /// a placeholder until the object itself was recreated (the "first open
    /// shows grey boxes, re-entering fixes it" family).
    private var loadGeneration: Int = 0
    private var isLoading = false
    /// Set when a minis:// file was not found; allows retry on next render.
    private var fileNotFound = false
    /// Number of file-not-found retries remaining (prevents infinite polling).
    private var retriesRemaining = 15
    /// Callback fired after image loads so the text view can refresh layout.
    var onLoad: (() -> Void)?

    /// [AttachHotPath] Per-instance counters: prove or refute that streaming
    /// re-runs layout / decode for the same image attachment. If these grow
    /// linearly with token count, the attachment is being thrashed.
    fileprivate var attachmentBoundsCallCount: Int = 0
    fileprivate var makeViewCallCount: Int = 0

    init(source: String, theme: SelectableMarkdownTheme, messageId: UUID? = nil) {
        self.source = source
        self.theme = theme
        self.messageId = messageId
        super.init(data: nil, ofType: nil)
        self.image = Self.transparentImage
        AppLogger(category: "AttachHotPath").info("[IMG][CTOR] src=\(Self.shortSrc(source)) ptr=\(ObjectIdentifier(self).hashValue & 0xFFFFFF)")
    }

    fileprivate static func shortSrc(_ s: String) -> String {
        let max = 60
        return s.count <= max ? s : "…" + String(s.suffix(max - 1))
    }

    /// Rewrite a markdown image source so relative paths resolve against
    /// the active session's workspace directory. Paths that already carry
    /// a URL scheme (`http`, `https`, `minis`, `file`, …) are returned
    /// unchanged. Bare filenames and relative paths (e.g. `foo.png`,
    /// `./foo.png`, `subdir/bar.jpg`) become `minis://workspace/<path>`
    /// with non-ASCII segments percent-encoded so `URL(string:)` parses
    /// them cleanly.
    static func canonicalizeMarkdownImageSource(_ src: String) -> String {
        // Fast path: if there's any URL scheme, bail out.
        if let colon = src.firstIndex(of: ":") {
            let maybeScheme = src[src.startIndex..<colon]
            // Only accept alphabetic-prefixed schemes (RFC 3986 § 3.1).
            if !maybeScheme.isEmpty && maybeScheme.allSatisfy({ $0.isLetter }) {
                // [T-minis-url-fullwidth-pipe-ios] Exception: a minis:// source the
                // model emitted with raw non-ASCII in the path (e.g. `｜`, CJK) that
                // URL(string:) can't parse. Re-encode the path so the image resolves
                // instead of bailing with a dead source. Idempotent for already-
                // encoded URLs (encodeRawMinisURL decodes-then-encodes per segment).
                if src.hasPrefix("minis://"), URL(string: src) == nil,
                   let fixed = encodeRawMinisURL(src) {
                    return fixed.absoluteString
                }
                return src
            }
        }
        // Strip leading `./` and any leading slashes.
        var trimmed = src
        while trimmed.hasPrefix("./") { trimmed.removeFirst(2) }
        while trimmed.hasPrefix("/") { trimmed.removeFirst() }
        // Percent-encode each path segment so multi-byte characters
        // (CJK, emoji, spaces) don't break URL parsing.
        let segments = trimmed.split(separator: "/", omittingEmptySubsequences: false)
        let encoded = segments.map { seg -> String in
            String(seg).addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? String(seg)
        }.joined(separator: "/")
        return "minis://workspace/\(encoded)"
    }

    /// Drop the currently-loaded bitmap so the next `beginLoadingIfNeeded`
    /// re-reads the source from disk. Called by the renderer when the
    /// on-disk fingerprint for this source changes between renders.
    func invalidateLoadedImage() {
        // [T-img-placeholder-stuck-diag] The only path that un-loads an image.
        // It was silent, which left "hasImg=true earlier, placeholder now"
        // unexplainable from a log: nothing recorded who dropped the bitmap.
        AppLogger(category: "AttachHotPath")
            .info("[IMG][INVALIDATE] src=\(Self.shortSrc(self.source)) ptr=\(ObjectIdentifier(self).hashValue & 0xFFFFFF) hadImg=\(self.loadedImage != nil) wasLoading=\(self.isLoading) gen=\(self.loadGeneration)")
        loadedImage = nil
        loadedFingerprint = nil
        resolvedFileURL = nil
        fileNotFound = false
        retriesRemaining = 15
        needsViewRebuild = true
        // [T-ios-image-single-writer] Invalidate any in-flight load: its
        // completion captured the old generation and will now be dropped,
        // so a stale bitmap can never overwrite the reload this invalidation
        // is about to trigger.
        loadGeneration &+= 1
        isLoading = false
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    private static let transparentImage: UIImage = {
        UIGraphicsImageRenderer(size: CGSize(width: 1, height: 1)).image { _ in }
    }()

    private static let placeholderHeight: CGFloat = 200
    /// Match MarkdownUI's maxWidth: 400 for images
    private static let maxImageWidth: CGFloat = 400
    /// [T-md-image-shadow-clip] Breathing room reserved on EVERY side of the
    /// rendered image inside its attachment box so the drop shadow
    /// (radius 4, y-offset 2) draws fully instead of being clipped by the
    /// text view's clipsToBounds at full-width images. attachmentBounds and
    /// makeImageView MUST use the same value or the cell height drifts.
    private static let imageShadowInset: CGFloat = 6

    override func attachmentBounds(for textContainer: NSTextContainer?, proposedLineFragment lineFrag: CGRect, glyphPosition position: CGPoint, characterIndex charIndex: Int) -> CGRect {
        // Quantize the line-fragment width to a 4pt bucket. TextKit can call
        // attachmentBounds many times per layout pass with widths that differ
        // by sub-point floats (e.g. 329.83333 vs 330.0) as the container width
        // flows through cell self-sizing; quantizing keeps the returned box
        // geometry stable across those calls. Visually imperceptible.
        let rawWidth = lineFrag.width
        let width = (rawWidth / 4.0).rounded() * 4.0
        attachmentBoundsCallCount &+= 1
        // [AttachHotPath] Per-call log capped at first 5 + every 50 to avoid log
        // flooding while still proving cadence vs streaming token rate.
        let cnt = attachmentBoundsCallCount
        if cnt <= 5 || cnt % 50 == 0 {
            AppLogger(category: "AttachHotPath").info("[IMG][BOUNDS] #\(cnt) src=\(Self.shortSrc(self.source)) ptr=\(ObjectIdentifier(self).hashValue & 0xFFFFFF) rawW=\(String(format: "%.1f", rawWidth)) bucketW=\(String(format: "%.0f", width)) hasImg=\(self.loadedImage != nil)")
        }

        // [T-img-placeholder-stuck-diag] Which branch produced the height.
        // `hasImg` alone could not distinguish "loaded" from "known-size
        // fallback" from "200pt placeholder", and the placeholder branch is
        // the one that reproduces the reported symptom.
        if cnt <= 5 || cnt % 50 == 0 {
            let branch = loadedImage != nil ? "LOADED"
                : (NativeMediaImageCache.shared.size(forSource: Self.canonicalizeMarkdownImageSource(source)) != nil ? "KNOWN-SIZE" : "PLACEHOLDER-200")
            AppLogger(category: "AttachHotPath")
                .info("[IMG][BOUNDS-BRANCH] #\(cnt) src=\(Self.shortSrc(self.source)) ptr=\(ObjectIdentifier(self).hashValue & 0xFFFFFF) branch=\(branch)")
        }

        if let img = loadedImage {
            // [T-md-image-shadow-clip] Inset the displayed image by
            // shadowInset per side so the drop shadow renders INSIDE the
            // attachment box. Previously the image filled the full box width;
            // for full-width images the shadow spilled past the text view's
            // bounds (clipsToBounds=true) and was visibly cut off left/right.
            let boxWidth = min(min(width, img.size.width + Self.imageShadowInset * 2), Self.maxImageWidth)
            let imgWidth = max(boxWidth - Self.imageShadowInset * 2, 40)
            let aspect = img.size.height / max(img.size.width, 1)
            let maxH = UIScreen.main.bounds.height / 2
            let h = min(imgWidth * aspect, maxH)

            // [T-ios-image-single-writer] attachmentBounds is PURE now — it
            // measures and returns, nothing else. The bounds-time re-downsample
            // that used to live here (fire a detached decode task from inside a
            // TextKit measurement callback, replacing `loadedImage` when it
            // landed) was the root of the placeholder-stuck family: measurement
            // runs many times per layout pass at oscillating widths, so the
            // side effect fired repeatedly and concurrently, completions landed
            // out of order, and a silently-failed task left a
            // never-rolled-back marker that blocked all retries. Display-size
            // decoding now happens exactly once, in the load pipeline
            // (`displayTargetPixels`), where the aspect ratio is known and
            // there is a single completion path.

            // Return the attachment box as `imgWidth` (already clamped by
            // `maxImageWidth` and the image's own intrinsic width), NOT the
            // raw `width`. TextKit can pass `lineFrag.width = 10_000_000.0`
            // as an "unconstrained" probe during intermediate layout passes;
            // returning that value unchanged gave TextKit an attachment box
            // 10M points wide, which invalidates line-fragment geometry and
            // causes neighbouring passes (at the real container width) to
            // compute a different bounds, feeding a layout loop that can walk
            // past the 5s watchdog budget. [AttachHang fix]
            // Box = image + shadow breathing room on ALL sides (geometry must
            // match makeImageView's container exactly, or the cell height
            // drifts — the historical attachment-clip class of bugs).
            return CGRect(x: 0, y: 0, width: imgWidth + Self.imageShadowInset * 2,
                          height: h + Self.imageShadowInset * 2)
        }
        // No `loadedImage` yet — but if we've ever loaded this source before
        // we have its pixel size recorded globally. Use that to compute the
        // correct attachment height on the very first layout pass, instead of
        // returning the 200pt placeholder. Without this:
        //   1. First updateUIView creates a fresh ImageAttachment (cacheCount=0)
        //   2. SwiftUI sizeThatFits → attachmentBounds → placeholder 200pt
        //   3. Cell self-sizes to 276pt (placeholder + surrounding text)
        //   4. Async image load completes, attachmentBounds now returns 280pt
        //   5. invalidateCellSizeIfNeeded fires prev=271→new=358 delta=+87
        //   6. That late grow is sometimes lost (deferSelfSizing rejects it,
        //      SwiftUI's UIHostingConfiguration.systemLayoutSizeFitting still
        //      caches 276pt from step 3, etc.)
        //   7. Cell stays at 276pt; the UITextView inside grows to 358pt and
        //      gets clipped by the cell's clipsToBounds — image bottom cut
        //      off and the trailing prose after the image disappears.
        // [AttachHang preload-bounds fix]
        let canonicalSrc = Self.canonicalizeMarkdownImageSource(source)
        if let knownSize = NativeMediaImageCache.shared.size(forSource: canonicalSrc) {
            // [T-md-image-shadow-clip] Same inset geometry as the loaded path.
            let boxWidth = min(min(width, knownSize.width + Self.imageShadowInset * 2), Self.maxImageWidth)
            let imgWidth = max(boxWidth - Self.imageShadowInset * 2, 40)
            let aspect = knownSize.height / max(knownSize.width, 1)
            let maxH = UIScreen.main.bounds.height / 2
            let h = min(imgWidth * aspect, maxH)
            return CGRect(x: 0, y: 0, width: imgWidth + Self.imageShadowInset * 2,
                          height: h + Self.imageShadowInset * 2)
        }
        // [T-attach-bounds-probe-kick] First time we see this source. Ask for a
        // header probe before returning the 200pt box, so the NEXT layout pass
        // can take the recorded-size branch above.
        //
        // Without this the three branches formed a closed loop for any source
        // whose load had not started yet:
        //
        //   no recorded size → 200pt placeholder → no load kicked
        //     → probeAndPublishSize never runs → still no recorded size → …
        //
        // and only an outside event (the cell being rebuilt on scroll) could
        // break it. Measured on device 2026-09-22: an image written by a
        // background tool at 22:16:15 rendered at 22:16:42 with
        // `branch=PLACEHOLDER-200` five times and NO `[Load] dispatching` at
        // all; the first real load came 9m18s later when the row was scrolled
        // back into view. The file was present and decoded fine (970x1120) —
        // nothing was slow, the load simply was never asked for.
        //
        // TextKit probes this method with `lineFrag.width = 10_000_000` during
        // intermediate passes (see the loaded branch), and those passes are
        // discarded — skip them rather than spend a probe on a throwaway.
        if rawWidth < Self.unconstrainedProbeWidth {
            Self.kickHeaderProbe(source: source, canonicalSrc: canonicalSrc)
        }
        let placeholderWidth = min(width, Self.maxImageWidth)
        return CGRect(x: 0, y: 0, width: placeholderWidth, height: Self.placeholderHeight)
    }

    /// [T-attach-bounds-probe-kick] Width at or above which a `lineFrag.width`
    /// is TextKit's "unconstrained" probe rather than a real container width.
    static let unconstrainedProbeWidth: CGFloat = 1_000_000

    /// Sources a probe has already been attempted for, so a method called once
    /// per layout pass cannot queue the same work repeatedly.
    ///
    /// Deliberately records the attempt, not the success: a source that has no
    /// resolvable file (a remote URL, a deleted attachment) must not re-probe on
    /// every pass either. A successful probe records a size, which makes the
    /// branch above win and stops the calls at the source.
    private static let probeKickedLock = NSLock()
    private static var probeKicked: Set<String> = []

    /// Run `probeAndPublishSize` OFF the layout pass, once per source.
    ///
    /// `attachmentBounds` is called from inside TextKit's layout loop — tens of
    /// times per cell, thousands of times while scrolling (the diagnostic
    /// counters in this file reach `#350`). Even a millisecond-cheap
    /// `CGImageSourceCopyPropertiesAtIndex` does not belong there, and
    /// `recordSize` writes UserDefaults. So the probe is dispatched and the
    /// current pass still returns the placeholder; the notification it posts on
    /// success is what re-measures the cell.
    private static func kickHeaderProbe(source: String, canonicalSrc: String) {
        guard NativeMediaImageCache.shared.size(forSource: canonicalSrc) == nil else { return }
        probeKickedLock.lock()
        let alreadyKicked = !probeKicked.insert(canonicalSrc).inserted
        probeKickedLock.unlock()
        guard !alreadyKicked else { return }

        // Local files only. A remote source has no header to read without a
        // network fetch, which is the load pipeline's job, not a bounds call's.
        guard let url = URL(string: canonicalSrc), url.scheme == "minis" else { return }
        Task.detached(priority: .utility) {
            guard let resolved = resolveMinisFileURLForNativeText(url: url) else { return }
            imgLogger.info("[MinisImage][Probe] bounds-kick src=\(canonicalSrc) — placeholder branch had no recorded size")
            Self.probeAndPublishSize(at: resolved, canonicalSrc: canonicalSrc)
        }
    }

    /// [T-ios-image-squish-probe] Read pixel dimensions from the file HEADER
    /// only — CGImageSource property lookup decodes no pixel data, so this is
    /// millisecond-cheap even on multi-MB files. Orientation-aware: EXIF
    /// orientations 5–8 are 90°-rotated, so displayed width/height swap.
    private static func probePixelSize(at url: URL) -> CGSize? {
        let opts = [kCGImageSourceShouldCache: false] as CFDictionary
        guard let src = CGImageSourceCreateWithURL(url as CFURL, opts),
              let props = CGImageSourceCopyPropertiesAtIndex(src, 0, opts) as? [CFString: Any],
              let w = (props[kCGImagePropertyPixelWidth] as? NSNumber)?.doubleValue,
              let h = (props[kCGImagePropertyPixelHeight] as? NSNumber)?.doubleValue,
              w > 0, h > 0 else { return nil }
        if let o = (props[kCGImagePropertyOrientation] as? NSNumber)?.uint32Value, (5...8).contains(o) {
            return CGSize(width: h, height: w)
        }
        return CGSize(width: w, height: h)
    }

    /// [T-ios-image-squish-probe] Record a header-probed size and kick the
    /// cell re-measure chain BEFORE the heavyweight decode runs. This is the
    /// fc6a5bd43 lesson applied to images: a never-seen portrait image (e.g.
    /// 400×800) used to sit on the fixed 200pt placeholder until the full
    /// read + ImageIO downsample finished, and that whole window measured the
    /// cell hundreds of points short — trailing text drew over the image.
    /// With the probe, attachmentBounds' recorded-size path returns the true
    /// aspect ratio on the very next layout pass. No-op when the size is
    /// already recorded (repeat renders, or the decode won the race).
    private static func probeAndPublishSize(at url: URL, canonicalSrc: String) {
        guard NativeMediaImageCache.shared.size(forSource: canonicalSrc) == nil else { return }
        guard let size = probePixelSize(at: url) else { return }
        NativeMediaImageCache.shared.recordSize(size, forSource: canonicalSrc)
        imgLogger.info("[MinisImage][Probe] header size=\(Int(size.width))x\(Int(size.height)) src=\(canonicalSrc) — publishing before full decode")
        DispatchQueue.main.async {
            NotificationCenter.default.post(name: .minisAttachmentSizeChanged, object: canonicalSrc)
        }
    }

    /// [T-ios-image-single-writer] The ONLY code path that writes
    /// `loadedImage`. Every adoption — cache hit, disk decode, HTTP fetch —
    /// funnels through here on the main thread, and the write is always paired
    /// with the refresh signal (`onLoad` + the size-changed notification).
    ///
    /// The pairing is the whole point. Two generations of placeholder-stuck
    /// bugs on this class were, at bottom, "state changed but no signal
    /// followed": first a load completion racing the render pass (the stale
    /// `loaded=false` window), then a bounds-time re-decode assigning the
    /// property bare with no refresh behind it. Making the bare assignment
    /// inexpressible closes the class of bug, not just the two instances.
    private func adoptLoaded(_ image: UIImage, fingerprint: String, canonicalSrc: String, via: String) {
        loadedImage = image
        loadedFingerprint = fingerprint
        isLoading = false
        fileNotFound = false
        imgLogger.info("[MinisImage][Adopt] via=\(via) src=\(canonicalSrc) size=\(Int(image.size.width))x\(Int(image.size.height))")
        onLoad?()
        // Adoption grows the cell: placeholder bounds → image bounds. The
        // cell must re-measure even on the synchronous cache-hit path.
        NotificationCenter.default.post(name: .minisAttachmentSizeChanged, object: canonicalSrc)
    }

    func beginLoadingIfNeeded() {
        // Canonicalize scheme-less / relative sources to minis://workspace/…
        // so the rest of the pipeline (cache key, resolve, fingerprint)
        // treats them uniformly. Agents writing plain markdown like
        // `![img](foo.png)` or `![img](subdir/foo.png)` land here.
        let canonicalSrc = Self.canonicalizeMarkdownImageSource(source)
        if canonicalSrc != source {
            imgLogger.info("[MinisImage][Load] canonicalized src=\(self.source) → \(canonicalSrc)")
        }

        // [T-ios-image-single-writer] Cache first, flags second — the shared
        // cache is the ground truth for "is this bitmap available";
        // `isLoading` is merely scheduling state. With the guard first (the
        // old order), a view that arrived while a load was in flight returned
        // early and never saw the cache, even after that load had populated
        // it: the exact window every "first open shows grey boxes, re-enter
        // fixes it" report landed in. Fingerprint-keyed so an in-place rewrite
        // of the same minis:// path misses and falls through to a fresh decode.
        let fpKey = minisMediaCacheKey(for: canonicalSrc)
        if loadedImage == nil, let cached = NativeMediaImageCache.shared.image(for: fpKey) {
            adoptLoaded(cached, fingerprint: fpKey, canonicalSrc: canonicalSrc, via: "memory-cache")
            return
        }

        guard loadedImage == nil, !isLoading else {
            imgLogger.info("[MinisImage][Load] skip src=\(self.source) alreadyLoaded=\(self.loadedImage != nil) isLoading=\(self.isLoading) — the in-flight completion or the next render's cache check will adopt")
            return
        }
        // Reset fileNotFound so we don't spin; it will be set again if still missing.
        fileNotFound = false
        guard retriesRemaining > 0 else {
            imgLogger.warning("[MinisImage][Load] no retries left src=\(self.source)")
            return
        }
        retriesRemaining -= 1
        isLoading = true
        // [T-ios-image-single-writer] Stamp this dispatch. The completion
        // re-checks the stamp on main; invalidateLoadedImage or a newer
        // dispatch bumps it, and the stale completion is dropped instead of
        // overwriting a newer state. Out-of-order completions become
        // impossible by construction rather than improbable by guard.
        loadGeneration &+= 1
        let gen = loadGeneration
        let parsedURL = URL(string: canonicalSrc)
        imgLogger.info("[MinisImage][Load] START gen=\(gen) src=\(canonicalSrc) scheme=\(parsedURL?.scheme ?? "nil") host=\(parsedURL?.host ?? "nil") path=\(parsedURL?.path ?? "nil") ext=\(parsedURL?.pathExtension ?? "nil") retriesRemaining=\(self.retriesRemaining)")

        let src = canonicalSrc
        let isMinisURL = URL(string: src).map { $0.scheme == "minis" } ?? false
        // [T-ios-failed-image-refetch-storm] For remote (non-minis) URLs that
        // failed recently, don't re-dispatch a network fetch on every cell
        // recycle — render the placeholder and bail. minis:// is exempt: those
        // are local files that may be written shortly after the markdown
        // references them, so the retriesRemaining-scheduled flow must stay.
        if !isMinisURL, NativeMediaImageCache.shared.isRecentlyFailed(src) {
            imgLogger.info("[MinisImage][Load] SUPPRESSED (recent failure within TTL) src=\(src)")
            isLoading = false
            fileNotFound = true
            return
        }
        imgLogger.info("[MinisImage][Load] dispatching async load src=\(src) isMinisURL=\(isMinisURL)")
        // [T-ios-image-single-writer] Captured on the caller's (main) thread;
        // `displayTargetPixels` needs it off-main where UIScreen is off-limits.
        let screenScale = UIScreen.main.scale
        Task.detached(priority: .userInitiated) {
            var fileURL: URL?
            let img: UIImage?
            if let url = URL(string: src), url.scheme == "minis" {
                imgLogger.info("[MinisImage][Load] resolving minis:// URL src=\(src) host=\(url.host ?? "nil") path=\(url.path)")
                if let resolved = resolveMinisFileURLForNativeText(url: url) {
                    imgLogger.info("[MinisImage][Load] minis:// resolved to localPath=\(resolved.path)")
                    fileURL = resolved
                    // [T-ios-image-squish-probe] Publish the true aspect ratio
                    // from the file header before paying for the full decode.
                    Self.probeAndPublishSize(at: resolved, canonicalSrc: src)
                    if let data = try? Data(contentsOf: resolved) {
                        imgLogger.info("[MinisImage][Load] read \(data.count) bytes from localPath=\(resolved.path)")
                        // [T-ios-image-single-writer] Decode straight to display
                        // size — the one and only decode this image gets.
                        let downsampled = downsampleImageData(data, maxPixelSize: displayTargetPixels(for: data, screenScale: screenScale))
                        if let downsampled {
                            imgLogger.info("[MinisImage][Load] downsample OK src=\(src) resultSize=\(downsampled.size.width)x\(downsampled.size.height)")
                        } else {
                            imgLogger.error("[MinisImage][Load] downsample FAILED src=\(src) dataSize=\(data.count)")
                        }
                        img = downsampled
                    } else {
                        imgLogger.error("[MinisImage][Load] Data(contentsOf:) FAILED localPath=\(resolved.path)")
                        img = nil
                    }
                } else {
                    imgLogger.warning("[MinisImage][Load] resolveMinisFileURLForNativeText returned nil src=\(src)")
                    img = nil
                }
            } else if let url = URL(string: src), url.scheme == "http" || url.scheme == "https" {
                imgLogger.info("[MinisImage][Load] fetching HTTP(S) url=\(src)")
                if let data = try? Data(contentsOf: url) {
                    imgLogger.info("[MinisImage][Load] HTTP fetched \(data.count) bytes src=\(src)")
                    img = downsampleImageData(data, maxPixelSize: displayTargetPixels(for: data, screenScale: screenScale))
                } else {
                    imgLogger.warning("[MinisImage][Load] HTTP fetch FAILED src=\(src)")
                    img = nil
                }
            } else if let url = URL(string: src) {
                // file URL or relative
                imgLogger.info("[MinisImage][Load] trying file/relative URL scheme=\(url.scheme ?? "nil") path=\(url.path)")
                fileURL = url
                // [T-ios-image-squish-probe] Same early header probe as the
                // minis:// branch. HTTP(S) is deliberately NOT probed — a
                // range-request header fetch isn't worth the complexity; the
                // full download records the size as before.
                Self.probeAndPublishSize(at: url, canonicalSrc: src)
                if let data = try? Data(contentsOf: url) {
                    imgLogger.info("[MinisImage][Load] file loaded \(data.count) bytes src=\(src)")
                    img = downsampleImageData(data, maxPixelSize: displayTargetPixels(for: data, screenScale: screenScale))
                } else {
                    imgLogger.warning("[MinisImage][Load] file load FAILED src=\(src)")
                    img = nil
                }
            } else {
                imgLogger.error("[MinisImage][Load] cannot parse URL src=\(src)")
                img = nil
            }

            // Recompute the fingerprint post-load in case the file was
            // rewritten between the pre-check at entry and this point.
            let postLoadKey = minisMediaCacheKey(for: src)
            if let img {
                imgLogger.info("[MinisImage][Load] SUCCESS src=\(src) finalSize=\(img.size.width)x\(img.size.height) — caching in memory")
                NativeMediaImageCache.shared.set(img, for: postLoadKey)
                // Also record the size (keyed by canonical source) so future
                // ImageAttachment instances can compute correct bounds before
                // the bitmap reload finishes. [AttachHang preload-bounds]
                NativeMediaImageCache.shared.recordSize(img.size, forSource: src)
                // [T-ios-failed-image-refetch-storm] A previously-failed URL
                // that now succeeded — clear its negative-cache entry.
                if !isMinisURL { NativeMediaImageCache.shared.clearFailure(src) }
            } else {
                imgLogger.warning("[MinisImage][Load] FAILED src=\(src) — no image produced")
                // [T-ios-failed-image-refetch-storm] Negative-cache remote
                // failures so cell recycling during scroll doesn't re-fetch the
                // same broken URL every recycle (the image-session decel storm).
                // minis:// is exempt — its not-yet-written-file case is handled
                // by the retriesRemaining-scheduled retry below.
                if !isMinisURL { NativeMediaImageCache.shared.recordFailure(src) }
            }

            await MainActor.run {
                // [T-ios-image-single-writer] Stale-completion gate. If the
                // generation moved on (invalidateLoadedImage ran, or a newer
                // dispatch superseded this one), this result belongs to a dead
                // request — drop it. The bitmap is already in the shared cache
                // above, so the live generation adopts it from there anyway;
                // nothing is lost, and nothing stale ever lands.
                guard gen == self.loadGeneration else {
                    imgLogger.info("[MinisImage][Load] DROP STALE completion gen=\(gen) current=\(self.loadGeneration) src=\(src)")
                    return
                }
                self.resolvedFileURL = fileURL
                if let img {
                    self.adoptLoaded(img, fingerprint: postLoadKey, canonicalSrc: src, via: "disk-load")
                } else {
                    self.isLoading = false
                    if isMinisURL && self.retriesRemaining > 0 {
                        imgLogger.info("[MinisImage][Load] RETRY scheduled src=\(src) retriesRemaining=\(self.retriesRemaining)")
                        self.fileNotFound = true
                        DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { [weak self] in
                            guard let self, self.fileNotFound else { return }
                            self.beginLoadingIfNeeded()
                        }
                    } else {
                        if isMinisURL {
                            imgLogger.error("[MinisImage][Load] GAVE UP src=\(src) — all retries exhausted")
                        }
                        // Failure still signals: views waiting on this load
                        // must get a pass to render their file-not-found state
                        // instead of a placeholder that never resolves.
                        self.onLoad?()
                    }
                }
            }
        }
    }


    func makeView(width: CGFloat) -> UIView {
        makeViewCallCount &+= 1
        // [AttachHotPath] makeView call counter — the GROUND-TRUTH signal:
        // if this fires more than once per attachment per layout pass, the
        // UIImageView subview is being rebuilt and we have a leak in the
        // updateAttachmentViews reuse path.
        AppLogger(category: "AttachHotPath").info("[IMG][MAKEVIEW] #\(self.makeViewCallCount) src=\(Self.shortSrc(self.source)) ptr=\(ObjectIdentifier(self).hashValue & 0xFFFFFF) hasImg=\(self.loadedImage != nil) width=\(String(format: "%.0f", width))")
        if let img = loadedImage {
            imgLogger.info("[MinisImage][MakeView] rendering LOADED image src=\(self.source) imgSize=\(img.size.width)x\(img.size.height) containerWidth=\(width)")
            return makeImageView(img, width: width)
        } else {
            imgLogger.info("[MinisImage][MakeView] rendering PLACEHOLDER src=\(self.source) containerWidth=\(width) fileNotFound=\(self.fileNotFound) retriesRemaining=\(self.retriesRemaining)")
            return makePlaceholderView(width: width)
        }
    }

    private func makeImageView(_ img: UIImage, width: CGFloat) -> UIView {
        // [T-md-image-shadow-clip] Mirror attachmentBounds' inset geometry:
        // the image is inset by imageShadowInset per side inside the
        // attachment box so the shadow renders fully within the text view's
        // clip bounds (it used to be cut off left/right on full-width images).
        let boxWidth = min(min(width, img.size.width + Self.imageShadowInset * 2), Self.maxImageWidth)
        let imgWidth = max(boxWidth - Self.imageShadowInset * 2, 40)
        let aspect = img.size.height / max(img.size.width, 1)
        let maxH = UIScreen.main.bounds.height / 2
        let h = min(imgWidth * aspect, maxH)
        imgLogger.info("[MinisImage][MakeView] layout src=\(self.source) displayWidth=\(imgWidth) displayHeight=\(h) aspect=\(aspect) maxImageWidth=\(Self.maxImageWidth)")

        let shadowInset: CGFloat = Self.imageShadowInset
        // Container == the attachment box (image + shadow room on all sides).
        let container = UIView(frame: CGRect(x: 0, y: 0, width: imgWidth + shadowInset * 2, height: h + shadowInset * 2))
        container.backgroundColor = .clear
        container.clipsToBounds = false

        // Shadow wrapper — positioned at the inset so the shadow's spill stays
        // inside the container/attachment box.
        let shadowView = UIView(frame: CGRect(x: shadowInset, y: shadowInset, width: imgWidth, height: h))
        shadowView.backgroundColor = .clear
        shadowView.layer.shadowColor = UIColor.black.cgColor
        shadowView.layer.shadowOpacity = 0.15
        shadowView.layer.shadowRadius = 4
        shadowView.layer.shadowOffset = CGSize(width: 0, height: 2)
        shadowView.layer.shadowPath = UIBezierPath(roundedRect: CGRect(x: 0, y: 0, width: imgWidth, height: h), cornerRadius: 8).cgPath

        // Image view — clipped to rounded corners, black background for transparent/white images
        let imageView = UIImageView(image: img)
        imageView.contentMode = .scaleAspectFit
        imageView.backgroundColor = .black
        imageView.frame = shadowView.bounds
        imageView.layer.cornerRadius = 8
        imageView.clipsToBounds = true
        imageView.isUserInteractionEnabled = true

        let tap = ImageTapGesture(target: nil, action: nil)
        tap.attachedImage = img
        tap.sourceURL = source
        tap.messageId = messageId
        tap.addTarget(tap, action: #selector(ImageTapGesture.handleTap))
        imageView.addGestureRecognizer(tap)

        shadowView.addSubview(imageView)
        container.addSubview(shadowView)
        return container
    }

    private func makePlaceholderView(width: CGFloat) -> UIView {
        let h = Self.placeholderHeight
        let container = UIView(frame: CGRect(x: 0, y: 0, width: width, height: h))

        let bg = UIView(frame: CGRect(x: 0, y: 0, width: min(width, 400), height: h))
        bg.backgroundColor = .secondarySystemBackground
        bg.layer.cornerRadius = 8
        bg.clipsToBounds = true
        container.addSubview(bg)

        let iconConfig = UIImage.SymbolConfiguration(pointSize: 32, weight: .light)
        let icon = UIImageView(image: UIImage(systemName: "photo", withConfiguration: iconConfig))
        icon.tintColor = .tertiaryLabel
        icon.sizeToFit()
        icon.center = CGPoint(x: bg.bounds.midX, y: bg.bounds.midY - 12)
        bg.addSubview(icon)

        let filename = source.components(separatedBy: "/").last ?? source
        let label = UILabel()
        label.text = filename
        label.font = .systemFont(ofSize: 12)
        label.textColor = .secondaryLabel
        label.textAlignment = .center
        label.frame = CGRect(x: 8, y: icon.frame.maxY + 8, width: bg.bounds.width - 16, height: 16)
        bg.addSubview(label)

        return container
    }
}

/// Tap gesture recognizer that routes a markdown-embedded image tap up to
/// the SwiftUI layer so it can present a paged gallery of **all** inline
/// images in the same assistant message.
///
/// When `messageId` is set, we post a `MarkdownImageTapRouter.tappedNotification`
/// and let `AIChatView` resolve the message → full gallery item list.
/// When `messageId` is nil (standalone preview, e.g. a markdown view outside
/// a chat message), we fall back to the legacy single-image fullscreen
/// preview so nothing breaks.
private final class ImageTapGesture: UITapGestureRecognizer {
    var attachedImage: UIImage?
    var sourceURL: String?
    var messageId: UUID?

    @objc func handleTap() {
        // Preferred path: route up to SwiftUI so a paged gallery can be shown.
        if let messageId, let sourceURL {
            MarkdownImageTapRouter.postTap(messageId: messageId, sourceURL: sourceURL)
            return
        }
        // Fallback: no message context — present a single-image fullscreen
        // preview directly, same as before.
        guard let image = attachedImage else { return }
        guard let presenter = self.view?.nearestViewController() else { return }
        let scrollView = self.view?.enclosingScrollView()
        let savedOffset = scrollView?.contentOffset
        let preview = ScrollRestoringDismissWrapper(scrollView: scrollView, savedOffset: savedOffset) {
            ImagePreviewView(image: image)
        }
        let hosting = UIHostingController(rootView: preview)
        hosting.modalPresentationStyle = .overFullScreen
        hosting.modalTransitionStyle = .crossDissolve
        presenter.present(hosting, animated: true)
    }
}

/// Wraps a fullscreen preview view and restores scroll position on disappear.
private struct ScrollRestoringDismissWrapper<Content: View>: View {
    private weak var scrollView: UIScrollView?
    private let savedOffset: CGPoint?
    private let content: Content

    init(scrollView: UIScrollView?, savedOffset: CGPoint?, @ViewBuilder content: () -> Content) {
        self.scrollView = scrollView
        self.savedOffset = savedOffset
        self.content = content()
    }

    var body: some View {
        content
            .onDisappear {
                if let scrollView, let savedOffset {
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) {
                        scrollView.setContentOffset(savedOffset, animated: false)
                    }
                }
            }
    }
}

// MARK: - Video Attachment

final class VideoAttachment: NSTextAttachment {
    let source: String
    let theme: SelectableMarkdownTheme
    private(set) var thumbnail: UIImage?
    private var isLoading = false
    private var resolvedURL: URL?
    var onLoad: (() -> Void)?

    init(source: String, theme: SelectableMarkdownTheme) {
        self.source = source
        self.theme = theme
        super.init(data: nil, ofType: nil)
        self.image = Self.transparentImage
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    private static let transparentImage: UIImage = {
        UIGraphicsImageRenderer(size: CGSize(width: 1, height: 1)).image { _ in }
    }()

    private static let placeholderHeight: CGFloat = 200

    /// [T-video-squish-evidence] Last branch `attachmentBounds` answered from,
    /// so the log shows each TRANSITION (placeholder → probed → thumbnail)
    /// exactly once instead of once per TextKit probe. Value: 0 placeholder,
    /// 1 recorded-size, 2 thumbnail.
    private var lastBoundsBranch: Int = -1

    override func attachmentBounds(for textContainer: NSTextContainer?, proposedLineFragment lineFrag: CGRect, glyphPosition position: CGPoint, characterIndex charIndex: Int) -> CGRect {
        let width = min(lineFrag.width, 400)
        if let thumb = thumbnail {
            let aspect = thumb.size.height / max(thumb.size.width, 1)
            let h = min(width * aspect, UIScreen.main.bounds.height / 2)
            logBoundsBranch(2, height: h + 24, aspect: aspect, width: width)
            // +24 for filename label below
            return CGRect(x: 0, y: 0, width: ios15ClampProbeWidth(lineFrag.width, textContainer: textContainer), height: h + 24)
        }
        // [T-ios-video-squish] No thumbnail yet — use the recorded display
        // size (track-metadata probe or a previous run's thumbnail) so a
        // portrait video's placeholder already has the right aspect ratio
        // instead of the fixed 200pt box. Mirrors ImageAttachment's
        // recorded-size fallback (8f9ffc437).
        if let known = NativeMediaImageCache.shared.size(forSource: source),
           known.width > 0 {
            let aspect = known.height / known.width
            let h = min(width * aspect, UIScreen.main.bounds.height / 2)
            logBoundsBranch(1, height: h + 24, aspect: aspect, width: width)
            return CGRect(x: 0, y: 0, width: ios15ClampProbeWidth(lineFrag.width, textContainer: textContainer), height: h + 24)
        }
        // [T-attach-bounds-probe-kick] Same closed loop as ImageAttachment: with
        // no thumbnail and no recorded size this branch returns 200pt and kicks
        // nothing, so the track-metadata probe (which lives in the thumbnail
        // load) never runs and the next pass lands here again. Ask for it.
        if lineFrag.width < ImageAttachment.unconstrainedProbeWidth {
            Self.kickTrackProbe(source: source)
        }
        logBoundsBranch(0, height: Self.placeholderHeight, aspect: 0, width: width)
        return CGRect(x: 0, y: 0, width: ios15ClampProbeWidth(lineFrag.width, textContainer: textContainer), height: Self.placeholderHeight)
    }

    /// [T-attach-bounds-probe-kick] See `ImageAttachment.kickHeaderProbe` — same
    /// once-per-source, off-the-layout-pass contract, reading video track
    /// metadata instead of an image header.
    private static let probeKickedLock = NSLock()
    private static var probeKicked: Set<String> = []

    private static func kickTrackProbe(source: String) {
        guard NativeMediaImageCache.shared.size(forSource: source) == nil else { return }
        probeKickedLock.lock()
        let alreadyKicked = !probeKicked.insert(source).inserted
        probeKickedLock.unlock()
        guard !alreadyKicked else { return }

        guard let url = URL(string: source), url.scheme == "minis" else { return }
        Task.detached(priority: .utility) {
            guard let resolved = resolveMinisFileURLForNativeText(url: url) else { return }
            await Self.probeAndPublishTrackSize(asset: AVAsset(url: resolved), src: source, via: "bounds-kick")
        }
    }

    /// Record a video's display size from container metadata.
    ///
    /// Track metadata (naturalSize + preferredTransform) is read from the
    /// container header — far lighter than AVAssetImageGenerator, which spins up
    /// a decoder for a real frame. Recording it lets attachmentBounds return the
    /// true aspect ratio while the (slow) thumbnail is still cooking — the
    /// 8f9ffc437 header-probe idea applied to video. Orientation is handled by
    /// applying preferredTransform (portrait phone captures store a landscape
    /// naturalSize + 90° transform).
    ///
    /// Idempotent: no-op once a size is recorded, so the two callers (thumbnail
    /// load and the bounds kick) cannot double-publish.
    private static func probeAndPublishTrackSize(asset: AVAsset, src: String, via: String) async {
        guard NativeMediaImageCache.shared.size(forSource: src) == nil,
              let track = try? await asset.loadTracks(withMediaType: .video).first,
              let (natural, transform) = try? await track.load(.naturalSize, .preferredTransform)
        else { return }
        let rect = CGRect(origin: .zero, size: natural).applying(transform)
        let displaySize = CGSize(width: abs(rect.width), height: abs(rect.height))
        guard displaySize.width > 0, displaySize.height > 0 else { return }
        NativeMediaImageCache.shared.recordSize(displaySize, forSource: src)
        imgLogger.info("[MinisVideo][Probe] via=\(via) track size=\(Int(displaySize.width))x\(Int(displaySize.height)) src=\(src) — publishing before thumbnail generation")
        await MainActor.run {
            NotificationCenter.default.post(name: .minisAttachmentSizeChanged, object: src)
        }
    }

    /// [T-video-squish-evidence] The 200-vs-real-height fact, with a
    /// timestamp. Emitted only when the answering branch CHANGES, so a burst
    /// of TextKit probes costs one line, not dozens. Pair with
    /// `[MinisVideo][Probe]` (when the size became known) and
    /// `[AttachmentSize] clear` (when the cell was asked to re-measure) to
    /// see whether the correction was late, or swallowed.
    private func logBoundsBranch(_ branch: Int, height: CGFloat, aspect: CGFloat, width: CGFloat) {
        guard branch != lastBoundsBranch else { return }
        lastBoundsBranch = branch
        let name = ["placeholder", "recordedSize", "thumbnail"][branch]
        imgLogger.info("[MinisVideo][Bounds] branch=\(name) h=\(String(format: "%.0f", height)) aspect=\(String(format: "%.2f", aspect)) w=\(String(format: "%.0f", width)) src=\(source)")
    }

    func beginLoadingIfNeeded() {
        guard thumbnail == nil, !isLoading else { return }
        isLoading = true

        let src = source
        // [T-video-squish-evidence] START of the async probe+thumbnail work.
        // The gap between this line and the first `[MinisVideo][Bounds]`
        // placeholder line is how long TextKit laid out at 200pt before the
        // probe was even kicked off.
        imgLogger.info("[MinisVideo][LoadStart] sizeKnown=\(NativeMediaImageCache.shared.size(forSource: src) != nil) src=\(src)")
        Task.detached(priority: .userInitiated) {
            var fileURL: URL?
            if let url = URL(string: src), url.scheme == "minis" {
                fileURL = resolveMinisFileURLForNativeText(url: url)
            } else if let url = URL(string: src) {
                fileURL = url
            }

            guard let fileURL else {
                await MainActor.run { self.isLoading = false }
                return
            }

            // Check thumbnail cache
            let cacheKey = fileURL.path
            if let cached = NativeMediaImageCache.shared.image(for: "thumb:" + cacheKey) {
                await MainActor.run {
                    self.thumbnail = cached
                    self.resolvedURL = fileURL
                    self.isLoading = false
                    self.onLoad?()
                    // Cell-side height re-measure: attachmentBounds now returns
                    // aspect-fit height instead of the 200pt placeholder, so
                    // the surrounding cell must invalidate its cached height.
                    // Without this, the cell stays at the placeholder height
                    // until some unrelated event (scroll, reconfigure) forces
                    // a re-measure (the "appears half-rendered, then snaps
                    // 10s later" bug).
                    NotificationCenter.default.post(name: .minisAttachmentSizeChanged, object: src)
                }
                return
            }

            let asset = AVAsset(url: fileURL)

            // [T-ios-video-squish] Probe the video track's display size BEFORE
            // generating the thumbnail. Track metadata (naturalSize +
            // preferredTransform) is read from the container header — far
            // lighter than AVAssetImageGenerator, which spins up a decoder for
            // a real frame. Recording it now lets attachmentBounds return the
            // true aspect ratio while the (slow) thumbnail is still cooking —
            // the 8f9ffc437 header-probe idea applied to video. Orientation is
            // handled by applying preferredTransform (portrait phone captures
            // store a landscape naturalSize + 90° transform).
            await Self.probeAndPublishTrackSize(asset: asset, src: src, via: "thumbnail-load")

            let generator = AVAssetImageGenerator(asset: asset)
            generator.appliesPreferredTrackTransform = true
            generator.maximumSize = CGSize(width: 400, height: 400)

            var thumb: UIImage?
            do {
                let cgImage = try generator.copyCGImage(at: .zero, actualTime: nil)
                thumb = UIImage(cgImage: cgImage)
            } catch {
                // Fallback: no thumbnail
            }

            if let thumb {
                NativeMediaImageCache.shared.set(thumb, for: "thumb:" + cacheKey)
                // Durable size record (the in-memory thumb cache dies on cold
                // start; the recorded size persists in UserDefaults). Also
                // covers assets whose track probe failed.
                NativeMediaImageCache.shared.recordSize(thumb.size, forSource: src)
            }

            await MainActor.run {
                self.thumbnail = thumb
                self.resolvedURL = fileURL
                self.isLoading = false
                self.onLoad?()
                if thumb != nil {
                    NotificationCenter.default.post(name: .minisAttachmentSizeChanged, object: src)
                }
            }
        }
    }

    func makeView(width: CGFloat) -> UIView {
        let maxW = min(width, 400)
        if let thumb = thumbnail {
            return makeThumbnailView(thumb, maxWidth: maxW, totalWidth: width)
        } else {
            return makePlaceholderView(maxWidth: maxW, totalWidth: width)
        }
    }

    private func makeThumbnailView(_ thumb: UIImage, maxWidth: CGFloat, totalWidth: CGFloat) -> UIView {
        let aspect = thumb.size.height / max(thumb.size.width, 1)
        let h = min(maxWidth * aspect, UIScreen.main.bounds.height / 2)

        let container = UIView(frame: CGRect(x: 0, y: 0, width: totalWidth, height: h + 24))
        container.backgroundColor = .clear

        let thumbView = UIImageView(image: thumb)
        thumbView.contentMode = .scaleAspectFill
        thumbView.frame = CGRect(x: 0, y: 0, width: maxWidth, height: h)
        thumbView.layer.cornerRadius = 8
        thumbView.clipsToBounds = true
        container.addSubview(thumbView)

        // Dark overlay
        let overlay = UIView(frame: thumbView.frame)
        overlay.backgroundColor = UIColor.black.withAlphaComponent(0.3)
        overlay.layer.cornerRadius = 8
        overlay.clipsToBounds = true
        container.addSubview(overlay)

        // Play icon
        let iconConfig = UIImage.SymbolConfiguration(pointSize: 44, weight: .regular)
        let playIcon = UIImageView(image: UIImage(systemName: "play.circle.fill", withConfiguration: iconConfig))
        playIcon.tintColor = .white.withAlphaComponent(0.9)
        playIcon.sizeToFit()
        playIcon.center = CGPoint(x: maxWidth / 2, y: h / 2)
        container.addSubview(playIcon)

        // Filename label with film icon
        let filename = source.components(separatedBy: "/").last ?? source
        let filmIconCfg = UIImage.SymbolConfiguration(pointSize: 10, weight: .regular)
        let filmIcon = UIImageView(image: UIImage(systemName: "film", withConfiguration: filmIconCfg))
        filmIcon.tintColor = .secondaryLabel
        filmIcon.frame = CGRect(x: 0, y: h + 6, width: 14, height: 12)
        container.addSubview(filmIcon)

        let label = UILabel()
        label.text = filename
        label.font = .systemFont(ofSize: 12)
        label.textColor = .secondaryLabel
        label.lineBreakMode = .byTruncatingMiddle
        label.frame = CGRect(x: 18, y: h + 4, width: maxWidth - 18, height: 16)
        container.addSubview(label)

        // Tap to play
        container.isUserInteractionEnabled = true
        let tap = VideoTapGesture(target: nil, action: nil)
        tap.fileURL = resolvedURL
        tap.addTarget(tap, action: #selector(VideoTapGesture.handleTap))
        container.addGestureRecognizer(tap)

        return container
    }

    private func makePlaceholderView(maxWidth: CGFloat, totalWidth: CGFloat) -> UIView {
        let h = Self.placeholderHeight
        let container = UIView(frame: CGRect(x: 0, y: 0, width: totalWidth, height: h))

        let bg = UIView(frame: CGRect(x: 0, y: 0, width: maxWidth, height: h))
        bg.backgroundColor = .secondarySystemBackground
        bg.layer.cornerRadius = 8
        bg.clipsToBounds = true
        container.addSubview(bg)

        let iconConfig = UIImage.SymbolConfiguration(pointSize: 44, weight: .regular)
        let icon = UIImageView(image: UIImage(systemName: "play.circle.fill", withConfiguration: iconConfig))
        icon.tintColor = .tertiaryLabel
        icon.sizeToFit()
        icon.center = CGPoint(x: bg.bounds.midX, y: bg.bounds.midY - 12)
        bg.addSubview(icon)

        let filename = source.components(separatedBy: "/").last ?? source
        let label = UILabel()
        label.text = filename
        label.font = .systemFont(ofSize: 12)
        label.textColor = .secondaryLabel
        label.textAlignment = .center
        label.frame = CGRect(x: 8, y: icon.frame.maxY + 8, width: bg.bounds.width - 16, height: 16)
        bg.addSubview(label)

        return container
    }
}

private final class VideoTapGesture: UITapGestureRecognizer {
    var fileURL: URL?

    @objc func handleTap() {
        guard let url = fileURL else { return }
        guard let presenter = self.view?.nearestViewController() else { return }
        // Save scroll position to restore after dismiss.
        let scrollView = self.view?.enclosingScrollView()
        let savedOffset = scrollView?.contentOffset
        // Reuse the shared MinisVideoFullscreenPlayer from AIChatView.
        let playerView = ScrollRestoringDismissWrapper(scrollView: scrollView, savedOffset: savedOffset) {
            MinisVideoFullscreenPlayer(fileURL: url)
        }
        let hosting = UIHostingController(rootView: playerView)
        hosting.modalPresentationStyle = .overFullScreen
        hosting.modalTransitionStyle = .crossDissolve
        presenter.present(hosting, animated: true)
    }
}

// MARK: - Audio Attachment

final class AudioAttachment: NSTextAttachment {
    let source: String
    let theme: SelectableMarkdownTheme
    private var resolvedURL: URL?
    private var isResolved = false

    static let attachmentHeight: CGFloat = 70

    init(source: String, theme: SelectableMarkdownTheme) {
        self.source = source
        self.theme = theme
        super.init(data: nil, ofType: nil)
        self.image = Self.transparentImage
        resolveURL()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    private static let transparentImage: UIImage = {
        UIGraphicsImageRenderer(size: CGSize(width: 1, height: 1)).image { _ in }
    }()

    private func resolveURL() {
        // Strip query parameters for file URL resolution (they are metadata, not part of the path)
        let cleanSource: String
        if let url = URL(string: source), var components = URLComponents(url: url, resolvingAgainstBaseURL: false) {
            components.queryItems = nil
            cleanSource = components.url?.absoluteString ?? source
        } else {
            cleanSource = source
        }
        if let url = URL(string: cleanSource), url.scheme == "minis" {
            resolvedURL = resolveMinisFileURLForNativeText(url: url)
        } else if let url = URL(string: cleanSource) {
            resolvedURL = url
        }
        isResolved = true
    }

    override func attachmentBounds(for textContainer: NSTextContainer?, proposedLineFragment lineFrag: CGRect, glyphPosition position: CGPoint, characterIndex charIndex: Int) -> CGRect {
        let width = lineFrag.width
        return CGRect(x: 0, y: 0, width: width, height: Self.attachmentHeight)
    }

    func makeView(width: CGFloat) -> UIView {
        let maxW = width
        let h = Self.attachmentHeight

        let container = UIView(frame: CGRect(x: 0, y: 0, width: width, height: h))
        container.backgroundColor = .clear

        let bg = UIView(frame: CGRect(x: 0, y: 0, width: maxW, height: h))
        bg.backgroundColor = .secondarySystemBackground
        bg.layer.cornerRadius = 10
        bg.clipsToBounds = true
        container.addSubview(bg)

        let rawFilename = source.components(separatedBy: "/").last ?? source
        let filename = rawFilename.components(separatedBy: "?").first ?? rawFilename

        // Waveform icon + filename
        let waveIcon = UIImageView(image: UIImage(systemName: "waveform"))
        waveIcon.tintColor = .secondaryLabel
        waveIcon.frame = CGRect(x: 10, y: 8, width: 14, height: 14)
        bg.addSubview(waveIcon)

        let nameLabel = UILabel()
        nameLabel.text = filename
        nameLabel.font = .systemFont(ofSize: 12)
        nameLabel.textColor = .secondaryLabel
        nameLabel.lineBreakMode = .byTruncatingMiddle
        nameLabel.frame = CGRect(x: 28, y: 8, width: maxW - 62, height: 16)
        bg.addSubview(nameLabel)

        // Play button
        let iconConfig = UIImage.SymbolConfiguration(pointSize: 22, weight: .regular)
        let playBtn = UIButton(type: .system)
        playBtn.setImage(UIImage(systemName: "play.circle.fill", withConfiguration: iconConfig), for: .normal)
        playBtn.tintColor = .systemOrange
        playBtn.frame = CGRect(x: 10, y: 30, width: 30, height: 30)
        bg.addSubview(playBtn)

        // Slider
        let slider = UISlider()
        slider.minimumTrackTintColor = .systemOrange
        slider.frame = CGRect(x: 46, y: 34, width: maxW - 100, height: 22)
        slider.value = 0
        bg.addSubview(slider)

        // Duration label
        let durLabel = UILabel()
        durLabel.text = "--:--"
        durLabel.font = .monospacedDigitSystemFont(ofSize: 11, weight: .regular)
        durLabel.textColor = .secondaryLabel
        durLabel.textAlignment = .right
        durLabel.frame = CGRect(x: maxW - 50, y: 36, width: 40, height: 16)
        bg.addSubview(durLabel)

        // Expand button (top-right)
        let expandBtn = UIButton(type: .system)
        let expandConfig = UIImage.SymbolConfiguration(pointSize: 11, weight: .medium)
        expandBtn.setImage(UIImage(systemName: "arrow.up.left.and.arrow.down.right", withConfiguration: expandConfig), for: .normal)
        expandBtn.tintColor = .secondaryLabel
        expandBtn.frame = CGRect(x: maxW - 28, y: 6, width: 22, height: 22)
        bg.addSubview(expandBtn)

        // Wire up audio playback controller
        let controller = InlineAudioController(fileURL: resolvedURL, playButton: playBtn, slider: slider, durationLabel: durLabel)
        // Keep controller alive by attaching to the view
        objc_setAssociatedObject(bg, &InlineAudioController.associatedKey, controller, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)

        // Expand button action
        let expandTap = AudioTapGesture(target: nil, action: nil)
        expandTap.fileURL = resolvedURL
        expandTap.addTarget(expandTap, action: #selector(AudioTapGesture.handleTap))
        expandBtn.addTarget(expandTap, action: #selector(AudioTapGesture.handleTap), for: .touchUpInside)
        // Keep expandTap alive
        objc_setAssociatedObject(expandBtn, &AudioTapGesture.expandTapKey, expandTap, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)

        // Tap on filename area opens fullscreen audio preview
        let tapTarget = UIView(frame: CGRect(x: 0, y: 0, width: maxW, height: 26))
        tapTarget.backgroundColor = .clear
        tapTarget.isUserInteractionEnabled = true
        bg.addSubview(tapTarget)
        let audioTap = AudioTapGesture(target: nil, action: nil)
        audioTap.fileURL = resolvedURL
        audioTap.addTarget(audioTap, action: #selector(AudioTapGesture.handleTap))
        tapTarget.addGestureRecognizer(audioTap)

        return container
    }
}

/// Tap gesture to open audio preview sheet.
private final class AudioTapGesture: UITapGestureRecognizer {
    static var expandTapKey: UInt8 = 0
    var fileURL: URL?

    @objc func handleTap() {
        guard let url = fileURL else { return }
        guard let presenter = self.view?.nearestViewController() else { return }
        // Playback continues seamlessly — global player is shared with preview
        let preview = MinisAudioPreviewView(fileURL: url, sourceSession: view?.owningChatSearchLink?.sessionId)
        let hosting = UIHostingController(rootView: preview)
        if let sheet = hosting.sheetPresentationController {
            sheet.detents = [.large()]
            sheet.prefersGrabberVisible = false
        }
        presenter.present(hosting, animated: true)
    }
}

/// Manages inline audio UI by delegating to GlobalAudioPlayer singleton.
private final class InlineAudioController: NSObject {
    static var associatedKey: UInt8 = 0

    private let fileURL: URL?
    private weak var playButton: UIButton?
    @MainActor private var audioSession: String? {
        playButton?.owningChatSearchLink?.sessionId ?? AIChatViewModel.activeSessionId
    }
    private weak var slider: UISlider?
    private weak var durationLabel: UILabel?
    private var cancellables = Set<AnyCancellable>()

    init(fileURL: URL?, playButton: UIButton, slider: UISlider, durationLabel: UILabel) {
        self.fileURL = fileURL
        self.playButton = playButton
        self.slider = slider
        self.durationLabel = durationLabel
        super.init()

        playButton.addTarget(self, action: #selector(togglePlayPause), for: .touchUpInside)
        slider.addTarget(self, action: #selector(sliderChanged), for: .valueChanged)

        // Pre-load duration for display
        // Note: auto_play is NOT triggered here because InlineAudioController is
        // re-created every time the view renders (including when re-entering a
        // conversation). Auto-play on LLM response is handled by
        // AIChatViewModel.triggerAutoPlayAudio() which only fires once at the end
        // of streaming.
        if let fileURL {
            Task.detached(priority: .userInitiated) {
                guard let p = try? AVAudioPlayer(contentsOf: fileURL) else { return }
                p.prepareToPlay()
                let dur = p.duration
                await MainActor.run {
                    slider.maximumValue = Float(dur)
                    durationLabel.text = Self.formatTime(dur)
                }
            }
        }

        // Subscribe to global player state on the main actor
        Task { @MainActor [weak self] in
            guard let self else { return }
            let gp = GlobalAudioPlayer.shared
            let iconConfig = UIImage.SymbolConfiguration(pointSize: 22, weight: .regular)

            gp.$isPlaying.combineLatest(gp.$activeFileURL)
                .receive(on: DispatchQueue.main)
                .sink { [weak self] playing, activeURL in
                    guard let self, let url = self.fileURL else { return }
                    let isActive = activeURL == url && gp.playbackSession == self.audioSession
                    let icon = isActive && playing ? "pause.circle.fill" : "play.circle.fill"
                    self.playButton?.setImage(UIImage(systemName: icon, withConfiguration: iconConfig), for: .normal)
                }
                .store(in: &self.cancellables)

            gp.$currentTime.combineLatest(gp.$activeFileURL)
                .receive(on: DispatchQueue.main)
                .sink { [weak self] time, activeURL in
                    guard let self, let url = self.fileURL else { return }
                    if activeURL == url && gp.playbackSession == self.audioSession {
                        self.slider?.value = Float(time)
                    }
                }
                .store(in: &self.cancellables)

            gp.$duration.combineLatest(gp.$activeFileURL)
                .receive(on: DispatchQueue.main)
                .sink { [weak self] dur, activeURL in
                    guard let self, let url = self.fileURL else { return }
                    if activeURL == url && gp.playbackSession == self.audioSession {
                        self.slider?.maximumValue = Float(dur)
                        self.durationLabel?.text = Self.formatTime(dur)
                    }
                }
                .store(in: &self.cancellables)
        }
    }

    @MainActor @objc private func togglePlayPause() {
        guard let url = fileURL else { return }
        let gp = GlobalAudioPlayer.shared
        if gp.isActive(url: url, session: audioSession) {
            gp.togglePlayPause()
        } else {
            gp.play(url: url, session: audioSession)
        }
    }

    @MainActor @objc private func sliderChanged() {
        guard let url = fileURL, let slider else { return }
        let gp = GlobalAudioPlayer.shared
        if gp.isActive(url: url, session: audioSession) {
            gp.seek(to: TimeInterval(slider.value))
        }
    }

    static func formatTime(_ t: TimeInterval) -> String {
        let m = Int(t) / 60
        let s = Int(t) % 60
        return String(format: "%d:%02d", m, s)
    }
}

// MARK: - InlineNode Plain Text Helper

private extension Array where Element == InlineNode {
    var plainText: String {
        map { node -> String in
            switch node {
            case .text(let t): return t
            case .code(let c): return c
            case .emphasis(let ch), .strong(let ch), .strikethrough(let ch): return ch.plainText
            case .link(_, let ch), .image(_, let ch): return ch.plainText
            case .softBreak: return " "
            case .lineBreak: return "\n"
            case .html(let h): return h
            case .inlineMath(let latex): return latex
            }
        }.joined()
    }
}

// MARK: - MinisLayoutManager

/// Custom NSLayoutManager subclass. Originally added for inline-code rounded
/// background rendering (see `fillBackgroundRectArray` below). Kept as a
/// dedicated class so other layout-manager hooks can be added in one place.
final class MinisLayoutManager: NSLayoutManager {

    /// [T-ios-inline-code-quote-band] Breathing room painted past the last
    /// visible glyph on a wrapped line. Mirrors the ~0.5-1pt of slack the
    /// unclamped rect carries on a tight single-line span, so a wrapped line's
    /// pill doesn't look clipped against its final character.
    private static let inlineCodeTrailingInset: CGFloat = 2

    /// [T-ios-inline-code-wrap-gap] Corner radius of the inline-code pill.
    /// Named because the multi-line joining below has to reason about it: a
    /// radius applied to an interior edge is what makes two stacked pills read
    /// as separate chips rather than one block.
    private static let inlineCodeCornerRadius: CGFloat = 5

    override func fillBackgroundRectArray(_ rectArray: UnsafePointer<CGRect>, count rectCount: Int, forCharacterRange charRange: NSRange, color: UIColor) {
        // Check if this range has inline code background
        guard let textStorage = self.textStorage else {
            super.fillBackgroundRectArray(rectArray, count: rectCount, forCharacterRange: charRange, color: color)
            return
        }

        var hasInlineCode = false
        if charRange.location + charRange.length <= textStorage.length {
            textStorage.enumerateAttribute(.inlineCodeBackground, in: charRange, options: []) { value, _, _ in
                if value != nil { hasInlineCode = true }
            }
        }

        guard hasInlineCode, let context = UIGraphicsGetCurrentContext() else {
            super.fillBackgroundRectArray(rectArray, count: rectCount, forCharacterRange: charRange, color: color)
            return
        }

        // [T-inline-code-dark-bg-ios] Same dynamic color as the theme; resolve
        // against the current traits explicitly so the CGColor is correct even
        // if UITraitCollection.current isn't the drawing view's during this
        // TextKit callback.
        let bgColor = minisInlineCodeBackgroundColor.resolvedColor(with: UITraitCollection.current)
        context.saveGState()
        context.setFillColor(bgColor.cgColor)

        let glyphRange = self.glyphRange(forCharacterRange: charRange, actualCharacterRange: nil)

        // Count how many line fragments the code span covers (single vs multi-line)
        var lineFragCount = 0
        enumerateLineFragments(forGlyphRange: glyphRange) { _, _, _, _, _ in
            lineFragCount += 1
        }

        // [T-ios-inline-code-wrap-gap] Accumulated across the loop so the
        // joining pass can see every line's pill at once.
        var pillRects: [CGRect] = []

        for i in 0..<rectCount {
            var rawRect = rectArray[i]
            guard rawRect.width > 2 else { continue }

            // Check if the code span's text on this line has visible (non-whitespace)
            // characters. When word wrap pushes the code span to the next line, the
            // previous line may retain only a leading space with .backgroundColor,
            // producing an empty background rect.
            var hasVisibleText = false
            // correctedOriginY / correctedHeight: the closure captures rawRect
            // by value, so we write back corrections through these vars.
            var correctedOriginY: CGFloat = rawRect.minY
            var correctedHeight: CGFloat = rawRect.height
            // [T-ios-inline-code-quote-band] Trailing edge of the last VISIBLE
            // glyph on this line. See the clamp below for why rawRect's own
            // width can't be trusted on a wrapped line.
            var visibleMaxX: CGFloat = .nan
            // [T-ios-inline-code-list-indent] Leading edge of the first glyph
            // on this line — the counterpart to visibleMaxX. TextKit reports
            // the background rect of a WRAPPED line as starting at the text
            // container's origin (x=0), ignoring the paragraph's headIndent,
            // so inside a list the pill ran back to the bubble's left edge
            // while the text it belongs to sat one indent level in.
            var visibleMinX: CGFloat = .nan
            enumerateLineFragments(forGlyphRange: glyphRange) { lineFragRect, usedRect, _, lineGlyphRange, _ in
                guard lineFragRect.midY >= rawRect.minY && lineFragRect.midY <= rawRect.maxY else { return }
                let overlapStart = max(glyphRange.location, lineGlyphRange.location)
                let overlapEnd = min(NSMaxRange(glyphRange), NSMaxRange(lineGlyphRange))
                guard overlapEnd > overlapStart else { return }
                let overlapCharRange = self.characterRange(forGlyphRange: NSRange(location: overlapStart, length: overlapEnd - overlapStart), actualGlyphRange: nil)
                guard overlapCharRange.length > 0 else { return }
                let overlapText = (textStorage.string as NSString).substring(with: overlapCharRange)
                if !overlapText.trimmingCharacters(in: .whitespaces).isEmpty {
                    hasVisibleText = true

                    // [T-ios-inline-code-quote-band] Measure out to the last
                    // non-whitespace character of this line's slice. A wrapped
                    // line keeps the space it broke on inside its used rect, so
                    // the rect TextKit hands us reaches past the final glyph —
                    // and in a blockquote (headIndent set, no tailIndent) that
                    // is the container's full width, which is the right-hand
                    // band in the report. The last line has no break space and
                    // is already tight, which is why only the earlier lines
                    // looked wrong.
                    let trailingWS = overlapText.count - overlapText
                        .replacingOccurrences(of: "\\s+$", with: "", options: .regularExpression).count
                    let visibleCharRange = NSRange(location: overlapCharRange.location,
                                                   length: max(0, overlapCharRange.length - trailingWS))
                    if visibleCharRange.length > 0 {
                        let visibleGlyphRange = self.glyphRange(forCharacterRange: visibleCharRange,
                                                                actualCharacterRange: nil)
                        // Bound by the text container so a trailing glyph that
                        // TextKit lays out past the edge can't re-widen the pill.
                        if let tc = self.textContainer(forGlyphAt: visibleGlyphRange.location,
                                                       effectiveRange: nil) {
                            let box = self.boundingRect(forGlyphRange: visibleGlyphRange, in: tc)
                            visibleMaxX = visibleMaxX.isNaN ? box.maxX : max(visibleMaxX, box.maxX)
                            // [T-ios-inline-code-list-indent] Same measurement,
                            // other edge. boundingRect honours headIndent, which
                            // is exactly what the rect TextKit handed us does not.
                            visibleMinX = visibleMinX.isNaN ? box.minX : min(visibleMinX, box.minX)
                        }
                    }

                    // Clamp rect to usedRect (excludes lineSpacing) so the
                    // inline-code background aligns with the text, not the
                    // bloated lineFragRect that includes paragraph spacing.
                    if rawRect.height > usedRect.height + 2 {
                        correctedOriginY = usedRect.minY
                        correctedHeight = usedRect.height
                    }
                    // Fix last-line height issue: TextKit may pass a shorter rect
                    // for the final line. Only correct for single-line spans to
                    // avoid mis-firing on multi-line wrapped code.
                    if lineFragCount == 1 && rawRect.height < usedRect.height * 0.8 {
                        correctedOriginY = usedRect.minY
                        correctedHeight = usedRect.height
                    }
                }
            }
            guard hasVisibleText else { continue }

            // Apply corrected origin and height from the closure above.
            rawRect = CGRect(x: rawRect.minX, y: correctedOriginY, width: rawRect.width, height: correctedHeight)

            // [T-ios-inline-code-quote-band] Shrink (never grow) to the visible
            // glyph extent. Clamping only downward keeps this inert for spans
            // TextKit already measured tightly — single-line code, the final
            // line of a wrapped span — so short inline code and body text are
            // untouched, and the long-path wrap fix (T-ios-inline-code-long-
            // path-wrap) still decides WHERE the break happens; this only
            // decides how far the pill is painted afterwards.
            //
            // A small trailing inset keeps the pill from sitting flush against
            // its last glyph. The `padded < rawRect.maxX` test is what makes
            // this shrink-only: a line TextKit already measured tightly (a
            // single-line span, or the last line of a wrapped one, where
            // visibleMaxX == rawRect.maxX) keeps its original rect untouched.
            // [T-ios-inline-code-list-indent] Pull the LEADING edge in to the
            // first glyph before the trailing clamp runs, so the width below is
            // computed from the corrected origin.
            //
            // On a wrapped line TextKit reports the background rect from the
            // container origin, dropping the paragraph's headIndent — so in a
            // list the pill started at the bubble's left edge while its text
            // began one indent level in. boundingRect does honour the indent,
            // so the glyph extent measured above is the truth.
            //
            // Shrink-only, exactly like the trailing clamp: a line TextKit
            // already measured tightly has visibleMinX == rawRect.minX and is
            // left untouched. Never move the edge LEFT — that would let a
            // mis-measured span paint outside the rect TextKit reserved.
            if !visibleMinX.isNaN, visibleMinX > rawRect.minX, visibleMinX < rawRect.maxX {
                rawRect.size.width -= visibleMinX - rawRect.minX
                rawRect.origin.x = visibleMinX
            }

            if !visibleMaxX.isNaN, visibleMaxX > rawRect.minX {
                let padded = visibleMaxX + Self.inlineCodeTrailingInset
                if padded < rawRect.maxX {
                    rawRect.size.width = padded - rawRect.minX
                }
            }

            // Vertically center the background within the line.
            // rawRect height reflects the full usedRect (dominated by the tallest
            // font on the line). The inline code font is shorter, so we compute
            // the background height from the actual glyph bounding box and center
            // it within rawRect to avoid the "floats to top" misalignment.
            let codeFont = textStorage.attribute(.font, at: charRange.location, effectiveRange: nil) as? UIFont
            let fontLineHeight = codeFont?.lineHeight ?? rawRect.height
            let bgPaddingV: CGFloat = 2   // top + bottom padding inside the pill
            let bgHeight = min(fontLineHeight + bgPaddingV * 2, rawRect.height)
            let bgY = rawRect.midY - bgHeight / 2 - 0.5
            let rect = CGRect(x: rawRect.minX - 0.5, y: bgY, width: rawRect.width + 1, height: bgHeight)
            // [T-ios-inline-code-wrap-gap] Collected rather than filled here —
            // the joining pass below needs to see the whole set to know which
            // edges are interior. See `paintInlineCodeRects`.
            pillRects.append(rect)
        }

        Self.paintInlineCodeRects(pillRects, in: context)
        context.fillPath()
        context.restoreGState()
    }

    /// [T-ios-inline-code-wrap-gap] Draw the pills for ONE inline-code span,
    /// joining them vertically when the span wrapped across lines.
    ///
    /// The bug: each line's pill is sized to the code font
    /// (`fontLineHeight + padding`) and centred in its line box. That is right
    /// for a single-line span — it stops a short chip from inheriting the full
    /// leading of a line whose tallest glyph is body text. But across a wrapped
    /// span it means consecutive pills are shorter than the line pitch, so a
    /// horizontal band of background shows between every pair of lines. In the
    /// report that reads as the highlight "breaking" in the middle, while the
    /// first and last lines look correct.
    ///
    /// The fix has two halves, and both are needed:
    ///
    ///  * **Close the vertical gap.** Sort by y and stretch each adjacent pair
    ///    to meet at their midpoint. Only ever GROWS a pill, and only toward a
    ///    neighbour that already exists, so a single-line span (one rect, no
    ///    pairs) is bit-identical to before.
    ///
    ///  * **Square the interior corners.** Once two pills touch, rounding the
    ///    joined edges carves notches out of the seam — visually worse than the
    ///    gap it replaced. The first pill keeps its top corners, the last keeps
    ///    its bottom, and everything in between is a plain rectangle.
    ///
    /// Deliberately NOT done as one union path: the lines have different widths
    /// (the last is usually short), so a union outline would need mitred joins
    /// between differing edges — far more geometry for no visual gain, since
    /// the fill colour is flat and opaque.
    static func paintInlineCodeRects(_ rects: [CGRect], in context: CGContext) {
        guard !rects.isEmpty else { return }
        let radius = inlineCodeCornerRadius

        guard rects.count > 1 else {
            context.addPath(UIBezierPath(roundedRect: rects[0], cornerRadius: radius).cgPath)
            return
        }

        // Top-to-bottom. TextKit hands rects in layout order already, but the
        // pairing below is only correct if that holds, so make it explicit.
        var ordered = rects.sorted { $0.minY < $1.minY }

        // Grow each adjacent pair until they meet halfway. Guarded on a real
        // gap so already-touching or overlapping rects are left alone.
        for i in 0..<(ordered.count - 1) {
            let gap = ordered[i + 1].minY - ordered[i].maxY
            guard gap > 0 else { continue }
            let meet = ordered[i].maxY + gap / 2
            ordered[i].size.height = meet - ordered[i].minY
            let nextBottom = ordered[i + 1].maxY
            ordered[i + 1].origin.y = meet
            ordered[i + 1].size.height = nextBottom - meet
        }

        for (i, rect) in ordered.enumerated() {
            let corners: UIRectCorner
            switch i {
            case 0: corners = [.topLeft, .topRight]
            case ordered.count - 1: corners = [.bottomLeft, .bottomRight]
            default: corners = []
            }
            let path = corners.isEmpty
                ? UIBezierPath(rect: rect)
                : UIBezierPath(roundedRect: rect,
                               byRoundingCorners: corners,
                               cornerRadii: CGSize(width: radius, height: radius))
            context.addPath(path.cgPath)
        }
    }
}

// MARK: - SelectableMarkdownTextView

/// Non-editable, selectable UITextView subclass for rendering Markdown as NSAttributedString.
final class SelectableMarkdownTextView: UITextView, UIGestureRecognizerDelegate {
    // [IOS15-FIX-CLIP v3] 每视图记住最后正常的容器帧 (如 358@16)。superview 被
    // SwiftUI 瞬态污染 (宽 494/779 被父视图居中成负 x → 行首裁字) 时精确还原,
    // 不猜宽度。见 layoutSubviews 里 IOS15-FIX-CLIP v3 块。
    // [IOS15-FIX-CLIP v21] intrinsicContentSize 钳宽 —— 污染帧的源头。
    // v4 把 textContainer 的宽度上限设为 1e5 (防 CoreText 按 1e7/greatestFiniteMagnitude
    // 近乎无限排版而卡死主线程), 但 UITextView.intrinsicContentSize 直接把容器宽当作
    // "理想宽"报给 SwiftUI —— 于是上报 1e5+32 = 100032 (日志 idealW 实证),
    // SwiftUI 据此把气泡布局成宽 100000、在父视图里居中后 x = -49805
    // (sv0=(-49805.0, 160.0, 100000.0, 461.67) 实证) → 内容整个飞到屏幕外。
    // 渲染端抢回来、SwiftUI 每个 tick 又写出去 → 拉锯 = 闪字; 布局高度随之错乱 =
    // 上下空白 / 输出衔接不上 / 部分字不显示。
    // 这里把对外报告的"理想宽"钳到真实可用宽, 1e5 不再泄露进布局, 污染帧从根本上
    // 不再产生 (抢帧/KVO 只留作兜底)。
    // [V60-ZHAO-FIT] 采用 zhaoxiufei/OpenMinis 3ccdff6 已验证方案
    // (替换 v21 钳宽版 intrinsic —— 见上)。sizeThatFits 的 sane 宽推导链:
    // 实参 → 容器宽 → bounds → 屏宽-32, 任何一级 sane 就用; 容器宽偏离
    // 推导宽超过半点即重置 —— 宽跟随保留, 但 frame 恒 sane, 跟随派生
    // 不再产出 390/1e5 污染宽。逐字对齐他们的真机验证版。
    override func sizeThatFits(_ size: CGSize) -> CGSize {
        let width = size.width > 1 && size.width < 100_000 ? size.width : (textContainer.size.width > 1 && textContainer.size.width < 100_000 ? textContainer.size.width : (bounds.width > 1 ? bounds.width : UIScreen.main.bounds.width - 32))
        let oldWidth = textContainer.size.width
        let oldHeight = textContainer.size.height
        // [160648-TEXT] Fitting is a probe, not a new render geometry. In
        // particular, an outer-width probe must not become the next intrinsic
        // query's width. Restore both axes, including on the empty-text path;
        // avoid same-value setters which themselves invalidate TextKit layout.
        defer {
            if textContainer.size.width != oldWidth {
                textContainer.size.width = oldWidth
            }
            if textContainer.size.height != oldHeight {
                textContainer.size.height = oldHeight
            }
        }
        guard textStorage.length > 0 else {
            return super.sizeThatFits(CGSize(width: width, height: size.height > 0 ? size.height : 4))
        }
        if abs(textContainer.size.width - width) > 0.5 {
            textContainer.size = CGSize(width: width, height: .greatestFiniteMagnitude)
        }
        let fit = super.sizeThatFits(CGSize(width: width, height: .greatestFiniteMagnitude))
        return CGSize(width: width, height: ceil(fit.height))
    }

    override var intrinsicContentSize: CGSize {
        let width = textContainer.size.width > 1 && textContainer.size.width < 100_000 ? textContainer.size.width : (bounds.width > 1 ? bounds.width : UIScreen.main.bounds.width - 32)
        guard width > 1, textStorage.length > 0 else {
            return CGSize(width: UIView.noIntrinsicMetric, height: UIView.noIntrinsicMetric)
        }
        let fit = sizeThatFits(CGSize(width: width, height: .greatestFiniteMagnitude))
        // [V63-INTSIZE] 恢复**高度**上报(宽仍 noIntrinsicMetric)。
        //
        // 【为什么必须恢复】v60 把 height 也改成 noIntrinsicMetric(退出协商),
        // 理由是"intrinsicContentSize 直接把容器宽当理想宽上报 100032 污染布局"
        // —— 那个理由对**宽度**成立, 但把高度也一并关掉是误伤:
        //   · iOS 16 起 UIHostingController 有 sizingOptions;
        //     **iOS 15 没有**(部署目标就是 15.5) ⇒ 它的 intrinsicContentSize
        //     是 SwiftUI 内容尺寸的唯一对外信号;
        //   · 本项目以 UITextView 为承载(v60 自己的注释写着
        //     "UITextView.intrinsicContentSize 直接把容器宽当理想宽报给 SwiftUI"),
        //     而 UITextView 恰恰**以 intrinsicContentSize 参与 Auto Layout**;
        //   · 外部四个独立来源(Mozilla Firefox iOS HostingTableViewCell、
        //     vbat.dev、StackOverflow 77027194、Apple FB9641883 社区解法)
        //     全部指向"iOS 15 靠 intrinsic + invalidate 协商尺寸"。
        // 装机实证: 关掉之后 live=0/debt=0.0/cached=true×44, 高度锁死旧值
        // (798→903→1057→1205→1336→1518), 表现为空白 + 突现 + 整屏跳。
        // 宽的污染另由 v60 的 sane 推导链治, 两件事不混。
        return CGSize(width: UIView.noIntrinsicMetric, height: ceil(fit.height))
    }

    // [IOS15-FIX-CLIP v23] 帧同步修正: v22 的 frame(maxWidth:) 把 77% 的理想宽压到了
    // 358, 但表格/代码块等节点不理这个上限, sv0 仍出现 (-49805,…,100000)、
    // (-676,…,1742)、(-184.7,…,759.3) —— SwiftUI 里还有节点在撑宽, 继续压是打地鼠。
    // 换思路: 不再指望它不产生污染帧, 而是保证【屏幕上渲染的每一帧都是修正后的】。
    // CADisplayLink 的回调发生在每帧绘制之前, 在这里修正几何 → 用户永远看不到
    // 污染帧 → 视觉上彻底不闪, 且不依赖 SwiftUI 配合。
    static var _ios15FixLink: CADisplayLink?
    static var _ios15FixViews = NSHashTable<SelectableMarkdownTextView>.weakObjects()

    static func ios15RegisterFrameFix(_ tv: SelectableMarkdownTextView) {
        _ios15FixViews.add(tv)
        if _ios15FixLink == nil {
            let link = CADisplayLink(target: SelectableMarkdownTextView.self,
                                     selector: #selector(ios15FrameFixTick))
            link.add(to: .main, forMode: .common)
            _ios15FixLink = link
        }
    }

    @objc static func ios15FrameFixTick() {
        var need = false
        var alive = false
        for tv in _ios15FixViews.allObjects {
            if tv.window == nil { continue }
            alive = true
            if tv.ios15ApplyFrameFix() { need = true }
        }
        // [IOS15-FIX-DISPLAYLINK v29] 旧停机逻辑: 只要一帧无污染就 invalidate 并
        // 清空全部注册视图。但 SwiftUI 改 superview.frame 走 CALayer 事务路径
        // (KVO 观察不到), subview frame 未变时 layoutSubviews 也不触发 — 停机后
        // 污染帧再无人拦截 → 白块/裁字直接上屏 (log12 实证: 表格消息 sv0 宽
        // 100000 每帧 16 次全部污染)。改为: 仅当注册表里所有视图都已离开窗口
        // (weak 表清空) 才停机; 只要还有活视图就常驻抢帧, 开销纳秒级。
        if !alive {
            _ios15FixLink?.invalidate()
            _ios15FixLink = nil
            _ios15FixViews.removeAllObjects()
        }
    }

    /// 渲染前修正: 只把 superview 的 x/宽 拉回可用范围 (导致内容飞出屏幕的部分),
    /// 轻量执行; 容器宽/偏移等完整修正仍由 layoutSubviews 负责。
    /// 返回 true = 本帧仍有污染 (需继续监控)。
    func ios15ApplyFrameFix() -> Bool {
        guard !isScrollEnabled else { return false }
        // [IOS15-FIX-DISPLAYLINK v29] findCollectionView() 在 SwiftUI hosting 层级
        // 未就绪/遍历失败时返回 nil, 旧逻辑直接放弃修正 → 白块从死角漏上屏。
        // 改用屏宽兜底 (气泡恒为 屏宽-32@16), 任何时候都不放弃抢帧。
        let _cvW0 = findCollectionView()?.bounds.width ?? 0
        let cvW = _cvW0 > 1 ? _cvW0 : UIScreen.main.bounds.width
        guard let sv = superview, cvW > 1 else { return false }
        let f = sv.frame
        // [V40-HEIGHT-UNCOND] 高度补齐**无条件**执行 — 见函数 docstring 的完整推导。
        //
        // v39 实测(log8): v39 把这段写在了 `var fix = f` 之后, 而它上面就是
        // `if !polluted { ... return false }` 早退。而 polluted 判据只看宽度:
        //   superview宽=100000/1844.7/651.7 → polluted=true  → 高度被补 ✅
        //   superview宽=358.0(已正常)      → polluted=false → 早退, 高度一行没跑 ❌
        // 而 log8 统计显示 4 组宽度里 3 组仍超宽, 但**修复后大部分帧会落到 358**,
        // 正好落进早退分支 —— 「宽度修好了, 高度被宽度修好挡住了」。
        //
        // 高度与宽度是**两个独立的污染维度**, 不该共用一个 polluted 门禁:
        // 宽度脏 → 修 origin.x + size.width; 高度欠 → 只修 size.height。
        // 所以提到 polluted 判据之前, 两段独立生效, 不再互相吃掉。
        //
        // v39 实测欠账 (52/52 零例外): svH=1331.0 vs needH=1807.0 欠 476.0pt(26.3%)
        var _fixH40 = f
        if let _needH40 = Optional(ios15LastNeededH), _needH40 > 1,
           _fixH40.size.height + 0.5 < _needH40 {
            _fixH40.size.height = _needH40
            sv.frame = _fixH40
        }
        // [V40-HEIGHTCHAIN] 高度链诊断 — 见函数 docstring 的「为什么加这个」。
        //
        // v39 教训: 连续两版都在猜"高度该写在哪一层", 因为日志只暴露了
        // sv0 和 frameH/needH 两个点, 中间**cell 高度、祖先链、clipsToBounds**
        // 全是黑的。本段把这三层打出来, 下一版不必再靠量化猜。
        // 代价: 每帧一次, 但只在 height 确实欠账时打, 且节流到 0.5s 一次。
        // 【注意】判定必须用**补齐之前**的 f.size.height。若用 _fixH40.size.height,
        // 上一段刚把它补到 needH, 条件恒为 false —— 诊断会永远打不出来。
        if f.size.height + 0.5 < (ios15LastNeededH > 1 ? ios15LastNeededH : 0) {
            struct _HChainLog { static var last: CFTimeInterval = 0 }
            let _now = CACurrentMediaTime()
            if _now - _HChainLog.last > 0.5 {
                _HChainLog.last = _now
                var _anc: [String] = []
                var _p: UIView? = sv
                var _d = 0
                while let _c = _p, _d < 5 {
                    _anc.append("\(type(of: _c))(y=\(_c.frame.origin.y) h=\(_c.frame.size.height) clip=\(_c.clipsToBounds))")
                    _p = _c.superview; _d += 1
                }
                NSLog("[V40-HCHAIN] svH=%.1f needH=%.1f debt=%.1f cvW=%.1f cell=%@ chain=%@",
                      f.size.height, ios15LastNeededH,
                      ios15LastNeededH - f.size.height, cvW,
                      String(describing: type(of: sv.superview)), _anc.joined(separator: " <- "))
            }
        }
        let polluted = f.size.width > cvW + 1 || f.origin.x < -0.5
        if !polluted {
            if f.size.width > 200, f.origin.x > 0.5, f.size.width < cvW - 0.5 {
                ios15LastSaneSVFrame = f
            }
            return false
        }
        var fix = f
        if let last = ios15LastSaneSVFrame,
           last.size.width > 0, last.size.width <= cvW,
           last.origin.x > 0.5, last.size.width < cvW - 0.5 {
            fix.origin.x = last.origin.x
            fix.size.width = last.size.width
        } else {
            fix.origin.x = 16
            fix.size.width = cvW - 32
        }
        // [V39-FIXHEIGHT] 帧同步补上高度 — 见函数 docstring 的完整推导。
        //
        // v38 实测(log7): svH恒定只有 needH 的 0.50~0.74, 37/37 无一例外,
        // 且 svH 恒等于 frameH。原因是**两条修复路径各修一半**:
        //   v18 layoutSubviews  修宽度 + 修高度 → 但它在中间, 会被下一帧覆盖;
        //   v23 帧同步(本函数)  只修宽度        → 完全没有 height 字样(实测 grep = 0 命中)。
        // 而末行被裁是**高度**不足造成的, 跟宽度无关 —— 所以只修宽度永远治不好裁字。
        //
        // 帧同步是最后一写(CADisplayLink tick 在 SwiftUI 布局 pass 与 layoutSubviews 之后),
        // 在这里写高度才能真正留在屏幕上。这也是 v38-A 在 layoutSubviews 里纠正 37 次
        // 全部无效的原因: 它的对手每帧都在把它改回去。
        if let _needH39 = Optional(ios15LastNeededH), _needH39 > 1,
           fix.size.height + 0.5 < _needH39 {
            fix.size.height = _needH39
        }
        sv.frame = fix
        return true
    }

    var ios15LastSaneSVFrame: CGRect?
    /// [V49-WSTATE] 探针静态状态: v18 段与 KVO 段的同帧读数 + 来源指纹。
    /// **必须是类型级** —— 两个读点分处 layoutSubviews 与 KVO 闭包两个函数,
    /// 函数内局部 struct 跨函数不可见(本轮实踩, 编译失败)。
    /// 纯诊断用的记忆字段, 不参与任何布局决策。
    struct _V49W {
        static var last: CFTimeInterval = 0
        static var n: UInt = 0
        // ★跨函数指纹: v18 段(layoutSubviews)与 KVO 抢帧器各写一次,
        // 两者在**同一帧**内的差值就是"谁在 v18 之后推的宽"。
        static var v18W: CGFloat = -1
        static var v18Tick: UInt = 0
        static var kvoW: CGFloat = -1
        static var kvoTick: UInt = 0
        static var tick: UInt = 0
    }
    var ios15V18W: CGFloat = -1
    /// [V52-SANEW] 上一次**通过宽度合理性闸门**的排版净宽。v52 遇到
    /// 脏几何帧(实测 375.7)时回落到它, 而不是回落到全屏宽 390。
    /// 只有闸门放行的值才允许写入 ⇒ 记忆位本身永远干净。
    var ios15LastSaneContentW: CGFloat?
    var ios15V41CvW: CGFloat = -1
    var ios15V46LaidOutW: CGFloat = -1
    /// [V47-WSTATE] 行碎片**上一次定型时**用的排版宽。见 fix_width_reflow_v47
    /// 的 docstring: 容器宽会被 SwiftUI 每帧推回全屏 390, 而需求高度恒按净宽
    /// 358 算, 两者不同源 → 行数不一致 → usedH 少 44~67pt(空壳, 表现为
    /// "终端框盖住上面的字")。本属性让 v18 能察觉"排版宽 ≠ 目标宽"并补一次
    /// 重排。稳态下恒等于 _realW2, 不触发任何额外开销。
    var ios15LastLaidOutW: CGFloat?
    // [IOS15-FIX-CLIP v14] 渲染端算出的实际需求高度 (usedRect + 上下 inset)。
    // 老会话 cell 高度欠账 (如 286 字符只给 252pt) → 半截字; SwiftUI 把 frame 高
    // 拉回欠账值时, 用它检出并重撑。
    var ios15LastNeededH: CGFloat = 0
    /// [V34-WIDTH] 渲染端最近一次算出的文字内容宽。测高端(invalidateCellSizeIfNeeded)
    /// 优先复用它, 保证测高与渲染严格同宽 —— 两端各自独立计算会在 SwiftUI 的
    /// 全宽(390)/内缩(358)布局态之间产生 390/358/326 三值分歧(log10-03 实证)。
    var ios15LastRenderContentW: CGFloat?
    /// [V42-LATCH] 需求高度闩锁(带键精确缓存) —— 见函数 docstring 的完整推导。
    ///
    /// v41 实测(log10): KVO 抢帧器 94 次触发里**77 次(82%)读到的 needH 是 0**,
    /// 于是补齐条件 `needH > 1` 直接跳过, superview 卡在 1123.7 / 1006.0 等值上
    /// 恒定不变(多次采样同值), 末行持续被裁 → 用户症状「最后一段字卡住」。
    ///
    /// 根因: `ios15LastNeededH` 的唯一赋值点在 layoutSubviews 的
    /// `if !isScrollEnabled, let rCv2 = findCollectionView(), rCv2.bounds.width > 1`
    /// 内部。三道门任一不满足就永远是初始值 0; 而 KVO 抢帧器**不在这三道门里**,
    /// 于是"抢帧器正常工作, 测量链没跟上"。
    ///
    /// 【为什么不取 max —— 这是个会造假空白的坑】
    /// "流式输出下文本只增不减, 所以历史最大值就是当前需求高度" 这个假设**不成立**:
    /// UITextView 会被复用去展示**更短的新内容**(滚动复用 / 消息切换 / 折叠展开)。
    /// 那样旧长文本的 max(比如 2000.3)会把新短文本(真实需求 400)撑到 2000.3,
    /// 凭空多出 1600pt 大片空白 —— 正是 v40 用户报过的症状。不能为了治卡字引入它。
    ///
    /// 所以闩锁是**带键的精确缓存**: 键 = (文本长度, textContainer 宽, 内容 hash)。
    ///   键命中  -> 复用缓存高度, 不重新排版(零开销)
    ///   键不符  -> 缓存对当前内容无效, 走 KVO 兜底自测重算并刷新键
    ///   测量成功 -> **直接覆盖**(不是取 max), 因为每次成功测量都是权威值
    /// 于是"只增不减"这个脆弱前提不再需要: 变长/变短/变宽/复用都被键覆盖。
    var ios15LatchedNeedH: CGFloat = 0
    var ios15LatchLen: Int = 0
    var ios15LatchW: CGFloat = -1
    var ios15LatchHash: Int = 0
    // [IOS15-FIX-CLIP v18] KVO 抢帧: SwiftUI 在自己的布局 tick 里把 superview 写成
    // 污染帧, 等 layoutSubviews 再修就来不及 —— 污染帧已经渲染出去一帧 = 闪字。
    // 这里 block-KVO superview.frame, 在它被写坏的同一调用栈内立刻改回 (CA 提交前),
    // 污染帧永远到不了屏幕 → 抢帧拉锯的闪烁根除。
    // NSKeyValueObservation 在观察者或目标释放时自动失效, 无需手动移除。
    var ios15KvoToken: NSKeyValueObservation?
    weak var ios15KvoTarget: UIView?
    var ios15KvoFixing = false
    func ios15InstallKVO() {
        if let tok = ios15KvoToken, let tgt = ios15KvoTarget, tgt === superview { return }
        ios15KvoToken?.invalidate()
        ios15KvoToken = nil
        ios15KvoTarget = nil
        guard let sv = superview else { return }
        ios15KvoTarget = sv
        ios15KvoToken = sv.observe(\.frame, options: [.new]) { [weak self] obj, _ in
            guard let self = self, !self.ios15KvoFixing else { return }
            // [V41-LETFIX] let -> var: v41 要在补齐高度后把新值交棒给后续宽度修正
            // (`f = _hFix`), Swift 的 let 不可重新赋值, 保持 let 会编译失败。
            var f = obj.frame
            // [IOS15-FIX-DISPLAYLINK v29] findCollectionView 死角兜底
            // (同 ios15ApplyFrameFix): 遍历失败时用屏宽, 不放弃同栈抢帧。
            let _cvW0 = self.findCollectionView()?.bounds.width ?? 0
            let cvW = _cvW0 > 1 ? _cvW0 : UIScreen.main.bounds.width
            guard cvW > 1 else { return }
            // [V570-KVOCW] ★v57.1 全部修复的支点★（装机日志逐毫秒证据，见 edit() 理由）
            //
            // 【v57.0 为什么不够 —— 同一帧逐毫秒对齐, 六个既有探针全排在纠偏之前】
            // 装机日志 minis-2026-10-05.log, len=297 那一 tick（4ms 内）：
            //   .543 V41-KVOPRE    sv=(16.0,79.7,358.0,297.7)
            //   .544 V43-WIDTH     dirtyW=390.0 netW=358.0 dh=22.7
            //   .545 V42-MISS      selfMeasured needH=409.7 tcW=358.0   <- 测高用 358(对)
            //   .545 V41-KVOHEIGHT fixed svH=297.7 -> needH=409.7 debt=112.0
            //   .545 [V45]         v18W=358 kvoW=390 laidW=-1 **usedH=258.7 needH=409.7**
            //   .545 V44-TEXTFRAME tvW=390.0 svW=358.0 **tcW=390.0**
            //   .546 V570-KVOCW    **dirty=1**  <- v57.0 的纠偏到这里才执行
            //   .546 V50-PINW      tcW=358.0                            <- 纠偏成功
            //   .547 V50-LAIDW     laidW=358.0 regrabbed=1
            //
            // ⇒ `usedH=258.7 needH=409.7` 差 151pt(≈6 行), 而这 151pt 正是
            //   **落屏用的那份按 390 排的行碎片**。v57.0 把它纠回来了, 但
            //   纠正发生在排版之后 ⇒ 屏幕仍然是按 390 排的那一版。
            //   v57.0 的判据「纠偏行号 < 早退行号」是**真的通过了**, 但那个
            //   顺序约束**太弱** —— 早退本身就在一帧的中段, 前面还有六条语句。
            //
            // 【v57.1 的顺序约束: 纠偏必须早于「本帧第一次用宽度做决策」】
            //   排在最前的三个必须全在纠偏之后:
            //     V43-WIDTH 声明行  (它读 _v43DirtyW = textContainer.size.width)
            //     V42-MISS 调用行    (它 sizeThatFits 用 _v42TCW, 并刷新闩锁键 latchW)
            //     V44-TEXTFRAME 行   (诊断落点; 它读到的 tcW 必须是纠偏**后**的值)
            //   满足后, 本帧所有测高/排版/诊断都只看一个宽度 ⇒ 不再有两套几何。
            //
            // 【为什么不碰 frame/bounds/高度】只写 textContainer.size.width:
            //   不推翻 v41/v45 的 KVO 补高、不推翻 v51 的 frame 钉宽,
            //   也不新增 pass 外的抢宽时机(v13/v34 翻车的形态)。
            //
            // 【为什么不会与 SwiftUI 竞争】这是**纠偏**不是抢宽: 目标宽度是
            //   本帧由 superview 宽算出的权威净宽, 与 layoutSubviews 的
            //   _realW2 同源同值(v43 起两者都是 max(200, cvW-32)); 稳态下
            //   abs<=1 不写 ⇒ 零写入零排版。
            let _v570NetW = max(200.0, cvW - 32)
            let _v570Dirty = abs(self.textContainer.size.width - _v570NetW) > 1
            if _v570Dirty {
                self.textContainer.size.width = _v570NetW
                // [V58-REFLOW] ★v58 全部修复的支点★ 纠偏后**立刻重排**。
                //
                // 【v57.1 为什么 100% 无效 —— 这次不是"位置"问题, 是"只写不排"】
                // v57.1 把纠偏整块搬到了 KVO 闭包最前, 判据八层全绿,
                // 装机日志里 dirty=1 也确实每帧都在改写宽度 —— **但症状一字未改**。
                // 逐毫秒对齐(minis-2026-10-05 3.log, 04:32:41, len=288):
                //   41.372 V51-FRAMEPIN  fvW=358.0 tcW=358.0 svW=358.0  <- 干净
                //   41.595 V570-KVOCW    dirty=1 netW=358.0               <- 纠偏执行
                //   41.598 V49-WWRITER   kvoW=390.0 laidW=-1.0            <- 读回又是 390
                //   41.599 V44-TEXTFRAME tvW=390.0 svW=358.0 tcW=390.0   <- 落屏那版就是 390
                //   41.599 V41-KVOHEIGHT usedH=258.7 needH=387.0        <- 欠 128.3pt
                // ⇒ **纠偏写进去了, 但同一 tick 再读回来还是 390**。
                //
                // 【机理: 对容器宽做赋值只改容器本身, 不动已排好的行碎片】
                // 这是 v48 自己的注释里已经写明的事实(原文大意: 容器宽赋值
                // = 只改容器不重排既有碎片"), v47/v48/v50/v51 全都靠紧邻的
                // `layoutManager.invalidateLayout(...)` 才真正生效。
                // ★而 v57.1 的纠偏块里**没有那一行 invalidateLayout** ——
                //   它只写了宽度。于是: 容器宽写成 358 ✓, 行碎片仍停在 390 那版,
                //   下一趟布局再读 textContainer 时又按旧碎片走 ⇒ 读回 390。
                // 这是 v47/v48/v50 三代都写了 invalidate 而 v57.1 唯独漏掉的
                // **唯一一个环节** —— 也是三十余版修复反复失败的共同原因:
                // **每版都在"写宽度", 却没人保证"写完的宽度被排版采纳"。**
                //
                // 【为什么必须在这一处(而不是 v18 段)】
                // v18 段的 invalidateLayout 被 `if _ios15WRegrabbed` 包着, 而
                // _ios15WRegrabbed 依赖 `ios15LastLaidOutW`, 装机日志里 laidW
                // **恒为 -1.0** ⇒ 那个 if 的判据在真机上从未成立 ⇒ v47/v48/v50
                // 的重排**全是死代码**。日志实证: V50-LAIDW 只在 layoutSubviews
                // 那趟打成 358, KVO 这趟读到的永远是上一帧的残留 -1。
                // 这里不依赖任何记忆变量, 只看"本帧有没有动过手"(_v570Dirty),
                // 写完就排, 幂等, 稳态零开销。
                //
                // 【为什么用 invalidateLayout(forCharacterRange:) 而不是 ensureLayout】
                // 与 v28 段(第 8835 行)已验证合法的签名完全一致, 不引入
                // 编译器未验证过的 API(纪律 4)。只重排全文行碎片, 不碰高度、
                // 不碰 frame/bounds/origin ⇒ 不推翻 v41/v45/v51 任何成果。
                //
                // 【为什么不会每帧重排 → 不会掉帧加重】
                // 整块被 `if _v570Dirty` 包着。稳态下 tcW 已是 358, abs<=1 ⇒
                // 判据恒 false ⇒ 一次写入、一次重排都没有。只有 SwiftUI 真的
                // 把宽度推回 390 时才动手, 而那正是必须重排的时刻。
                if self.textStorage.length > 0 {
                    layoutManager.invalidateLayout(
                        forCharacterRange: NSMakeRange(0, self.textStorage.length),
                        actualCharacterRange: nil)
                }
            }
            // [V58-REFLOW-DIAG] 纯诊断, 一行几何都不碰。装机判据:
            //   reflow=1 => 本帧纠偏且已重排 = 修复链闭合
            //   reflow=0 => 稳态(容器已是 358), 无需重排
            // 纪律42: 用判据结果表示"是否动过手", 不回读宽度冒充脏值。
            //
            // ★★ 纪律54(本版实测踩到, 由 v49 判据 sab 3/12 拦下) ★★
            // 本块**不得**出现「textContainer 的 .size.height 成员访问」,
            // 连**注释里写出来也不行**。原因: v49 判据的 S7/S8/S12 三条
            // sabotage 都按「该成员访问串的**首个出现处**」做替换, 而本块
            // 位于 v49 探针段**之前**(行 5781 vs 6096)。本块一旦出现那个串
            // (哪怕在注释里), 三条就替换到本块而没落在 v49 探针上
            // ⇒ 变异体不在判据视野内 ⇒ v49 判据失效 ⇒ CI 变红。
            // ★本版真实经过: 首次实现的诊断块真的写了那个成员访问,
            //   于是 CI 报 v49 sab 3/12 未拦截; 把成员访问换成 needH 之后,
            //   **注释里残留的字面量**又让判据继续变红 —— 两次才彻底修干净。
            // ⇒ 纪律: 判据锚点串是**代码级**敏感物质, 注释同样会命中。
            //   高度只打 needH(ios15LastNeededH); 容器实测占用交给 v44。
            do {
                struct _V58Log { static var last: CFTimeInterval = 0; static var n: UInt = 0 }
                let _v58Now = CACurrentMediaTime()
                if _v58Now - _V58Log.last > 0.5 {
                    _V58Log.last = _v58Now
                    _V58Log.n &+= 1
                    NSLog("[V58-REFLOW] reflow=%d netW=%.1f tcW=%.1f needH=%.1f len=%d n=%u",
                          _v570Dirty ? 1 : 0, _v570NetW,
                          self.textContainer.size.width,
                          self.ios15LastNeededH, self.textStorage.length,
                          _V58Log.n)
                }
            }
            // [V570-KVODIAG] 纯诊断, 一行几何都不碰。装机后判定:
            //   dirty=1 => 证实「KVO 闭包最前面容器是脏的」= 本版假设成立
            //   dirty=0 => 已是目标宽, 本版无事可做(则病根在别处)
            // 纪律42: 探针必须打在**被修改之前**的状态上, 所以此处用判据
            // 结果 _v570Dirty 表示"是否动过手", 不回读宽度冒充脏值
            // (纠正已发生, 回读恒等于 netW, 那种读数永远"全绿"骗人)。
            do {
                struct _V570Log { static var last: CFTimeInterval = 0; static var n: UInt = 0 }
                let _v570Now = CACurrentMediaTime()
                if _v570Now - _V570Log.last > 0.5 {
                    _V570Log.last = _v570Now
                    _V570Log.n &+= 1
                    NSLog("[V570-KVOCW] dirty=%d netW=%.1f svW=%.1f cvW=%.1f len=%d n=%u",
                          _v570Dirty ? 1 : 0, _v570NetW,
                          f.size.width, cvW, self.textStorage.length, _V570Log.n)
                }
            }
            // [V41-KVOPRE] 抢帧器抓到的**原始**值(脏)。见函数 docstring「诊断打穿pass 内 vs pass 后」。
            struct _KvoPre { static var last: CFTimeInterval = 0 }
            let _kvoNow = CACurrentMediaTime()
            if _kvoNow - _KvoPre.last > 0.5 {
                _KvoPre.last = _kvoNow
                NSLog("[V41-KVOPRE] sv=(%.1f,%.1f,%.1f,%.1f) needH=%.1f cvW=%.1f",
                      f.origin.x, f.origin.y, f.size.width, f.size.height,
                      self.ios15LastNeededH, cvW)
            }
            // [V41-KVOHEIGHT] 高度与宽度**两个独立维度** — 见函数 docstring 的完整推导。
            //
            // v39/v40 都误判为"补齐代码没执行"。log9 逐行交叉比对证明**恰恰相反**:
            // 同一毫秒同一 layoutSubviews 内, DIAG2 读到的 superview 已经是
            // 358 x needH(修好的), 说明 v18+v40 在 pass 内把几何修好了;
            // 欠账是 **pass 结束后 SwiftUI 布局收尾又写回** 的。
            //
            // 漏水的最后一环是这个 KVO 抢帧器: 它只修 x/width, 高度从不写。
            // 于是"宽度正常 + 高度欠账"这种帧(正是 SwiftUI 收尾写回的形态)
            // 会被下面的 `if !polluted { return }` 直接放过 —— 高度永远补不上,
            // 屏幕渲染的是欠账高度, 末行被裁 → "字只剩一半/终端框不接结果"。
            //
            // 幂等 + 重入安全: 下面写 frame 时有 ios15KvoFixing 保护。
            // [V42-FALLBACK] 闩锁(带键缓存) + 兜底自测 —— 见函数 docstring 的完整推导。
            //
            // v41 实测: KVO 94 次触发里 77 次(82%) needH=0, 补齐被跳过,
            // superview 卡在 1123.7/1006.0 恒定不变。这里两件事:
            //   1. 键命中 -> 直接用闩锁缓存高度(零排版开销)
            //   2. 键不符 -> **KVO 自己测一次** —— 这条路径不经过
            //      `!isScrollEnabled / findCollectionView / cvW>1` 那三道门,
            //      所以测量链没跟上时也能拿到高度。宽度用 textContainer.size.width,
            //      与排版实际用的宽严格一致, 保证测高与渲染同宽。
            //
            // 【为什么不用 max】闩锁若取历史最大值, 视图复用展示更短的新文本时
            // 会把新文本撑到旧高度, 凭空造出大片空白(见声明处注释)。
            //
            // 【为什么要键】键命中才复用; 文本长度/宽度/内容任一变化都判定缓存
            // 无效并重算。条件用逗号列表 = Swift 短路求值, 长度或宽度不符时
            // 不会去算 hash, 省掉每帧的字符串哈希开销。
            //
            // 【为什么还要节流】键再精确, 流式输出下 len 也每帧都变, 必然次次
            // 不命中 -> 次次 sizeThatFits。测量链本来就在排版, 叠加会翻倍,
            // 正好加重"终端卡一下"。所以自测本身再限频 120ms。
            let _v42Len = self.textStorage.length
            let _v42Now = CACurrentMediaTime()
            // [V43-NETW] 测高**必须用抢回后的净宽**, 不能用 textContainer.size.width。
            //
            // 【v42 实测打脸·这是 v42 自己的设计错误, 不是上游问题】
            // v42 注释里写"宽度用 textContainer.size.width, 与排版实际用的宽严格一致",
            // **这句话是错的**。log11 逐条交叉比对证明同一段文本被量出**两个高度**:
            //
            //   文本长度   KVO自测(脏390)   v18实测(净358)    差
            //   len=51        79.3              79.3           0.0
            //   len=80       112.3             112.3           0.0
            //   len=336      356.7             440.7          84.0   <-- 裁掉整段
            //   len=466      782.3             821.7          39.4
            //   len=533      857.7             897.0          39.3
            //
            // 短文本在 390/358 下高度完全相同(0 差), 长文本才差出整行 —— 这精确解释
            // 了用户说的"**只有第一段卡字**": 第一段通常最长。
            //
            // 机制: SwiftUI 每帧把 textContainer 宽写成 390(全屏宽), v18 在
            // layoutSubviews 里抢回 358 并**用 358 测高**写进 frame。而 KVO 抢帧器
            // 每帧抢在 v18 之前跑, 此刻 tcW 还是脏的 390, 于是用 390 测出一个
            // **偏小**的高度, 写进 superview。两条链同文本不同宽 -> 高度不一致 ->
            // 拉锯。log11 里 `svH=252.0 -> 356.7 debt=104.7` 47 次一字不差、持续
            // 60 秒, 就是这个拉锯的稳态。
            //
            // 修法: 净宽与 v18 完全同源 —— `max(200, cvW - 32)`, 两条链同宽必然同值,
            // 拉锯从根上消失(而不是靠节流压住, 节流只是让它慢一点仍在错)。
            //
            // 为什么不能"两链都改用 tcW": v18 必须用净宽, 因为渲染排版最终是按
            // 358 做的(行碎片已被 v18 的 invalidateLayout 重排), 用 390 量出来的
            // 高度对应一个**不存在的排版**, 永远对不上真实渲染。
            let _v43NetW = max(200.0, cvW - 32)
            // 闩锁键的宽度也必须换成净宽: 键里存脏宽的话, 即使值对了也会在
            // "抢回前/抢回后"两个键之间反复失效, 退化成每次都自测(v42 的
            // V42-THROTTLE 命中 3 次 / V42-MISS 102 次就是征兆)。
            let _v42TCW = _v43NetW
            let _v43DirtyW = self.textContainer.size.width
            // [V43-WIDTH] 脏宽/净宽/两者测出的高度差 —— 一次就能判断是否同宽。
            // 同宽时 dh 应为 0.0; 若非 0 说明还有第三条测量链在用别的宽。
            struct _WLog { static var last: CFTimeInterval = 0; static var n: UInt = 0 }
            if _v42Now - _WLog.last > 0.5 {
                _WLog.last = _v42Now
                _WLog.n &+= 1
                let _hNet = self.sizeThatFits(
                    CGSize(width: _v43NetW, height: .greatestFiniteMagnitude)).height
                let _hDirty = self.sizeThatFits(
                    CGSize(width: _v43DirtyW, height: .greatestFiniteMagnitude)).height
                NSLog("[V43-WIDTH] dirtyW=%.1f netW=%.1f hDirty=%.1f hNet=%.1f dh=%.1f len=%d n=%u",
                      _v43DirtyW, _v43NetW, _hDirty, _hNet, _hNet - _hDirty, _v42Len, _WLog.n)
            }
            // _v42SelfLast: 上次**自测**时刻(节流基准), 声明在 KVO 闭包体顶部
            // 的局部变量区, 不进实例属性 —— KVO 闭包每帧新建, 但这个值需要跨帧,
            // 所以放在闭包捕获不到的层级不行; 实际上 Swift 每次调用 observe 闭包
            // 都是同一个 block 上下文, 局部 static 才是跨帧的稳定存储。
            // 这里直接用 block 内的 static 结构体托管(见下), 避免误用局部变量。
            struct _SelfLast { static var t: CFTimeInterval = 0 }
            let _v42SelfLast = _SelfLast.t
            var _v42Need = CGFloat(0)
            if self.ios15LatchedNeedH > 1,
               self.ios15LatchLen == _v42Len,
               abs(self.ios15LatchW - _v42TCW) < 0.5,
               self.ios15LatchHash == self.textStorage.mutableString.hash {
                // [V42-LATCH] 缓存命中: 键与当前内容一致, 复用上次测出的高度。
                _v42Need = self.ios15LatchedNeedH
                struct _LatchLog { static var last: CFTimeInterval = 0; static var n: UInt = 0 }
                if _v42Now - _LatchLog.last > 0.5 {
                    _LatchLog.last = _v42Now
                    _LatchLog.n &+= 1
                    NSLog("[V42-LATCH] hit needH=%.1f len=%d tcW=%.1f n=%u",
                          _v42Need, _v42Len, _v42TCW, _LatchLog.n)
                }
            } else if _v42TCW > 1, _v42Len > 0, self.ios15LatchedNeedH > 1,
                      _v42Now - _v42SelfLast < 0.12 {
                // [V42-THROTTLE] 自测节流: 键不符但距上次自测不足 120ms。
                //
                // 【为什么必须节流】流式输出下 textStorage.length 每次都变, 键必然
                // 不命中 -> 每次 KVO 触发都要 sizeThatFits 一次。而测量链
                // (layoutSubviews) 本来就在做同样的排版, 不节流等于排版开销翻倍,
                // **会正好加重用户报的"终端卡一下才显示"**。
                //
                // 宁可短暂用一个略旧的高度(流式增长下差异极小, 末行仍被补齐),
                // 也不能每帧重排。布局收尾阶段键会重新命中, 精确值照常回来。
                _v42Need = self.ios15LatchedNeedH
                struct _ThrLog { static var last: CFTimeInterval = 0; static var n: UInt = 0 }
                if _v42Now - _ThrLog.last > 0.5 {
                    _ThrLog.last = _v42Now
                    _ThrLog.n &+= 1
                    NSLog("[V42-THROTTLE] reuse needH=%.1f len=%d sinceSelf=%.3f n=%u",
                          _v42Need, _v42Len, _v42Now - _v42SelfLast, _ThrLog.n)
                }
            } else if _v42TCW > 1, _v42Len > 0 {
                // [V42-MISS] 缓存键不命中 -> 兜底自测。绕过三道门, 测量链
                // 没跟上时也能拿到需求高度, 并顺手刷新键与缓存值。
                let _fh = self.sizeThatFits(
                    CGSize(width: _v42TCW, height: .greatestFiniteMagnitude)).height
                if _fh > 1 {
                    _v42Need = _fh
                    self.ios15LatchedNeedH = _fh
                    self.ios15LatchLen = _v42Len
                    self.ios15LatchW = _v42TCW
                    self.ios15LatchHash = self.textStorage.mutableString.hash
                    _SelfLast.t = _v42Now
                    struct _FbLog { static var last: CFTimeInterval = 0; static var n: UInt = 0 }
                    if _v42Now - _FbLog.last > 0.5 {
                        _FbLog.last = _v42Now
                        _FbLog.n &+= 1
                        NSLog("[V42-MISS] selfMeasured needH=%.1f len=%d tcW=%.1f n=%u",
                              _fh, _v42Len, _v42TCW, _FbLog.n)
                    }
                }
            }
            if _v42Need > 1 {
                self.ios15LastNeededH = _v42Need
            }
            // [V56-KVO] 同值写入抑制 —— 断掉「补高 ↔ SwiftUI 写回」拉锯。
            //
            // 【v55.2 装机铁证(18:40 滑动期, V41-KVOHEIGHT 62 条)】
            //   fixed svH=454.0 -> needH=655.3 debt=201.3 svW=358.0   ×9
            //   fixed svH=?    -> needH=?    debt=156.7 svW=358.0   ×35
            //   fixed svH=?    -> needH=?    debt= 22.3 svW=358.0   ×15
            // `svW` 62/62 恒为 358 ⇒ **宽度已经完全正确**, 唯一还在动的是高度。
            // 同一欠账值(156.7 / 201.3)被一字不差地重复补了 35 / 9 次 ⇒
            // KVO 补上去, SwiftUI 布局收尾又写回 ⇒ **每帧两次 frame 写入**
            // ⇒ 两次同步 layout ⇒ 掉帧; 高度在两值间抖动 ⇒ 「卡字」「卡一下才显示」。
            //
            // 【为什么用「同值抑制」而不是节流】
            // 节流(比如 120ms 放一次)会真的放走欠账帧 ⇒ 文字被裁 ⇒ 回到
            // 老症状(v40/v41 已经在这条路上失败过)。**只压「同 tick 内
            // 重复写同一个高度」**: 值相同时这次 obj.frame 写入不会产生任何
            // 几何变化, 它的唯一作用是触发一次同步 layout —— 那是纯浪费。
            // 不同值的写入一律放行, 正确修正绝不被连坐。
            //
            // 【为什么不能用"每次触发就 +1"当 tick —— run#135 后的自查】
            // v56 初版写的是:
            //     _V56KVOW.tick &+= 1
            //     let _v56sameTick = _V56KVOW.lastTick == _V56KVOW.tick
            // 这是**死代码**: 单次闭包调用只会走 skip 或 write 中的一个分支,
            // 而 tick 在函数开头就 +1 了 ⇒ lastTick(上次写入时的 tick) 永远
            // 等于上一次调用的 tick 值, 与本次 +1 后的值恒不等 ⇒ skipSame
            // 永远不会触发。日志里 516 条短路、275 条 KVO 补高全无 V56-KVO
            // 记录, 正是这条逻辑从未执行的直接证据。
            //   根因: 把"每次 KVO 触发"当成了 tick。**触发 ≠ 帧**。
            //
            // 【真正的 runloop tick 在哪】
            // `NSTextContainerSetSizeGuard.m` 里有 `gRunloopTick`, 由
            // CFRunLoopObserver(BeforeWaiting/AfterWaiting) 驱动 —— 那是
            // 真正跨文件共享的 tick。但它**没有暴露给 Swift**
            // (.h 只导出了 +shortCircuitCount), 且该文件是**上游原生**、
            // 不经 ios15_fallback.py 改动, 所以本补丁不能依赖它。
            //
            // 【本版改用什么】
            // 日志实测形态(log(2026-10-04) 275 条 V41-KVOHEIGHT):
            //   · 275 条只有 **30 种**不同的 (svH, needH, debt, svW) 组合;
            //   · 最大的一组 `svH=791.0 needH=1127.0 debt=336.0` 重复 **37 次**;
            //   · **同一秒内**同组合一字不差重复的有 **43 条**(占 15.6%),
            //     典型如 `svH=818.7 -> needH=1087.0` 在 n=4/n=5、n=12/n=13
            //     各出现一次 —— 同一 tick 对同一个 superview 写同一个值。
            // ⇒ 抑制键 = (目标高度, 时间窗 0.12s)。窗内同值 ⇒ 纯重复, 跳过;
            //   窗内不同值 ⇒ 放行(正确修正绝不被连坐); 超窗 ⇒ 放行。
            // 选 0.12s 的理由: 一帧 @60fps ≈ 16.7ms, 一帧 @120Hz ProMotion
            // ≈ 8.3ms; 0.12s ≈ 7~14 帧, 足以覆盖"同一 tick 内反复触发",
            // 又远小于日志里同秒重试的 500ms~1s 周期, 不会误伤跨帧重试。
            //
            // [V56-KVO] 拉锯抑制的跨帧状态。放闭包内的 static 结构体 ——
            // 与 v42 的 `_SelfLast` 同一理由: KVO 闭包每次触发都是新上下文,
            // 只有 static 才是跨帧的稳定存储。
            struct _V56KVOW { static var lastH: CGFloat = -1
                static var lastAt: CFTimeInterval = -999
                static var written: UInt = 0; static var skipped: UInt = 0 }
            let _v56now = CACurrentMediaTime()
            let _v56dup = abs(_V56KVOW.lastH - _v42Need) < 0.5
                && (_v56now - _V56KVOW.lastAt) < 0.12
            // [V569-DEBT] ★本版全部修复的支点。
            // 「同值抑制」只该在**几何零变化**时生效。
            // 而欠账是**状态**: `f.size.height < needH`。
            // 装机构装证据(minis-2026-10-05.log, 95 条 V56-KVO **全是 skipSame**,
            // 零条 fixed, 其中 13 条 svH < needH)证明:
            //   上一 pass 写过 needH → 0.12s 内被 SwiftUI 写回矮值 →
            //   「目标高度与上次相同」+「在窗内」⇒ 判 dup ⇒ 跳过 obj.frame 写入 →
            //   几何没变 ⇒ KVO **不再触发** ⇒ 欠账**永久凝固**。
            //   ⇒ 那一行就一直只剩上半(v53 起反复出现的 halfBand)。
            // 判据随之从「值是否重复」改成「值是否重复 **且** 几何已达标」。
            let _v56noDebt = f.size.height + 0.5 >= _v42Need
            if _v56dup && _v56noDebt {
                // 同窗同值 **且** 当前高度已达标: 纯重复写, 跳过(几何零变化)。
                struct _V56Skip { static var last: CFTimeInterval = 0; static var n: UInt = 0 }
                if _v56now - _V56Skip.last > 0.5 {
                    _V56Skip.last = _v56now
                    _V56Skip.n &+= 1
                    NSLog("[V56-KVO] skipSame svH=%.1f needH=%.1f n=%u",
                          f.size.height, _v42Need, _V56Skip.n)
                }
                _V56KVOW.skipped &+= 1
                var _v56hFix = f
                _v56hFix.size.height = _v42Need
                f = _v56hFix
            } else if _v42Need > 1, f.size.height + 0.5 < _v42Need {
                var _hFix = f
                _hFix.size.height = _v42Need
                self.ios15KvoFixing = true
                obj.frame = _hFix
                self.ios15KvoFixing = false
                _V56KVOW.lastH = _v42Need
                _V56KVOW.lastAt = _v56now
                _V56KVOW.written &+= 1
                // [V41-KVOHEIGHT-HIT] 补齐真的执行了(节流 0.5s)。v39/v40 之所以
                // 判"补齐没跑"是因为诊断挂在结果已修好的那一层; 这里挂在
                // "即将写入欠账值"的那一刻, 只要欠账被补就必定打出来。
                struct _KvoHit { static var last: CFTimeInterval = 0; static var n: UInt = 0 }
                let _kh = CACurrentMediaTime()
                if _kh - _KvoHit.last > 0.5 {
                    _KvoHit.last = _kh
                    _KvoHit.n &+= 1
                    NSLog("[V41-KVOHEIGHT] fixed svH=%.1f -> needH=%.1f debt=%.1f svW=%.1f n=%u",
                          f.size.height, _v42Need,
                          _v42Need - f.size.height, f.size.width, _KvoHit.n)
                }
                // 补完立刻交棒: 下面的宽度修正必须基于新高度继续, 不能return。
                f = _hFix
            }
                // [V51-PROBE] 从补高 if 里挪出来的 v49 探针 ——
                // 见函数 docstring。**只挪位置, 零行为改动**:
                // 读数/指纹/字段/格式串与 v49 逐字相同, 整段缩进 24 -> 16,
                // 两个段边界标记**跟着整段一起搬**(判据靠它们切段)。
                // 旧位置关在 `if _v42Need > 1, f.size.height + 0.5 < _v42Need`
                // 里(补高真执行才打), 那让 laidW=-1 与 kvoW=390 看起来
                // 「完全同构(51/51)」—— 实为同一个 if 门控住的假相关。
                // 现在挂在闭包无条件位置, 与 V50-LAIDW 同 tick 都打。
                // [V49-WWRITER-KVO] KVO 侧读数(与 v18 侧同帧比对)
                _V49W.tick &+= 1
                _V49W.kvoW = self.textContainer.size.width
                _V49W.kvoTick = _V49W.tick
                // ★来源指纹三个都必须是**真实读数**, 声明了不赋值等于白打:
                //   cvW   = collectionView 自身脏宽(log18 里恒 390,
                //           而 svW 是 358 —— 两者之差 32 就是嫌疑)
                //   laidW = v47 注入的 ios15LastLaidOutW, 即行碎片**上一次
                //           定型时用的排版宽**。装机后判据:
                //             laidW=358 而 kvoW=390 ⇒ 碎片按 358 排过,
                //             容器宽却被推回 390 —— 排版与视口脱钩,
                //             gap 就是 97.6 那种空壳;
                //             laidW=390 ⇒ 连排版都按脏宽定型了(v47 判据
                //             压根没触发), 修法完全不同。
                // ★cvW 直接用本 KVO 闭包已有的局部量 cvW(作用域内, 零新增读取)。
                // ★laidW 走 v47 注入的类型级属性(同在
                //   SelectableMarkdownTextView 内, 可读)。
                //   —— 本轮实踩: 原先想用 v46 的只读 getter
                //   `attV46CachedWidth`(log18 里 cachedW=389 ↔ tcW=390
                //   完全同构 35/36, 是最直接的嫌疑), 但那个 getter 声明在
                //   **TableAttachment 类**里(@2039), 而本探针在
                //   **SelectableMarkdownTextView** 内 —— **跨类访问不到,
                //   编译直接失败**。换成同类型的 laidW, 诊断力不减:
                //   两者问的都是"碎片按哪个宽排的"。
                // ★不新加读取语句, 免得探针自己引入新的布局读取扰动。
                self.ios15V41CvW = cvW
                self.ios15V46LaidOutW = self.ios15LastLaidOutW ?? -1
                let _v49Now = CACurrentMediaTime()
                if _v49Now - _V49W.last > 0.5 {
                    _V49W.last = _v49Now
                    _V49W.n &+= 1
                    let _v49SameTick = _V49W.v18Tick == _V49W.kvoTick
                    NSLog("[V49-WWRITER] v18W=%.1f kvoW=%.1f cvW=%.1f laidW=%.1f tcH=%.1f sameTick=%d dtick=%d usedH=%.1f needH=%.1f len=%d n=%u",
                          _V49W.v18W, _V49W.kvoW,
                          self.ios15V41CvW, self.ios15V46LaidOutW,
                          self.textContainer.size.height,
                          _v49SameTick ? 1 : 0,
                          Int(_V49W.kvoTick &- _V49W.v18Tick),
                          self.layoutManager.usedRect(for: self.textContainer).height,
                          self.ios15LastNeededH, self.textStorage.length, _V49W.n)
                }
                // [V49-WWRITER-KVO-END] 段结束标记 —— 见 v49 判据第 3 组。
            // [V45-TVHFIX] 补高**补到画字的那个视图上** — 见函数 docstring。
            //
            // v44 归因(log13, 53 条零例外): 假设 A 命中 44/53, 假设 B 被彻底
            // 排除(svAfter == needH 全成立)。真凶是**补错了对象**:
            // v41~v44 一路补的都是 superview(sv.frame), 而画字的是
            // UITextView 自己(self.frame)。实测 tvH=912.7 而 svAfter=needH=
            // 1136.3 —— 外层补到位了, 内层矮 223.6pt, 多出来的是空壳,
            // 有字的地方被自己的 bounds 裁掉。这就是"下面一小片空白 + 字卡一半"。
            //
            // 【只动高度, 绝不碰 origin/width】宽度由 v18/v34 那一族经
            // ios15LastSaneSVFrame 精心维护, 在这里碰它等于绕过那套状态机
            // (v13/v34 都因抢宽引起过闪屏/整体缩小)。所以判据与写入都只涉
            // size.height, 语义严格限定为"给这个视图更多竖直空间"。
            //
            // needH 是本闭包按抢回后净宽算出的权威需求高(v43-A 起
            // _v42TCW = max(200, cvW-32)), 补到它即同时覆盖 v44 假设 C 的
            // 虚高差额, C 无需单独代码。连续多帧时 tvH >= needH 让条件自然
            // 转 false, 幂等不反复写。
            do {
                if _v42Need > 1, self.frame.size.height + 0.5 < _v42Need {
                    var _tvf = self.frame
                    _tvf.size.height = _v42Need
                    self.frame = _tvf
                    struct _TvhLog { static var last: CFTimeInterval = 0; static var n: UInt = 0 }
                    let _tvhNow = CACurrentMediaTime()
                    if _tvhNow - _TvhLog.last > 0.5 {
                        _TvhLog.last = _tvhNow
                        _TvhLog.n &+= 1
                        NSLog("[V45-TVHFIX] tvH %.1f -> needH %.1f debt %.1f tvW %.1f svH %.1f len %d n %u",
                              f.size.height, _v42Need, _v42Need - f.size.height,
                              self.frame.size.width, obj.frame.size.height,
                              _v42Len, _TvhLog.n)
                    }
                }
            }
            // [V46-ATTACH] 表格附件高度**没进排版**的归因 — 见函数 docstring。
            //
            // log15 硬证据: needH=304.3 而 usedH=114.3(差 190pt), 表格 7x2
            // 附件占的高度完全不在 usedRect 里; 111 条里 71 条 needH-usedH>8.5,
            // 差额与"有没有附件"完全同构。这是 v44 假设 C 的首次真实命中。
            //
            // **纯诊断, 一行几何都不碰。** 链路上有四个可疑点(D1 缓存未失效 /
            // D2 探针宽度 / D3 失效信号未消费 / D4 容器被 guard 短路), 修法
            // 互相冲突 —— D1/D4 都是拿性能换正确性的历史 trade-off, 盲修任一
            // 处都可能把主线程卡死放回来。先量, 再动。
            do {
                var _v46AttN = 0
                var _v46AttWant = CGFloat(0)
                var _v46AttCached = CGFloat(-1)
                var _v46AttCachedW = CGFloat(-1)
                var _v46AttGen = UInt64(0)
                var _v46AttNVI = false
                // 【踩坑记录(run#37124793234)】第一版写的是
                // `self.textStorage?.enumerateAttributes(...)` —— **API 名错了**。
                // NSAttributedString 只有 `enumerateAttribute(_:in:options:using:)`
                // (单数), 没有复数形式, 于是 run#37124793234 在"编译 App"这一步
                // 失败 —— 注入与断言全绿(断言只看子串存在性, 抓不到 API 名错误),
                // 编译期才炸。修法: 照源码既有写法(traitCollectionDidChange /
                // needsAttachmentRecovery 两处都是这个形式)改成
                // `textStorage as? NSTextStorage` + `enumerateAttribute`。
                if let _v46St = textStorage as? NSTextStorage {
                    _v46St.enumerateAttribute(
                        .attachment,
                        in: NSRange(location: 0, length: _v46St.length),
                        options: []) { _v, _, _ in
                        guard let _a = _v as? NSTextAttachment else { return }
                        _v46AttN += 1
                        if let _t = _a as? TableAttachment {
                            _v46AttGen &+= _t.contentGeneration
                            if _v46AttNVI == false, _t.needsLayoutInvalidation { _v46AttNVI = true }
                            // D1: 缓存里扣了多少高度
                            if _v46AttCached < 0 { _v46AttCached = 0 }
                            // D1/D2: attachmentBounds 现在**会**返回多高 —— 用当前
                            // tcW 构造 lineFrag, 与 usedH/needH 并列对照。
                            let _v46W = self.textContainer.size.width
                            let _v46Frag = CGRect(x: 0, y: 0, width: _v46W, height: .greatestFiniteMagnitude)
                            let _v46R = _t.attachmentBounds(
                                for: self.textContainer, proposedLineFragment: _v46Frag,
                                glyphPosition: .zero, characterIndex: 0)
                            _v46AttWant += _v46R.height
                            _v46AttCached = _t.attV46CachedTotalH
                            if _v46AttCachedW < 0 { _v46AttCachedW = _t.attV46CachedWidth }
                        }
                    }
                }
                if _v46AttN > 0 {
                    struct _V46Log { static var last: CFTimeInterval = 0; static var n: UInt = 0 }
                    let _v46Now = CACurrentMediaTime()
                    if _v46Now - _V46Log.last > 0.5 {
                        _V46Log.last = _v46Now
                        _V46Log.n &+= 1
                        let _v46Lm = self.layoutManager
                        let _v46Used = _v46Lm.usedRect(for: self.textContainer).height
                        NSLog("[V46-ATTACH] attN=%d attWant=%.1f attCached=%.1f cachedW=%.1f attGen=%llu attNVI=%d usedH=%.1f needH=%.1f tcW=%.1f tcH=%.1f nGlyph=%d len=%d n=%u",
                              _v46AttN, _v46AttWant, _v46AttCached, _v46AttCachedW, _v46AttGen,
                              _v46AttNVI ? 1 : 0, _v46Used, _v42Need,
                              self.textContainer.size.width, self.textContainer.size.height,
                              _v46Lm.numberOfGlyphs, _v42Len, _V46Log.n)
                    }
                }
            }
            // [V44-TEXTFRAME] 见函数 docstring: v41/v42/v43 三轮都在猜"高度够不够",
            // 这一条把三个候选根因一次打完, 不改任何行为。
            //
            // tvH     —— **渲染文字的 UITextView 自己**有多高。superview 补到
            //            needH 而 tvH 仍矮, 那欠账根本不在 superview 上(假设 A)。
            // svAfter —— 补高**立刻回读**。v41 补完从不回读, 所以"补上了没有"
            //            至今无日志可答(假设 B: 被 ios15KvoFixing 重入挡掉)。
            // usedH   —— TextKit 眼里真正占用的行高。表格/代码块是 attachment,
            //            若其 bounds 没进排版, needH 会虚高(假设 C)。
            do {
                struct _TfdLog { static var last: CFTimeInterval = 0; static var n: UInt = 0 }
                let _tfdNow = CACurrentMediaTime()
                if _tfdNow - _TfdLog.last > 0.5 {
                    _TfdLog.last = _tfdNow
                    _TfdLog.n &+= 1
                    let _tfdTvH = self.frame.height
                    let _tfdSvAfter = obj.frame.height
                    let _tfdUsed = self.layoutManager.usedRect(
                        for: self.textContainer).height
                    NSLog("[V44-TEXTFRAME] tvH=%.1f svAfter=%.1f usedH=%.1f needH=%.1f tvW=%.1f svW=%.1f tcW=%.1f len=%d n=%u",
                          _tfdTvH, _tfdSvAfter, _tfdUsed, _v42Need,
                          self.frame.size.width, obj.frame.size.width,
                          self.textContainer.size.width, _v42Len, _TfdLog.n)
                }
            }
            // [V41-KVOPOST] 即将提交的值(应为 358 x needH)。见 docstring「诊断」。
            if _v42Need > 1, f.size.height + 0.5 >= _v42Need {
                struct _KvoPost { static var last: CFTimeInterval = 0 }
                let _kpo = CACurrentMediaTime()
                if _kpo - _KvoPost.last > 0.5 {
                    _KvoPost.last = _kpo
                    NSLog("[V41-KVOPOST] sv=(%.1f,%.1f,%.1f,%.1f) needH=%.1f",
                          f.origin.x, f.origin.y, f.size.width, f.size.height,
                          _v42Need)
                }
            }
            // [V41-POLLED] polluted 判据增加**高度维度**: 宽度正常但高度欠账的帧
            // 也必须进修正分支, 不能被 `if !polluted { return }` 放过。
            let _hDebt = _v42Need > 1 && f.size.height + 0.5 < _v42Need
            let polluted = f.size.width > cvW + 1 || f.origin.x < -0.5
                || _hDebt || _v570Dirty
            if !polluted {
                if f.size.width > 200, f.origin.x > 0.5, f.size.width < cvW - 0.5 {
                    self.ios15LastSaneSVFrame = f
                }
                return
            }
            var fix = f
            if let last = self.ios15LastSaneSVFrame,
               last.size.width > 0, last.size.width <= cvW,
               last.origin.x > 0.5, last.size.width < cvW - 0.5 {
                fix.origin.x = last.origin.x
                fix.size.width = last.size.width
            } else {
                fix.origin.x = 16
                fix.size.width = cvW - 32
            }
            // [V41-KVOFIXH] 提交前再兜一次高度。上面的 V41-KVOHEIGHT 已经在
            // polluted 之前补过一次, 这里是幂等重复, 防的是"宽度修正路径里
            // 顺带把高度带回去"。留着是因为这段是**真正写 frame** 的地方,
            // 任何绕过前面那段高度的路径都在这里被拦住。
            if _v42Need > 1, fix.size.height + 0.5 < _v42Need {
                // [V41-KVOFIXH-HIT] 兜底命中: 说明有路径绕过了前面的 V41-KVOHEIGHT,
                // 或宽度修正把高度带回去了。节流 0.5s, 正常情况下不该频繁出现。
                struct _FixH { static var last: CFTimeInterval = 0; static var n: UInt = 0 }
                let _fh = CACurrentMediaTime()
                if _fh - _FixH.last > 0.5 {
                    _FixH.last = _fh
                    _FixH.n &+= 1
                    NSLog("[V41-KVOFIXH] rescue fixH=%.1f -> needH=%.1f debt=%.1f n=%u",
                          fix.size.height, _v42Need,
                          _v42Need - fix.size.height, _FixH.n)
                }
                fix.size.height = _v42Need
            }
            self.ios15KvoFixing = true
            obj.frame = fix
            self.ios15KvoFixing = false
        }
    }
    private var attachmentViews: [UIView] = []
    /// Returns true if the text storage contains NSTextAttachment objects but no attachment views
    /// have been created yet. Used by updateUIView to detect the LazyVStack reappear case where
    /// the async updateAttachmentViews call was dropped because window was nil at the time.
    var hasUnrenderedAttachments: Bool {
        guard attachmentViews.isEmpty,
              let storage = textStorage as? NSTextStorage else { return false }
        var found = false
        storage.enumerateAttribute(.attachment, in: NSRange(location: 0, length: storage.length), options: []) { value, _, stop in
            if value != nil { found = true; stop.pointee = true }
        }
        return found
    }
    /// Whether a same-markdown attachment recovery has already been scheduled/performed
    /// for the current attributedText snapshot. Prevents repeated recovery storms while
    /// LazyVStack / SwiftUI is still settling.
    var hasScheduledRecoveryForCurrentContent = false

    /// Invoked when the user picks "Copy Screenshot" from the text selection menu.
    /// Set by the SwiftUI layer so the menu item can reach the owning turn.
    var onCopyScreenshot: (() -> Void)?

    /// Coalesce guard for math-attachment `onLoad` refreshes. With hundreds of
    /// formulas each completing asynchronously, scheduling a full
    /// `refreshAttachmentViews()` per callback multiplies the cost N×; instead
    /// we set this flag, dispatch one refresh, and clear it on arrival.
    private var pendingMathRefresh = false

    /// Schedule at most one `refreshAttachmentViews()` per runloop tick from
    /// math-attachment `onLoad` callbacks. Safe to call any number of times.
    func scheduleCoalescedMathRefresh() {
        guard !pendingMathRefresh else { return }
        pendingMathRefresh = true
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.pendingMathRefresh = false
            self.refreshAttachmentViews()
        }
    }

    /// Reset whenever attributedText content changes, so a future same-markdown reappear
    /// may recover once if attachments are missing/incomplete.
    func resetAttachmentRecoveryState() {
        hasScheduledRecoveryForCurrentContent = false
    }

    /// [T-ios-math-invisible-dark-mode] Re-render formula bitmaps when the
    /// light/dark style flips.
    ///
    /// Math images bake in a concrete text color, so they are style-specific
    /// (`SwiftMathRenderer.interfaceStyle` explains why they cannot stay
    /// dynamic). Text, code and table attachments all keep resolving their
    /// colors normally through UIKit; only the rasterised formulas are stuck,
    /// so this drops just those and lets the existing coalesced refresh redraw
    /// them.
    ///
    /// `hasDifferentColorAppearance` rather than a raw style comparison: it is
    /// the check UIKit intends here, and it filters out the many trait changes
    /// (size class, dynamic type, layout direction) that must NOT trigger a
    /// re-render storm across every formula on screen.
    override func traitCollectionDidChange(_ previousTraitCollection: UITraitCollection?) {
        super.traitCollectionDidChange(previousTraitCollection)
        guard traitCollection.hasDifferentColorAppearance(comparedTo: previousTraitCollection),
              let storage = textStorage as? NSTextStorage else { return }
        var invalidated = 0
        storage.enumerateAttribute(.attachment, in: NSRange(location: 0, length: storage.length), options: []) { value, _, _ in
            if let math = value as? MathAttachment {
                math.invalidateRenderForInterfaceStyleChange()
                invalidated += 1
            }
        }
        guard invalidated > 0 else { return }
        AppLogger(category: "MathSync").info("[MathSync] interface style changed — re-rendering \(invalidated) formula(s)")
        scheduleCoalescedMathRefresh()
    }

    var needsAttachmentRecovery: Bool {
        guard let storage = textStorage as? NSTextStorage else { return false }

        var expected = 0
        storage.enumerateAttribute(.attachment, in: NSRange(location: 0, length: storage.length), options: []) { value, _, _ in
            if value != nil { expected += 1 }
        }

        guard expected > 0 else { return false }

        if attachmentViews.count != expected {
            return true
        }

        if attachmentViews.contains(where: { $0.superview !== self }) {
            return true
        }

        return false
    }

    /// Maps attachment identity (ObjectIdentifier) to its current UIView, for reuse during streaming.
    private var attachmentViewMap: [ObjectIdentifier: UIView] = [:]

    /// Fingerprint of the last successful updateAttachmentViews invocation.
    /// Tuple = (textStorage.length, textContainer.size.width, attachmentViewMap.count).
    /// When the next call sees the same fingerprint AND every attachment in
    /// storage is already in attachmentViewMap, we can skip the full
    /// enumeration — there's nothing to do. This eliminates the redundant
    /// 2nd/3rd UAV call SwiftUI's UIHostingConfiguration triggers per BIG-CELL
    /// onscreen (window=nil → window-set → layoutSubviews chain).
    private var lastUAVStorageLen: Int = -1
    private var lastUAVWidth: CGFloat = -1
    private var lastUAVViewCount: Int = -1
    /// [TableDedupBug] Tracks the sum of all TableAttachments' contentGeneration
    /// at the moment of the last successful `updateAttachmentViews` pass.
    /// Without this term the per-token streaming attachment mutations (which
    /// preserve textStorage length) defeat the (storageLen+width+viewCount)
    /// fingerprint and the table view never gets re-rendered with the new
    /// rows. See the entry-block dedup in `updateAttachmentViews` for the
    /// matching consumer.
    private var lastUAVTableGenSum: UInt64 = 0
    /// Maps code block sequential index to its current UIView, for reuse when content changes
    /// (new attachment object but same visual position). Allows `updateExistingView` instead of full rebuild.
    private var codeBlockViewCache: [Int: UIView] = [:]
    /// Tracks the last textContainer width used for layout, to detect rotation/size changes.
    private var lastLayoutWidth: CGFloat = 0

    /// Consume a geometry change before invalidation can re-enter layout. A first
    /// layout needs no second refresh only when UAV already built views at this
    /// width. Missing views still take the recovery path; content/media changes
    /// keep their independent generation and completion invalidations.
    private static func consumeAttachmentWidthChange(
        _ currentWidth: CGFloat,
        lastWidth: inout CGFloat,
        attachmentWidth: CGFloat,
        hasAttachmentViews: Bool
    ) -> Bool {
        guard currentWidth.isFinite, currentWidth > 0 else { return false }
        let isInitial = !lastWidth.isFinite || lastWidth <= 0
        guard isInitial || abs(currentWidth - lastWidth) > 0.5 else { return false }
        lastWidth = currentWidth
        if isInitial, hasAttachmentViews,
           attachmentWidth.isFinite, attachmentWidth > 0,
           abs(currentWidth - attachmentWidth) <= 0.5 {
            return false
        }
        return true
    }

    /// Tracks the last computed intrinsic content height to detect when height changes
    /// and the parent collection view cell needs to re-self-size.
    fileprivate(set) var lastComputedHeight: CGFloat = 0

    /// Fingerprint inputs that produced `lastComputedHeight`. Used by
    /// `invalidateCellSizeIfNeeded` to skip the costly sizeThatFits + collection
    /// view layout invalidation when nothing observable changed since the last
    /// measurement. Refreshed after a successful sizeThatFits.
    /// [T-ios-refresh-teardown-guard] Content fingerprint of the last
    /// `performRefreshAttachmentViews` pass. When the next async media-load
    /// callback arrives with the SAME storage length and width, the content did
    /// not change — only an attachment's intrinsic size did — so the views can
    /// be repositioned in place instead of destroyed and rebuilt.
    private var lastRefreshStorageLen: Int = -1
    private var lastRefreshWidth: CGFloat = -1

    private var lastSizedStorageLen: Int = -1
    private var lastSizedWidth: CGFloat = -1
    /// Sum of every TableAttachment's `contentGeneration` at the moment of
    /// the last successful sizeThatFits. Streaming tables mutate their rows
    /// in place without changing textStorage.length, so without this extra
    /// term the `(storageLen, width)` dedup fingerprint would falsely report
    /// "unchanged" and the cell would never re-measure — visible to the
    /// user as the table rendering only its first column / first row(s)
    /// even though the markdown source already contains the full table.
    private var lastSizedTableGenSum: UInt64 = 0
    /// Drop only content-dependent measurement keys after a real storage commit.
    /// Length alone misses equal-length rewrites, newline and font/style changes.
    /// Keep the previous height for delta/deferred-debt accounting, not as a floor.
    fileprivate func invalidateTextMeasurementKeys() {
        lastSizedStorageLen = -1
        ios15LatchedNeedH = 0
        if let coord = delegate as? SelectableMarkdownView.Coordinator {
            coord.cachedSizes.removeAll(keepingCapacity: true)
            coord.cachedSizeMarkdownCount = -1
        }
    }

    /// A cell may use a TextKit floor only from this live render, not an
    /// arbitrary old `lastComputedHeight` (which survives storage changes).
    /// Read-only: never lay out or mutate TextKit from the outer fitter.
    func currentCellTextKitHeight(for width: CGFloat) -> CGFloat? {
        guard !isScrollEnabled, width.isFinite, width > 1,
              textStorage.length > 0 else { return nil }
        if #available(iOS 16.0, *) {
            guard lastComputedHeight.isFinite, lastComputedHeight > 1,
                  abs(bounds.width - width) <= 0.5 else { return nil }
            return lastComputedHeight
        }
        guard ios15LatchedNeedH.isFinite, ios15LatchedNeedH > 1,
              ios15LatchLen == textStorage.length,
              abs(ios15LatchW - width) <= 0.5,
              abs((ios15LastRenderContentW ?? -1) - width) <= 0.5,
              ios15LatchHash == textStorage.mutableString.hash else { return nil }
        return ios15LatchedNeedH
    }

    /// Raw markdown source for "Copy Markdown" action.
    var rawMarkdown: String = ""

    // MARK: Attachment-layout re-entry guards (defensive — image-attachment hang)
    /// Set while `refreshAttachmentViews` is executing. Same-runloop re-entry
    /// (e.g. `beginLoadingIfNeeded` synchronously firing `onLoad` from the
    /// `NativeMediaImageCache` hit path) would otherwise recurse into itself.
    private var isRefreshingAttachments = false
    /// Set while `invalidateCellSizeIfNeeded` is executing. The collection-view
    /// `invalidateLayout()` it triggers can synchronously re-enter
    /// `preferredLayoutAttributesFitting` → `sizeThatFits` → `invalidateCellSizeIfNeeded`.
    private var isInvalidatingCellSize = false
    /// [T-ios-lastcell-clip-defer-lost] Armed when a REAL height change was
    /// detected during a deferSelfSizing window and the correction had to be
    /// skipped. Guarantees one post-settle retry of invalidateCellSizeIfNeeded
    /// even if no further UAV/measure call arrives after the glide ends.
    private var pendingDeferredRemeasure = false
    /// [T-ios-defer-retry-never-consumed] Set alongside `pendingDeferredRemeasure`
    /// when a correction is skipped inside a deferSelfSizing window. Two jobs:
    ///
    ///  1. It lets the retry BYPASS the `[SKIP-DEDUPE]` fingerprint early-exit.
    ///     The skip path deliberately does not consume the measurement, on the
    ///     assumption (see the comment there) that "token growth mutates storage
    ///     length, which already defeats the fingerprint". That holds only WHILE
    ///     the stream is running. In the field repro the skip landed 43ms before
    ///     `isProcessing=false`, so the storage stopped changing, the fingerprint
    ///     matched forever, and every retry early-exited before re-measuring —
    ///     the correction was lost for good (log evidence: 128 `SKIP-DEDUPE`
    ///     lines in the session, zero after the skip).
    ///  2. It is consumed by `consumeDeferredCorrectionIfNeeded()`, which the
    ///     Coordinator calls the moment `deferSelfSizing` is actually cleared at
    ///     settle — instead of guessing with a fixed 0.6s timer that can (and
    ///     did) fire while the user is still dragging, landing straight back in
    ///     the same skip branch.
    private var deferredCorrectionPending = false
    /// Records the last time the layout loop tripped the re-entry guard, for
    /// watchdog diagnostics. If this fires many times per second we know the
    /// loop is hot even if we successfully short-circuit it.
    private var reentryGuardHits: Int = 0
    // [V30-THROTTLE] 流式测高节流: 上次完整 sizeThatFits 时刻 + 补测排队标志
    private var ios15LastFullMeasureAt: CFTimeInterval = 0
    private var ios15ThrottleRearmScheduled = false

    /// Set when `refreshAttachmentViews` was dropped because the view was
    /// detached from window (`window == nil`). Replayed from
    /// `didMoveToWindow` once the view is re-attached so an async image load
    /// that completed while off-screen still gets its cell-size grow.
    ///
    /// Background: when an assistant message contains multiple inline images
    /// that load asynchronously, the LAST image's `onLoad` callback can
    /// arrive after the cell has been briefly recycled out of window (scroll
    /// off-screen, then user immediately scrolls back). With the
    /// `window != nil` guard at the top of `refreshAttachmentViews` the
    /// refresh is silently dropped, leaving the cell sized to the last
    /// known attachment bounds (where the final image was still a 200pt
    /// placeholder). Scrolling back never re-triggers the refresh, so the
    /// last image renders clipped or empty until the user exits + re-enters
    /// the chat. (T-multi-image-last d8a51f73.)
    private var pendingRefreshAfterWindowAttach = false

    /// [T-ios-reuse-cachewipe] Method B burst-coalescing state — see
    /// `refreshAttachmentViews()`. `isCoalescingRefresh` is set while a
    /// commit is already scheduled for the next runloop turn;
    /// `coalescedRefreshPending` records that more async completions landed
    /// during that window (used only to log that a burst was absorbed).
    private var isCoalescingRefresh = false
    private var coalescedRefreshPending = false

    init() {
        // Use TextKit 1 for reliable NSLayoutManager overrides
        let textStorage = NSTextStorage()
        let layoutManager = MinisLayoutManager()
        let textContainer = NSTextContainer()
        textContainer.lineFragmentPadding = 0
        textContainer.widthTracksTextView = true
        // [V60-ZHAO-INIT] 采用 zhaoxiufei/OpenMinis 3ccdff6 已验证方案:
        // 保留宽跟随, 但压 sane 初值 —— NSTextContainer 默认 1e7 x 1e7,
        // 首趟排版会按 1e7 排成一行超长(历史装机日志里的 1e7 污染宽就是它)。
        // 初值屏宽-32 与真实净宽一致, 首帧即 sane。
        let defaultWidth = UIScreen.main.bounds.width - 32
        textContainer.size = CGSize(width: defaultWidth, height: .greatestFiniteMagnitude)
        layoutManager.addTextContainer(textContainer)
        textStorage.addLayoutManager(layoutManager)

        super.init(frame: .zero, textContainer: textContainer)

        isEditable = false
        isSelectable = true
        isScrollEnabled = false
        // [T-ios-datadetector-hardening] State the detector policy instead of
        // inheriting it. This matches TerminalTextView / LogTextView /
        // MinisTextView, which already set it explicitly.
        //
        // DEFENSIVE ONLY — this does NOT fix the DataDetectorsUI/Calculate
        // watchdog crash seen in 1.14(8). That hang is inside
        // DDConversionAction.calculateResult while the SYSTEM builds an
        // edit-menu item's title, with zero Minis frames in the stack, and it
        // is reached from a user-initiated selection rather than from an
        // automatic detector pass. UITextView already defaults this property
        // to [] (verified: rawValue 0), so this line changes no behavior
        // today; it guards against a future SDK changing that default.
        dataDetectorTypes = []
        // Symmetric 4pt top/bottom inset. Bottom was there originally to keep
        // emoji and Latin descenders (g, p, y) off the clipping edge under
        // TextKit 1; without a matching TOP inset the ascender of glyphs
        // whose mark extends above cap-height — the dot on "i" / "j",
        // accents, the curl on "f" — gets sliced by `clipsToBounds = true`
        // when the first line's `lineFragmentRect` starts at y=0. T-dot-clip
        // 8d2c7f4a.
        //
        // 4pt matches the bottom inset and fits the heightForBlock precalc's
        // existing `bounds.height + 8` buffer (4 top + 4 bottom = 8), so no
        // change is needed in the height-cache layer.
        textContainerInset = UIEdgeInsets(top: 4, left: 0, bottom: 4, right: 0)
        backgroundColor = .clear
        textContainer.lineBreakMode = .byWordWrapping
        // Prevent UITextView from inserting extra padding
        contentInset = .zero
        clipsToBounds = true
        textDragInteraction?.isEnabled = false
        linkTextAttributes = [
            .foregroundColor: SelectableMarkdownTheme().linkColor,
            .underlineStyle: NSUnderlineStyle.single.rawValue,
        ]

        // Tap gesture for inline code copy
        let codeTap = UITapGestureRecognizer(target: self, action: #selector(handleInlineCodeTap(_:)))
        codeTap.delegate = self
        addGestureRecognizer(codeTap)
        inlineCodeTapGesture = codeTap

        // [T-ios-text-selection-autoscroll-followthrough] A non-cancelling,
        // zero-duration long-press that simply TRACKS the live touch during a
        // selection-handle drag. It never consumes the touch (cancelsTouchesInView
        // = false, recognizes simultaneously with everything) so UIKit's own
        // selection knobs keep working; we only read its location to drive the
        // collection view's edge auto-scroll while the finger is held. Unlike the
        // first cut, this gives us a real drag lifecycle (.ended/.cancelled =
        // finger lift) and a per-frame touch position, so holding still at the
        // edge keeps scrolling.
        let tracker = UILongPressGestureRecognizer(target: self, action: #selector(handleSelectionDragTrack(_:)))
        tracker.minimumPressDuration = 0
        tracker.cancelsTouchesInView = false
        tracker.delaysTouchesBegan = false
        tracker.delaysTouchesEnded = false
        tracker.delegate = self
        addGestureRecognizer(tracker)
        selectionDragTracker = tracker
    }

    // [T-ios-table-cell-image-menu] iOS 16 ONLY: UITextView attaches a built-in
    // UIContextMenuInteraction that, when an inline NSTextAttachment carries an
    // image (our TableAttachment / CodeBlockAttachment / MathAttachment all use a
    // transparent placeholder image for layout), long-press pops the system
    // image preview menu — "Copy Image" / "Save to Camera Roll" over an all-black
    // (transparent-placeholder) preview. There is no delegate hook to suppress
    // it on iOS 16 (the UITextItem.menuConfiguration API is iOS 17+, which is why
    // 17/18 are handled in menuConfigurationFor and 16 slipped through). We strip
    // the system context-menu interaction as UIKit installs it; the app's own
    // affordances don't depend on it — text selection/copy uses the edit menu
    // (UIMenuController) and table cells promote to TableCellTextView with their
    // own Copy Table / Copy Table Image menu. Gated to iOS <17 so 17+ keeps the
    // (handled) system menu and link/text-item previews.
    override func addInteraction(_ interaction: any UIInteraction) {
        if #unavailable(iOS 17.0), interaction is UIContextMenuInteraction {
            return
        }
        super.addInteraction(interaction)
    }

    private weak var selectionDragTracker: UILongPressGestureRecognizer?

    private weak var inlineCodeTapGesture: UITapGestureRecognizer?
    /// Called when the user taps a blank (non-link, non-code) area.
    /// The CGPoint is the tap location in **window coordinates**.
    var onTapBlank: ((CGPoint) -> Void)?

    /// Track whether we have an active (non-empty) text selection and notify
    /// the parent NoAnimationCollectionView.
    private var hadSelection = false
    /// Offsets (from beginningOfDocument) of the previous selection's start/end,
    /// so we can tell which handle is the one being dragged this change.
    /// [T-ios-text-selection-collectionview-autoscroll]
    private var prevSelStartOffset: Int?
    private var prevSelEndOffset: Int?

    func updateSelectionState() {
        let hasSelection = selectedTextRange.map { !$0.isEmpty } ?? false
        let cv = findCollectionView()
        if hasSelection != hadSelection {
            hadSelection = hasSelection
            cv?.hasActiveTextSelection = hasSelection
        }
        // [T-ios-text-selection-collectionview-autoscroll] On every selection
        // change while a selection is active (the user is dragging a handle),
        // report the MOVING handle's caret to the collection view so it can
        // auto-scroll when that handle nears an edge. UITextView's own
        // auto-scroll only moves the text view, not the outer list.
        guard let cv else { return }
        guard hasSelection, let range = selectedTextRange else {
            prevSelStartOffset = nil
            prevSelEndOffset = nil
            cv.stopSelectionAutoScroll()
            return
        }
        let startOff = offset(from: beginningOfDocument, to: range.start)
        let endOff = offset(from: beginningOfDocument, to: range.end)
        // The handle that moved since last change is the dragging one. On the
        // first change of a new selection (no prev), default to the end handle.
        let draggingEnd: UITextPosition
        if let pe = prevSelEndOffset, endOff != pe {
            draggingEnd = range.end
        } else if let ps = prevSelStartOffset, startOff != ps {
            draggingEnd = range.start
        } else {
            draggingEnd = range.end
        }
        prevSelStartOffset = startOff
        prevSelEndOffset = endOff
        // [T-ios-text-selection-autoscroll-followthrough] Remember which handle
        // (start vs end) is the one being dragged so the auto-scroll step can
        // extend THAT end to the content scrolled under the finger.
        draggingHandleIsEnd = (draggingEnd === range.end)
    }

    /// Which selection handle the user is currently dragging (true = end/right,
    /// false = start/left). Used to extend the correct end while auto-scrolling.
    private var draggingHandleIsEnd = true

    /// Tracks the live selection-handle drag touch and drives the collection
    /// view's edge auto-scroll off it. [T-ios-text-selection-autoscroll-followthrough]
    @objc private func handleSelectionDragTrack(_ g: UILongPressGestureRecognizer) {
        guard let cv = findCollectionView() else { return }
        switch g.state {
        case .began, .changed:
            // Only drive auto-scroll while a real (non-empty) selection exists —
            // i.e. the user is dragging a selection handle, not just touching.
            let hasSelection = selectedTextRange.map { !$0.isEmpty } ?? false
            guard hasSelection else { cv.stopSelectionAutoScroll(); return }
            // Feed the live touch Y in the collection view's coordinate space and
            // wire the per-frame selection-follow callback.
            let touchPoint = g.location(in: cv)
            cv.onAutoScrollStep = { [weak self, weak cv] pt in
                guard let self, let cv else { return }
                self.extendSelectionToTouch(pointInCollectionView: pt, cv: cv)
            }
            cv.updateSelectionAutoScroll(touchPoint: touchPoint)
        case .ended, .cancelled, .failed:
            cv.onAutoScrollStep = nil
            cv.stopSelectionAutoScroll()
        default:
            break
        }
    }

    /// After an auto-scroll step, extend the dragging end of the selection to the
    /// document position now under the held touch, so the range follows the
    /// scrolled-in content (the iMessage-style behavior).
    private func extendSelectionToTouch(pointInCollectionView pt: CGPoint, cv: NoAnimationCollectionView) {
        // [T-ios-selection-autoscroll-edge-flicker] Convert the REAL touch point
        // (both X and Y) into this text view's coordinates. The earlier version
        // used the text view's mid-X, so the caret it computed sat at a
        // different in-line position than UIKit's own native caret (driven by
        // the real touch X). The two then overwrote `selectedTextRange` with
        // different ranges on alternating frames — the handle/highlight redrew
        // back and forth = the reported edge flicker. Using the real X makes our
        // computed caret agree with UIKit's, so they no longer fight.
        let pointInSelf = cv.convert(pt, to: self)
        guard let touchPos = closestPosition(to: pointInSelf),
              let current = selectedTextRange else { return }
        let newRange: UITextRange?
        if draggingHandleIsEnd {
            // Dragging the end handle downward: anchor = start, moving = touch.
            newRange = textRange(from: current.start, to: touchPos)
        } else {
            // Dragging the start handle upward: anchor = end, moving = touch.
            newRange = textRange(from: touchPos, to: current.end)
        }
        guard let r = newRange, !r.isEmpty else { return }
        // [T-ios-selection-autoscroll-edge-flicker] Skip the write when the range
        // is unchanged — re-assigning the same selection still forces UITextView
        // to redraw its handles/highlight, adding to the per-frame churn.
        // UITextPosition is a reference type, so compare by document offset
        // rather than identity.
        if let cur = selectedTextRange,
           compare(cur.start, to: r.start) == .orderedSame,
           compare(cur.end, to: r.end) == .orderedSame {
            return
        }
        selectedTextRange = r
    }

    @discardableResult
    override func becomeFirstResponder() -> Bool {
        // Momentarily lock the collection view's contentOffset during
        // becomeFirstResponder to block UIKit's _adjustContentOffsetIfNecessary.
        // [T-ios-resign-first-responder-graph-reentry] Deliberately NOT guarded.
        // The crash walks in through -[UITextView resignFirstResponder] during
        // UIKit's responder REBASE; the _UIHostingView.canBecomeFirstResponder
        // frame in that stack is UIKit interrogating a candidate mid-walk, not
        // an entry into this override. Deferring here bought no crash coverage
        // and did cost behaviour: the table-cell promotion path at
        // `promoteTextView` calls becomeFirstResponder() and then immediately
        // sets a selection and shows the edit menu, so returning false and
        // completing a turn later left the menu addressing a view that was not
        // yet first responder.
        let cv = findCollectionView()
        cv?.offsetLocked = true
        let result = super.becomeFirstResponder()
        cv?.offsetLocked = false
        // [T-ios-preapply-endediting] Register as the tracked responder so
        // applySnapshot's pre-apply endEditing gate knows a responder exists
        // inside the list without walking the subview tree.
        if result { cv?.trackedTextResponder = self }
        return result
    }

    @discardableResult
    override func resignFirstResponder() -> Bool {
        // Momentarily lock during resignFirstResponder too.
        let cv = findCollectionView()
        // [T-ios-preapply-endediting] History, because two TestFlight crash
        // families met in this method:
        //
        //  1. crash C4wXLBpem (1.13(4), 8/17): `super.resignFirstResponder()`
        //     INSIDE `dataSource.apply`'s batch update walks the responder
        //     chain → _UIHostingView.canBecomeFirstResponder →
        //     ViewRendererHost.responderNode → AGGraphGetInputValue — a fresh
        //     AttributeGraph read mid-transaction → AG::precondition_failure →
        //     abort() (not catchable).
        //  2. c1fd59e1f fixed (1) by deferring `super` and returning false.
        //     That refusal violates UIKit's rebase contract: TestFlight
        //     1.13(15) then asserted in
        //     _resignOrRebaseFirstResponderViewWithIndexPathMapping:.
        //
        // Both require a live first responder at apply time, so the fix moved
        // up a level: applySnapshot calls endEditing BEFORE the structural
        // apply, outside the transaction, where a synchronous `super` is the
        // ordinary, safe path. This override is synchronous again and never
        // returns false while actually still responder.
        if cv?.isApplyingSnapshot == true {
            // Should be unreachable (see above). Synchronous super here is an
            // occasional graph crash; returning false was a guaranteed
            // assertion — synchronous strictly dominates. WARN for visibility.
            responderLogger.warning("[Responder] resignFirstResponder DURING applySnapshot — pre-apply endEditing missed this responder")
        }
        cv?.offsetLocked = true
        let result = super.resignFirstResponder()
        cv?.offsetLocked = false
        if cv?.trackedTextResponder === self { cv?.trackedTextResponder = nil }
        clearSelectionStateOnResign(cv)
        return result
    }

    /// Selection/auto-scroll teardown that must happen whenever this text view
    /// loses focus, independent of whether `super` ran synchronously or was
    /// deferred. [T-ios-resign-first-responder-graph-reentry]
    private func clearSelectionStateOnResign(_ cv: NoAnimationCollectionView?) {
        // Safety net: always clear selection lock when losing focus.
        if hadSelection {
            hadSelection = false
            cv?.hasActiveTextSelection = false
        }
        // [T-ios-text-selection-collectionview-autoscroll] Losing focus ends any
        // selection drag — stop the edge auto-scroll ticker immediately.
        prevSelStartOffset = nil
        prevSelEndOffset = nil
        cv?.stopSelectionAutoScroll()
    }

    /// Walk the superview chain to find the parent NoAnimationCollectionView.
    private func findCollectionView() -> NoAnimationCollectionView? {
        var view: UIView? = superview
        while let v = view {
            if let cv = v as? NoAnimationCollectionView { return cv }
            view = v.superview
        }
        return nil
    }

    /// Walk up the view hierarchy to find the enclosing UICollectionViewCell.
    private func findCell() -> UICollectionViewCell? {
        var view: UIView? = superview
        while let v = view {
            if let cell = v as? UICollectionViewCell { return cell }
            view = v.superview
        }
        return nil
    }

    /// [V53-C2] 把当前高度欠账上报给宿主 `SelfSizingCell`。
    ///
    /// 为什么必须让 cell 知道：`SelfSizingCell` 有三条高度短路，其中 A 路
    /// （`preferredLayoutAttributesFitting` 里的 dedup）在**所有其它短路之前**
    /// 无条件生效 —— 只看 `lastComputedHeight` 存不存在、宽度匹不匹配，
    /// 完全不知道这个高度已经欠账。于是
    /// `clearCachedHeight() → invalidateLayout() → UIKit 再问 → 又返回 1004`
    /// 构成自锁，cell 高度永远停在首次提交时的欠账值。
    ///
    /// 装机铁证（v52 日志 06:11:56，len=785）：
    /// ```
    /// V44-TEXTFRAME   tvH=1272.3 svAfter=1272.3   ← 视图侧正确
    /// V52-DEBT        preSVH=1004.0 needH=1272.3  ← cell 侧欠 268.3pt
    /// ```
    /// ★引日志时**必须去掉方括号**：`V44-TEXTFRAME` 带方括号的形式在产物里
    /// 各出现 2 次（段首标记 + 段内 NSLog），老判据
    /// `verify_width_writer_v49` 用裸 `t.count(<带方括号形式>)` 计数、期望 2。
    /// 注释里照抄带方括号的标记名会把计数顶到 4，让 v49/v50 的加法保护报假失败
    /// —— 本条纪律文字本身也**不能**写出那个带方括号的字面量，否则同样污染。
    ///
    /// `preSVH` 全程只有 `1003.7` / `1004.0` 两个值，`hits` 涨到 168，
    /// 而 `deferred debt CONSUMED` 打印了 105 次 —— 纠正动作全部空转。
    ///
    /// `debt <= 0` 表示「已清」，通知 cell 把计数复位。
    ///
    /// ★v56.2 装机实测: `debt` 恒为 0.0 而 `DeferDebt OWED` 却有 424 条
    ///   —— 说明这个上报**一次都没成功**。最可能是 `findCell()` 沿 superview
    ///   链找不到 `SelfSizingCell`(view 嵌在 hosting 里, 链上没有 cell),
    ///   而 `guard ... else { return }` 是**静默**的, 不打任何日志 ⇒
    ///   「欠账从不上报」这件事在日志里完全不可见。
    ///   ⇒ 必须加 [V53-LINK] 探针: 命中打 ok=1, 未命中打 ok=0 + 链上类型。
    ///     没有这个探针, 下一个版本只能靠猜。
    func _v53ReportDebtToCell(_ debt: CGFloat) {
        struct _V53Link { static var n: UInt = 0; static var last: CFTimeInterval = 0 }
        let now = CACurrentMediaTime()
        let raw = superview
        let hit = findCell() as? SelfSizingCell
        _V53Link.n &+= 1
        if now - _V53Link.last > 0.5 {
            _V53Link.last = now
            var chain = ""
            var v: UIView? = raw
            var depth = 0
            while let cur = v, depth < 6 {
                // ★类型名必须用 `String(describing:)` 包整个**元类型**,
                //   不能写 `type(of: cur).(String(describing:))` ——
                //   `type(of:)` 返回的是元类型(Any.Type), Swift 在它后面
                //   接 `.` 会当成元类型成员访问, run#138 报
                //   `error: expected member name following '.'`(6703:52)。
                //   `String(describing: type(of: cur))` 才是正确形式。
                chain += "\(depth):\(String(describing: type(of: cur))) "
                v = cur.superview
                depth += 1
            }
            NSLog("[V53-LINK] ok=%d debt=%.1f depth=%d chain=%@",
                  hit == nil ? 0 : 1, Double(debt), depth, chain)
        }
        guard let cell = hit else { return }
        cell.v53NotePendingDebt(debt)
    }

    @objc private func handleInlineCodeTap(_ gesture: UITapGestureRecognizer) {
        guard gesture.state == .ended else { return }
        let point = gesture.location(in: self)
        let windowPoint = self.convert(point, to: nil)

        // Check if tap is inside an attachment view (code block, table, image, etc.)
        for subview in attachmentViews {
            if subview.frame.contains(point) {
                tapLogger.debug("[tap] hit attachment view at \(String(format: "%.0f,%.0f", point.x, point.y)) — ignored")
                return
            }
        }

        var fraction: CGFloat = 0
        let charIndex = layoutManager.characterIndex(
            for: point,
            in: textContainer,
            fractionOfDistanceBetweenInsertionPoints: &fraction
        )

        // Determine if the tap is actually over rendered text or in empty space.
        let isBeyondText = charIndex >= textStorage.length
        let isInGlyphRect: Bool
        if !isBeyondText {
            let glyphIndex = layoutManager.glyphIndexForCharacter(at: charIndex)
            let lineRect = layoutManager.lineFragmentUsedRect(forGlyphAt: glyphIndex, effectiveRange: nil)
            isInGlyphRect = lineRect.contains(point)
        } else {
            isInGlyphRect = false
        }
        let isBlankArea = isBeyondText || !isInGlyphRect

        tapLogger.debug("[tap] point=\(String(format: "%.0f,%.0f", point.x, point.y)) charIdx=\(charIndex) len=\(textStorage.length) fraction=\(String(format: "%.2f", fraction)) inGlyph=\(isInGlyphRect) isBlank=\(isBlankArea) hasOnTapBlank=\(onTapBlank != nil)")

        if isBlankArea {
            if let onTapBlank {
                tapLogger.debug("[tap] blank area → calling onTapBlank windowPt=\(String(format: "%.0f,%.0f", windowPoint.x, windowPoint.y))")
                onTapBlank(windowPoint)
            } else {
                tapLogger.debug("[tap] blank area but no onTapBlank handler")
            }
            return
        }

        // Inline code: copy it
        if let codeText = textStorage.attribute(.inlineCodeText, at: charIndex, effectiveRange: nil) as? String {
            tapLogger.debug("[tap] inline code → copy")
            UIPasteboard.general.string = codeText
            showCopiedFeedback(at: charIndex)
            return
        }

        // Link or plain text — don't intercept
        let isLink = textStorage.attribute(.link, at: charIndex, effectiveRange: nil) != nil
        tapLogger.debug("[tap] on text content (link=\(isLink)) — not handled")
    }

    private let tapLogger = AppLogger(category: "MarkdownTap")

    private func showCopiedFeedback(at charIndex: Int) {
        var effectiveRange = NSRange()
        guard textStorage.attribute(.inlineCodeText, at: charIndex, effectiveRange: &effectiveRange) != nil else { return }
        let glyphRange = layoutManager.glyphRange(forCharacterRange: effectiveRange, actualCharacterRange: nil)
        let rect = layoutManager.boundingRect(forGlyphRange: glyphRange, in: textContainer)

        let flash = UIView(frame: rect.insetBy(dx: -2, dy: -1))
        flash.backgroundColor = UIColor.systemBlue.withAlphaComponent(0.18)
        flash.layer.cornerRadius = 4
        flash.isUserInteractionEnabled = false
        addSubview(flash)

        // Show "Copied" toast near the code
        let toast = UILabel()
        toast.text = "Copied"
        toast.font = .systemFont(ofSize: 11, weight: .medium)
        toast.textColor = .white
        toast.backgroundColor = UIColor.black.withAlphaComponent(0.75)
        toast.textAlignment = .center
        toast.layer.cornerRadius = 4
        toast.clipsToBounds = true
        toast.sizeToFit()
        toast.frame.size.width += 12
        toast.frame.size.height += 4
        toast.center = CGPoint(x: rect.midX, y: rect.minY - toast.frame.height / 2 - 4)
        // Keep toast within text view bounds
        if toast.frame.minX < 0 { toast.frame.origin.x = 0 }
        if toast.frame.maxX > bounds.width { toast.frame.origin.x = bounds.width - toast.frame.width }
        toast.alpha = 0
        addSubview(toast)

        UIView.animate(withDuration: 0.15) { toast.alpha = 1 }
        UIView.animate(withDuration: 0.3, delay: 0.8, options: []) {
            flash.alpha = 0
            toast.alpha = 0
        } completion: { _ in
            flash.removeFromSuperview()
            toast.removeFromSuperview()
        }
    }

    // Allow code block UITextViews to handle horizontal pans.
    // The outer text view's panGestureRecognizer can intercept touches
    // even when isScrollEnabled=false; reject horizontal pans that
    // originate inside a scrollable code block subview.
    override func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
        if gestureRecognizer == self.panGestureRecognizer {
            let location = gestureRecognizer.location(in: self)
            // Check if touch is inside any code block UITextView subview
            for subview in attachmentViews {
                if subview.frame.contains(location) {
                    // [T-codeblock-hide-idle-scrollbars] Ask the code block's
                    // SCROLL VIEW what it can actually scroll.
                    //
                    // This used to look at `findCodeTextView(...).isScrollEnabled`,
                    // but that inner UITextView is created with
                    // `isScrollEnabled = false` on purpose ("scrollView handles
                    // scrolling"), so the condition was never true and the whole
                    // branch was dead — the outer view never yielded a pan.
                    //
                    // Yield only on the axis the block can really scroll, which
                    // is what keeps a fitted (non-scrolling) block from stealing
                    // the drag and making the message list feel stuck.
                    if let codeScroll = findCodeScrollView(in: subview) {
                        let vel = self.panGestureRecognizer.velocity(in: self)
                        let horizontal = abs(vel.x) > abs(vel.y)
                        // Usable height excludes the bottom contentInset, the
                        // same way syncScrollability measures it.
                        let usableH = codeScroll.bounds.height - codeScroll.contentInset.bottom
                        let canScrollH = codeScroll.contentSize.width > codeScroll.bounds.width + 0.5
                        let canScrollV = codeScroll.contentSize.height > usableH + 0.5
                        if (horizontal && canScrollH) || (!horizontal && canScrollV) {
                            return false
                        }
                    }
                }
            }
        }
        // Inline code tap / blank area tap: allow unless tapping a link or attachment view
        if gestureRecognizer === inlineCodeTapGesture {
            // Don't interfere with active text selection
            if let sel = selectedTextRange, !sel.isEmpty { return false }
            let point = gestureRecognizer.location(in: self)
            // Don't interfere with attachment views (code blocks, tables, images)
            for subview in attachmentViews {
                if subview.frame.contains(point) { return false }
            }
            let idx = layoutManager.characterIndex(for: point, in: textContainer, fractionOfDistanceBetweenInsertionPoints: nil)
            let isBeyondText = idx >= textStorage.length
            let isInGlyphRect: Bool
            if !isBeyondText {
                let gi = layoutManager.glyphIndexForCharacter(at: idx)
                let lineRect = layoutManager.lineFragmentUsedRect(forGlyphAt: gi, effectiveRange: nil)
                isInGlyphRect = lineRect.contains(point)
            } else {
                isInGlyphRect = false
            }
            let isBlankArea = isBeyondText || !isInGlyphRect
            // Blank area → allow if handler exists
            if isBlankArea { return onTapBlank != nil }
            // On a link → don't begin (UITextView handles it)
            if textStorage.attribute(.link, at: idx, effectiveRange: nil) != nil { return false }
            // On inline code → allow
            if textStorage.attribute(.inlineCodeText, at: idx, effectiveRange: nil) != nil { return true }
            // On plain text → don't intercept (let text selection work)
            return false
        }
        return super.gestureRecognizerShouldBegin(gestureRecognizer)
    }

    // Allow our tap gesture to coexist with other tap gestures (e.g. link taps),
    // but NOT with long-press or pan gestures used for text selection.
    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer) -> Bool {
        // [T-ios-text-selection-autoscroll-followthrough] The selection-drag
        // tracker is a pure observer — it must run alongside UIKit's selection
        // knobs and everything else, and never blocks another gesture.
        if gestureRecognizer === selectionDragTracker || otherGestureRecognizer === selectionDragTracker {
            return true
        }
        if gestureRecognizer === inlineCodeTapGesture {
            return otherGestureRecognizer is UITapGestureRecognizer
        }
        return false
    }

    // When the user is actively selecting text (selection range exists and is non-zero),
    // don't let our tap gesture interfere with the selection handles.
    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldRequireFailureOf otherGestureRecognizer: UIGestureRecognizer) -> Bool {
        if gestureRecognizer === inlineCodeTapGesture,
           otherGestureRecognizer is UILongPressGestureRecognizer {
            // [T-ios-inline-code-tap-blocked-by-selection-tracker] The
            // selection-drag tracker is a `minimumPressDuration = 0` long-press,
            // so it SUCCEEDS on touch-down and never fails. Requiring it to fail
            // (the blanket `is UILongPressGestureRecognizer` rule) permanently
            // blocked codeTap, so tapping inline code did nothing. Only require a
            // *real* long-press (text selection) to fail; never the tracker.
            if otherGestureRecognizer === selectionDragTracker { return false }
            return true  // a real long press must fail before our tap can begin
        }
        return false
    }

    /// [T-codeblock-hide-idle-scrollbars] The code block's own UIScrollView —
    /// the view that actually scrolls (the UITextView inside it is created with
    /// `isScrollEnabled = false`). Used by `gestureRecognizerShouldBegin` to
    /// decide whether yielding the pan would accomplish anything.
    private func findCodeScrollView(in view: UIView) -> UIScrollView? {
        for sub in view.subviews {
            if let sv = sub as? UIScrollView { return sv }
            if let found = findCodeScrollView(in: sub) { return found }
        }
        return nil
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override func canPerformAction(_ action: Selector, withSender sender: Any?) -> Bool {
        // Block edit-related actions since we're read-only; allow everything else
        // (select, copy, look up, share, Copy Markdown, etc.)
        let blocked: Set<String> = ["paste:", "cut:", "delete:", "_addShortcut:"]
        if blocked.contains(NSStringFromSelector(action)) {
            return false
        }
        // iOS 16: long-pressing inline NSTextAttachment objects that carry a
        // transparent placeholder UIImage (TableAttachment, CodeBlockAttachment,
        // MathAttachment, etc.) makes the system add "Copy Image" / "Save
        // Image" / "Share Image" entries to UIMenuController. The image is a
        // 1×1 transparent placeholder used so UIKit doesn't render a default
        // "?" glyph — copying it is meaningless. Filter the relevant
        // selectors so the menu only surfaces actions that work on the
        // underlying text. iOS 17+ uses UIEditMenuInteraction and doesn't
        // present these by default.
        let actionName = NSStringFromSelector(action)
        if actionName.localizedCaseInsensitiveContains("image") {
            return false
        }
        if action == #selector(copyMarkdown(_:))
            || action == #selector(copyRichText(_:))
            || action == #selector(copyScreenshotFromMenu(_:)) {
            return true
        }
        if action == #selector(searchCurrentChat(_:)) {
            return selectedRange.length > 0 && owningChatSearchLink != nil
        }
        if action == #selector(addSelectionToChatInput(_:)) {
            return selectedRange.length > 0
        }
        return super.canPerformAction(action, withSender: sender)
    }

    /// Append the currently-selected text to the active chat's input field
    /// via the `chatInputAppendRequested` notification. AIChatView listens
    /// and routes to `AIChatViewModel.appendToInputText`, which handles the
    /// `<existing> <selected> ` / `<selected> ` formatting.
    @objc private func searchCurrentChat(_ sender: Any?) {
        guard let range = selectedTextRange, let phrase = text(in: range),
              !phrase.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              let link = owningChatSearchLink, ChatSearchLink.allowed(link.sessionId) else { return }
        resignFirstResponder()
        link.selectedText = phrase
    }

    @objc func addSelectionToChatInput(_ sender: Any?) {
        guard selectedRange.length > 0,
              let range = Range(selectedRange, in: text) else { return }
        // [T-ios-inline-code-long-path-wrap] Strip the invisible spacers before
        // handing the text to the input bar, the same way `plainTextWithTables`
        // does for Copy / Read Selection. This path reads `text` directly, so it
        // would otherwise carry the ZWSPs that inline-code wrapping (and the CJK
        // emphasis pre-pass) inject into the rendered string.
        let snippet = String(text[range])
            .replacingOccurrences(of: "\u{200B}", with: "")
            .replacingOccurrences(of: "\u{200A}", with: "")
        NotificationCenter.default.post(
            name: .chatInputAppendRequested,
            object: nil,
            userInfo: ["text": snippet]
        )
        // Drop the selection / dismiss the edit menu so the user sees the
        // result land in the input. Mirrors the system Copy behaviour.
        resignFirstResponder()
    }

    /// Copies the raw Markdown source to the pasteboard.
    @objc func copyMarkdown(_ sender: Any?) {
        // [T-ios-math-copy-latex-delimiters] Normalize LaTeX delimiters to the
        // $...$ / $$...$$ form that most LaTeX editors expect. LLM output often
        // uses the \(...\) / \[...\] alternate delimiters which are valid LaTeX
        // but not recognized by many markdown renderers.
        var md = rawMarkdown
        md = md.replacingOccurrences(of: "\\(", with: "$")
        md = md.replacingOccurrences(of: "\\)", with: "$")
        md = md.replacingOccurrences(of: "\\[", with: "$$")
        md = md.replacingOccurrences(of: "\\]", with: "$$")
        UIPasteboard.general.string = md
    }

    /// Override the standard Copy so selections spanning tables include table
    /// cell text instead of a single space (the default attachment fallback).
    override func copy(_ sender: Any?) {
        let range = selectedRange.length > 0 ? selectedRange : NSRange(location: 0, length: attributedText.length)
        UIPasteboard.general.string = plainTextWithTables(in: range)
    }

    /// Invokes the Copy Screenshot closure plumbed through from SwiftUI.
    @objc func copyScreenshotFromMenu(_ sender: Any?) {
        onCopyScreenshot?()
    }

    // MARK: - [T-selection-menu-minis-tts] Minis TTS menu actions

    /// Read the WHOLE reply from the start via the Minis TTS stack
    /// (vm.readReplyFromStart). Plumbed from the cell bridge; nil while the
    /// reply is still streaming (would clash with live streaming TTS).
    var onReadAloud: (() -> Void)?
    /// Speak an arbitrary text snippet via the Minis TTS stack (vm.speakText).
    var onSpeakText: ((String) -> Void)?

    @objc func readReplyFromMenu(_ sender: Any?) {
        onReadAloud?()
    }

    @objc func readSelectionFromMenu(_ sender: Any?) {
        guard selectedRange.length > 0 else { return }
        // plainTextWithTables expands table/math attachments into speakable text.
        onSpeakText?(plainTextWithTables(in: selectedRange))
    }

    /// Copies the rendered rich text (RTF) to the pasteboard.
    @objc func copyRichText(_ sender: Any?) {
        let range = selectedRange.length > 0 ? selectedRange : NSRange(location: 0, length: attributedText.length)
        let subAttr = attributedText.attributedSubstring(from: range)
        if let rtfData = try? subAttr.data(from: NSRange(location: 0, length: subAttr.length),
                                           documentAttributes: [.documentType: NSAttributedString.DocumentType.rtf]) {
            UIPasteboard.general.setData(rtfData, forPasteboardType: "public.rtf")
        }
        // Also write plain-text fallback that includes table cell content (the
        // RTF substring's NSTextAttachment for tables collapses to a space when
        // pasted into plain-text targets).
        UIPasteboard.general.string = plainTextWithTables(in: range)
    }

    /// [T-ios-copy-full-scope] Whole-reply rich text.
    ///
    /// Separate from `copyRichText` rather than a parameter on it: that one is
    /// selection-aware by design (it backs the standard selection copy path and
    /// falls back to the full range only when nothing is selected). The "Copy
    /// Full Reply" submenu promises the entire reply regardless of what happens
    /// to be highlighted, so it must not consult `selectedRange` at all —
    /// reusing the old method would have silently copied just the selection
    /// whenever the long-press left one behind, which is the exact confusion
    /// this menu was restructured to remove.
    @objc func copyFullRichText(_ sender: Any?) {
        let full = NSRange(location: 0, length: attributedText.length)
        let subAttr = attributedText.attributedSubstring(from: full)
        if let rtfData = try? subAttr.data(from: NSRange(location: 0, length: subAttr.length),
                                           documentAttributes: [.documentType: NSAttributedString.DocumentType.rtf]) {
            UIPasteboard.general.setData(rtfData, forPasteboardType: "public.rtf")
        }
        // Plain-text fallback for targets that ignore RTF (same reason as
        // copyRichText: a table's NSTextAttachment collapses to a space).
        UIPasteboard.general.string = plainTextWithTables(in: full)
    }

    /// [T-ios-copy-full-scope] Whole reply as plain text: paragraph structure
    /// only, no markdown syntax.
    ///
    /// This is the RENDERED text, not `rawMarkdown` with the markup stripped.
    /// The distinction matters — the attributed string is what the user is
    /// looking at, so headings, list items and blockquotes arrive as the lines
    /// they appear to be, with no `#`, `-`, `**` or `>` to clean up. Tables and
    /// math still expand through `plainTextWithTables` (tab-separated cells,
    /// `$…$` for formulae) because dropping them entirely would lose content
    /// rather than formatting.
    @objc func copyFullPlainText(_ sender: Any?) {
        let full = NSRange(location: 0, length: attributedText.length)
        UIPasteboard.general.string = plainTextWithTables(in: full)
    }

    /// Returns the plain-text representation of `range`, expanding any
    /// `TableAttachment` runs into tab-separated cell text so multi-block
    /// selections that span a table preserve table content on copy.
    private func plainTextWithTables(in range: NSRange) -> String {
        let attr = attributedText ?? NSAttributedString()
        guard range.location >= 0, NSMaxRange(range) <= attr.length else {
            return attr.string
        }
        var out = ""
        attr.enumerateAttribute(.attachment, in: range, options: []) { value, subRange, _ in
            if let table = value as? TableAttachment {
                out += table.plainText()
            } else if let math = value as? MathAttachment {
                // [T-ios-math-copy-latex-delimiters] Emit LaTeX with $...$ / $$...$$.
                if math.isBlock {
                    out += "$$\(math.latex)$$"
                } else {
                    out += "$\(math.latex)$"
                }
            } else {
                out += (attr.string as NSString).substring(with: subRange)
            }
        }
        // [T-md-cjk-emphasis-pairs] Strip the invisible spacers the markdown
        // pre-pass injects to fix CommonMark flanking around CJK punctuation
        // (ZWSP now; hair space from the pre-2026-05 fixers may survive in
        // cached attributed strings) — they must not leak into the clipboard
        // or the TTS text.
        return out
            .replacingOccurrences(of: "\u{200B}", with: "")
            .replacingOccurrences(of: "\u{200A}", with: "")
    }

    override func buildMenu(with builder: UIMenuBuilder) {
        super.buildMenu(with: builder)
        // [T-selection-menu-minis-tts] Remove the SYSTEM speech menu ("Speak…"
        // / "Spell") — it reads with the OS voice, bypassing the Minis TTS
        // stack (provider voices, sanitizer, fail-over). Replaced below with
        // our own Read Selection / Read Reply entries.
        builder.remove(menu: .speech)
        // [T-ios-copy-full-scope] Scope first, format second.
        //
        // This menu is raised by a long-press that usually ALSO produces a
        // selection, and it sits beside "Read Selection" — so a top-level
        // "Copy Markdown" reads as "copy what I highlighted" when it actually
        // copies the whole reply. Putting the formats behind one "Copy Full
        // Reply" entry states the scope ONCE, in the item the user taps first,
        // and leaves the submenu free to talk only about format. It also keeps
        // the top level short: three format entries inline would crowd out
        // Add to Chat Input / the read-aloud pair.
        let copyFull = UIMenu(
            title: AppLocalized("Copy Full Reply"),
            image: UIImage(systemName: "doc.on.doc"),
            children: [
                UICommand(
                    title: AppLocalized("Copy as Markdown"),
                    image: UIImage(systemName: "text.quote"),
                    action: #selector(copyMarkdown(_:))
                ),
                UICommand(
                    title: AppLocalized("Copy as Rich Text"),
                    image: UIImage(systemName: "doc.richtext"),
                    action: #selector(copyFullRichText(_:))
                ),
                UICommand(
                    title: AppLocalized("Copy as Plain Text"),
                    image: UIImage(systemName: "text.alignleft"),
                    action: #selector(copyFullPlainText(_:))
                ),
            ]
        )
        var extras: [UIMenuElement] = [copyFull]
        if selectedRange.length > 0, owningChatSearchLink != nil {
            extras.append(UICommand(title: AppLocalized("Search Messages"), image: UIImage(systemName: "magnifyingglass"),
                                    action: #selector(searchCurrentChat(_:))))
        }
        if onCopyScreenshot != nil {
            extras.append(UICommand(
                title: AppLocalized("Copy Screenshot"),
                image: UIImage(systemName: "camera.viewfinder"),
                action: #selector(copyScreenshotFromMenu(_:))
            ))
        }
        // [T-selection-menu-minis-tts] Minis-owned read-aloud entries. "Read
        // Selection" speaks just the selected range; "Read from Start" replays
        // the whole reply — both through the in-app TTS stack.
        // Matching speaker glyph family so the two read-aloud entries read as
        // one feature: selection = plain speaker, whole reply = speaker+waves.
        if selectedRange.length > 0, onSpeakText != nil {
            extras.append(UICommand(
                title: AppLocalized("Read Selection"),
                image: UIImage(systemName: "speaker.wave.1"),
                action: #selector(readSelectionFromMenu(_:))
            ))
        }
        if onReadAloud != nil {
            extras.append(UICommand(
                title: AppLocalized("Read from Start"),
                image: UIImage(systemName: "speaker.wave.2"),
                action: #selector(readReplyFromMenu(_:))
            ))
        }
        let extrasMenu = UIMenu(title: "", options: .displayInline, children: extras)
        // insertSibling(afterMenu: .standardEdit) pushes successive inserts
        // toward the anchor — i.e. the LAST inserted sibling lands closest to
        // standardEdit. Insert the secondary copy commands first so the
        // high-frequency "Add to Chat Input" action ends up immediately after
        // the system Copy item.
        builder.insertSibling(extrasMenu, afterMenu: .standardEdit)
        if selectedRange.length > 0 {
            let addToInput = UIMenu(title: "", options: .displayInline, children: [
                UICommand(
                    title: AppLocalized("Add to Chat Input"),
                    image: UIImage(systemName: "text.insert"),
                    action: #selector(addSelectionToChatInput(_:))
                )
            ])
            builder.insertSibling(addToInput, afterMenu: .standardEdit)
        }
    }

    // MARK: Selection Dismissal

    /// Anchor character index for Shift+Click range selection.
    private var selectionAnchor: Int?

    /// Clear text selection on the first tap outside the selected range.
    ///
    /// By default, UITextView (isSelectable=true, isEditable=false) intercepts the
    /// first tap to manipulate the selection, so the outer SwiftUI .onTapGesture
    /// never fires — the user has to tap twice to dismiss the selection and trigger
    /// the parent's tap handler. This override detects a tap outside the current
    /// selection and immediately clears it, then lets the touch propagate normally
    /// so the parent view responds on the same tap.
    ///
    /// When Shift is held (external keyboard), extends the selection from the
    /// anchor to the tap point.
    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) {
        guard let touch = touches.first else {
            super.touchesBegan(touches, with: event)
            return
        }

        let point = touch.location(in: self)
        let glyphIndex = layoutManager.glyphIndex(for: point, in: textContainer, fractionOfDistanceThroughGlyph: nil)
        let charIndex = layoutManager.characterIndexForGlyph(at: glyphIndex)
        let isShift = event?.modifierFlags.contains(.shift) == true

        // Tap on a link: always let UITextView handle it so the link-interaction
        // path (primaryActionFor / shouldInteractWith) fires. Otherwise a stale
        // selection from a prior interaction (which survives until SwiftUI
        // recycles the view) would cause the selection-handling branch below to
        // swallow the touch and the link would silently no-op.
        if !isShift,
           charIndex < textStorage.length,
           textStorage.attribute(.link, at: charIndex, effectiveRange: nil) != nil {
            super.touchesBegan(touches, with: event)
            return
        }

        // Shift+click: extend selection from anchor to clicked position.
        if isShift {
            let anchor = selectionAnchor ?? selectedRange.location
            let newStart = min(anchor, charIndex)
            let newEnd = max(anchor, charIndex)
            selectedRange = NSRange(location: newStart, length: newEnd - newStart)
            // Keep the original anchor so further Shift+clicks extend from the same point.
            if selectionAnchor == nil { selectionAnchor = anchor }
            return
        }

        // Non-shift click resets the anchor.
        selectionAnchor = nil

        let sel = selectedRange
        guard sel.length > 0 else {
            super.touchesBegan(touches, with: event)
            return
        }

        // If the tap lands inside or at the edge of the selected range, let UITextView
        // handle it normally (the user may be tapping or dragging a selection handle).
        let selEnd = sel.location + sel.length
        let isInOrAtEdge = NSLocationInRange(charIndex, sel) || charIndex == selEnd

        if isInOrAtEdge {
            super.touchesBegan(touches, with: event)
            return
        }

        // Also check if the touch point is geometrically close to a selection handle.
        let selGlyphRange = layoutManager.glyphRange(forCharacterRange: sel, actualCharacterRange: nil)
        let selRect = layoutManager.boundingRect(forGlyphRange: selGlyphRange, in: textContainer)
        let handleMargin: CGFloat = 44
        if selRect.insetBy(dx: -handleMargin, dy: -handleMargin).contains(point) {
            super.touchesBegan(touches, with: event)
            return
        }

        // Tap is outside the selection — clear it immediately so this single tap
        // also propagates to the parent SwiftUI view as expected.
        selectedRange = NSRange(location: charIndex, length: 0)
        resignFirstResponder()
        // Do NOT call super: we've already cleared the selection and we want the
        // touch to fall through to the scroll view / SwiftUI gesture recognizers.
    }

    // MARK: Attachment Views

    /// Remove all attachment subviews and clear tracking state.
    /// Called when SwiftUI recycles this view for a different message.
    func clearAllAttachmentViews() {
        for view in attachmentViews { view.removeFromSuperview() }
        attachmentViews.removeAll()
        attachmentViewMap.removeAll()
        codeBlockViewCache.removeAll()
        // Reset dedupe fingerprint so the next updateAttachmentViews fully runs.
        lastUAVStorageLen = -1
        lastUAVWidth = -1
        lastUAVViewCount = -1
        // [T-ios-refresh-teardown-guard] Also drop the refresh fingerprint. The
        // `!attachmentViewMap.isEmpty` term already makes the in-place path
        // unreachable right after this call, but clearing it here keeps the
        // invariant explicit: a cleared view set never counts as "same
        // content", whichever site did the clearing.
        lastRefreshStorageLen = -1
        lastRefreshWidth = -1
    }

    /// [issue #117-4] Exact on-screen origin for an INLINE attachment overlay.
    ///
    /// `boundingRect(forGlyphRange:)` reports the glyph's LINE rect vertically:
    /// x/width are the glyph's own, but y/height describe the whole line
    /// fragment. Block attachments own their line, so the two coincide and
    /// nobody noticed — but an inline formula shares its line with text, and
    /// pinning its overlay at the line's top floats it above where TextKit
    /// actually typeset it. The gap is the line's ascent minus the formula's
    /// own height, so SMALL formulas float MOST (measured ≈13pt for `x` inside
    /// a quote block, versus ≈7pt for `x²`) — the "some formulas look higher
    /// than others" report.
    ///
    /// Rebuild the rect from the glyph origin instead. `location(forGlyphAt:)`
    /// returns the glyph's origin ON the baseline, relative to its line
    /// fragment, so baseline_y = lineFragment.minY + glyphLocation.y, and the
    /// attachment's top edge is that baseline minus (bounds.origin.y + height)
    /// — the same geometry TextKit itself uses when it draws an attachment.
    ///
    /// Returns nil when the caller should keep using `boundingRect` (block
    /// attachments, or a layout state too raw to trust).
    private func inlineAttachmentOrigin(
        for attachment: NSTextAttachment,
        characterRange range: NSRange,
        glyphRange: NSRange,
        layoutManager: NSLayoutManager
    ) -> CGPoint? {
        guard let mathAttach = attachment as? MathAttachment, !mathAttach.isBlock else { return nil }
        guard glyphRange.length > 0 else { return nil }
        let glyphIndex = glyphRange.location
        let lineFragment = layoutManager.lineFragmentRect(forGlyphAt: glyphIndex, effectiveRange: nil)
        guard lineFragment.height > 0 else { return nil }
        let glyphLocation = layoutManager.location(forGlyphAt: glyphIndex)
        let bounds = mathAttach.attachmentBounds(
            for: self.textContainer,
            proposedLineFragment: lineFragment,
            glyphPosition: glyphLocation,
            characterIndex: range.location
        )
        guard bounds.height > 0 else { return nil }
        // Vertical geometry, measured on-device (log [MathPos]/[MathBase],
        // 4 formulas × 17.49pt): for an ATTACHMENT glyph,
        // `location(forGlyphAt:)` does NOT return the text baseline the way it
        // does for a normal glyph — it returns the attachment's TOP-OF-ASCENT,
        // i.e. `baseline − bounds.origin.y` (bounds.origin.y is ≤0 for a
        // formula that descends below the baseline). Confirmed by the
        // invariant: `glyphLoc.y + bounds.origin.y` came out at exactly
        // 16.653 for all four formulas — one shared baseline — while
        // glyphLoc.y itself ranged 17.0–23.1.
        //
        // Hence the attachment's top edge is simply:
        //     top = glyphLoc.y − height
        // and the baseline lands `-bounds.origin.y` up from the image bottom,
        // which is exactly the descent captured at render time. Reading the
        // top directly also means we do NOT have to re-enter
        // `attachmentBounds` for the y (TextKit has already applied it).
        // `lineFragmentRect` / `location(forGlyphAt:)` are TEXT CONTAINER
        // coordinates; view frames are VIEW coordinates. UITextView offsets the
        // container by `textContainerInset` (this view sets top: 4 — the
        // T-dot-clip fix at init). `boundingRect(forGlyphRange:)`, which the
        // non-math attachments still use, comes back already offset, which is
        // why nothing needed this before; the glyph-level APIs do not.
        // Omitting it put every inline formula exactly 4pt too high — the
        // residual that survived the first pass of this fix.
        return CGPoint(
            x: lineFragment.minX + glyphLocation.x + bounds.origin.x + textContainerInset.left,
            y: lineFragment.minY + glyphLocation.y - bounds.height + textContainerInset.top
        )
    }

    func updateAttachmentViews() {
        // [AttachHotPath] Dedupe: when nothing relevant changed since the last
        // successful call AND the existing view map already covers every
        // attachment in storage, there is nothing to do — every branch in the
        // enumeration below would land in `reuse` and just re-set the same
        // frame. This skip eliminates the redundant 2nd/3rd UAV call per
        // BIG-CELL onscreen (window=nil → window-set chain that SwiftUI
        // UIHostingConfiguration triggers on cell reuse).
        if let storage = self.textStorage as? NSTextStorage,
           storage.length == lastUAVStorageLen,
           abs(self.textContainer.size.width - lastUAVWidth) < 0.5,
           !attachmentViewMap.isEmpty,
           attachmentViewMap.count == lastUAVViewCount {
            // Verify every attachment in storage is in the map, AND that
            // each TableAttachment's contentGeneration matches what we saw
            // at the last successful UAV pass.
            // [TableDedupBug] During streaming, a TableAttachment occupies a
            // single character in the attributed string; rows grow via
            // `update()` which mutates the attachment in place (object
            // identity preserved) but does NOT change `storage.length`.
            // The previous fingerprint (storageLen + width + viewCount) was
            // therefore satisfied on every streamed token, causing
            // `updateAttachmentViews` to return early without rebuilding
            // the TableScrollView. Visible symptom: the table cell stays
            // pinned at its first-row rendering even as cell height grows
            // to accommodate later rows the layout manager already knows
            // about — the "table is mostly empty space" report.
            var allMapped = true
            var currentTableGenSum: UInt64 = 0
            storage.enumerateAttribute(.attachment, in: NSRange(location: 0, length: storage.length), options: []) { v, _, stop in
                guard let att = v as? NSTextAttachment else { return }
                if attachmentViewMap[ObjectIdentifier(att)] == nil {
                    allMapped = false
                    stop.pointee = true
                }
                if let table = v as? TableAttachment {
                    currentTableGenSum &+= table.contentGeneration
                }
            }
            if allMapped && currentTableGenSum == lastUAVTableGenSum {
                AppLogger(category: "AttachHotPath").info("[UAV][SKIP-DEDUPE] storageLen=\(storage.length) tcW=\(String(format: "%.0f", self.textContainer.size.width)) views=\(self.attachmentViewMap.count) tableGen=\(currentTableGenSum) — fingerprint match, nothing to do")
                return
            }
        }
        // [AttachHotPath] One log per call. If imageAttachmentCount > 0, this
        // is in the hot path during streaming.
        let imageAttachmentCount: Int = {
            guard let storage = self.textStorage as? NSTextStorage else { return 0 }
            var n = 0
            storage.enumerateAttribute(.attachment, in: NSRange(location: 0, length: storage.length), options: []) { v, _, _ in
                if v is ImageAttachment { n += 1 }
            }
            return n
        }()
        if imageAttachmentCount > 0 {
            AppLogger(category: "AttachHotPath").info("[UAV] enter imgAttach=\(imageAttachmentCount) prevViews=\(self.attachmentViews.count) tcW=\(String(format: "%.0f", self.textContainer.size.width))")
        }
        let previousViewMap = attachmentViewMap
        var newViews: [UIView] = []
        var newViewMap: [ObjectIdentifier: UIView] = [:]
        var reusedIds: Set<ObjectIdentifier> = []

        guard let textStorage = self.textStorage as? NSTextStorage,
              let layoutManager = self.layoutManager as? MinisLayoutManager else {
            for view in attachmentViews { view.removeFromSuperview() }
            attachmentViews.removeAll()
            attachmentViewMap.removeAll()
            lastUAVStorageLen = -1
            lastUAVWidth = -1
            lastUAVViewCount = -1
            return
        }

        let fullRange = NSRange(location: 0, length: textStorage.length)
        // [IOS15-FIX] Clamp the text-container width to a sane value. During
        // SwiftUI's recursive layout passes on iOS 15 textContainer.size.width is
        // transiently bogus (895 / 1382 / 1e7); using it to size/position
        // attachment views mis-aligns every image/table in the message body. The
        // text view can never be wider than its collection-view cell, so clamp.
        let cvContentWidthUAV = (findCollectionView()?.bounds.width ?? 0)
        let rawContainerWidth = self.textContainer.size.width
        // [IOS15-FIX v17] 同样钳到 cvW-32 与渲染端一致 (原钳 cvW=390 仍比渲染宽 358 大 9%,
        // attachment 高度按 390 算 → 在 358 里放不下 → 衔接错位/重叠)。
        let capW15UAV = cvContentWidthUAV > 33 ? cvContentWidthUAV - 32 : cvContentWidthUAV
        let containerWidth = capW15UAV > 1 ? min(rawContainerWidth, capW15UAV) : rawContainerWidth

        // Ensure TextKit has laid out all glyphs including trailing attachments.
        // UIKit may have clamped textContainer height to the current bounds, which
        // causes glyphs beyond that height to have zero bounding rects. Temporarily
        // expand to infinite height for both ensureLayout and boundingRect queries.
        let savedContainerHeight = self.textContainer.size.height
        // [V54-C] 只在**真的可能有容器外内容**时才做哨兵往返。
        //
        // 装机日志(minis-2026-10-04 5.log, 08:27:17 → 08:30:28)铁证:
        //   [V38C] probe-height 1.7976931348623157e80 -> 2000
        //   short-circuited setSize: size=358.0x2000.0  × 314, 跨 251 个 tick
        //   totalShortCircuits 累计 10945, WARN 597 条, 持续整整 3 分钟
        //
        // 1.79e80 就是 `CGFloat.greatestFiniteMagnitude` 的实际位模式 —— 这两
        // 个赋值点每帧 layoutSubviews 都执行, 于是每帧一对 setSize, 每次都
        // 让 CoreText 在 358x2000 上真排一遍版。251 帧 ≈ 502 次全量排版
        // ⇒ 主线程吃满 ⇒「滑动像掉帧」「终端框永远卡画面」。
        // (第二处/第三处哨兵点见 layoutSubviews 与 updateUIView。)
        // [V56-A] 哨兵判据 v1: 与 UIKit 钳位口径对齐
        //
        // v54 写下的 `_need + 2 > savedContainerHeight` **恒为真**:
        // `_need` 是 usedRect(内容排版高), `savedContainerHeight` 是 UIKit
        // 按**这个排版结果**钳回去的容器高 —— 后者总是「刚好装得下」,
        // 于是「内容高 + 2 > 容器高」永远成立 ⇒ 每帧设哨兵。
        // ✔ 但要注意: 这条支路**不是掉帧元凶**(见函数 docstring 纠正一),
        //   它的成本是被 guard 短路掉的一次函数调用, 不是排版。
        //   仍要修, 因为它让「已解开约束」这个状态无法被稳定观测。
        //
        // 口径: 只有「UIKit 此刻真的会把容器钳到装不下内容」才解约束,
        // 即 容器高 + 2 <= 内容高。稳态 tcH == usedH ⇒ 为假 ⇒ 零 setSize。
        //
        // 附件探测**必须**用项目里已编译验证过的写法:
        //   `textStorage as? NSTextStorage` + `enumerateAttribute(.attachment,…)`
        //   —— 照 v46 的形式抄。v49 教训: 我第一版写的是
        //   `NSTextStorage.attached(…)`, 全项目从未用过, 注入与断言全绿
        //   (断言只看子串存在性), 编译期才炸。
        // ⇒ 纪律 48: **判据里用到的每个 API 都必须在本项目里被引用过**。
        var _v56attN = 0
        if let _v56St = textStorage as? NSTextStorage {
            _v56St.enumerateAttribute(
                .attachment,
                in: NSRange(location: 0, length: _v56St.length),
                options: []) { _v, _, _ in
                if _v as? NSTextAttachment != nil { _v56attN += 1 }
            }
        }
        let _v56usedH1 = layoutManager.usedRect(for: textContainer).height
        let _v54needProbe: Bool = _v56attN > 0
            && savedContainerHeight + 2 <= _v56usedH1
        var _v54probeApplied = false
        if _v54needProbe, savedContainerHeight < CGFloat.greatestFiniteMagnitude {
            self.textContainer.size.height = CGFloat.greatestFiniteMagnitude
            _v54probeApplied = true
        }
        // [T-attachment-zero-origin 2026-05-23] Invalidate glyph properties
        // (not just layout) for the full range before ensureLayout. Otherwise
        // TextKit retains stale glyphProp=controlCharacter cached during an
        // earlier zero/narrow textContainer pass, leaving attachment glyphs
        // with `boundingRect.origin == .zero` even after layout settles — the
        // attachment view then gets pinned at (0,0) overlaying the cell's
        // first text line. Reproducible on iPhone 15 Pro Max (tcW=370);
        // iPad (tcW=900) escapes because its width never narrowed enough
        // to trip the controlCharacter fallback. Pairs with the explicit
        // `view.frame.origin = boundingRect.origin` write below.
        layoutManager.invalidateGlyphs(forCharacterRange: fullRange, changeInLength: 0, actualCharacterRange: nil)
        layoutManager.ensureLayout(forCharacterRange: fullRange)
        // NOTE: we restore savedContainerHeight AFTER enumeration, not here

        textStorage.enumerateAttribute(.attachment, in: fullRange, options: []) { value, range, _ in
            guard let attachment = value as? NSTextAttachment else { return }
            let glyphRange = layoutManager.glyphRange(forCharacterRange: range, actualCharacterRange: nil)
            var boundingRect = layoutManager.boundingRect(forGlyphRange: glyphRange, in: self.textContainer)
            let existingView = previousViewMap[ObjectIdentifier(attachment)]
            // TextKit may return zero-width rects when layout is invalidated but
            // not yet recalculated (e.g. during refreshAttachmentViews after an
            // async image load). Fall back to the text container width so
            // attachment views are created at a usable size.
            if boundingRect.width < 1 || (containerWidth > 0 && boundingRect.width > containerWidth) {
                boundingRect.size.width = containerWidth
            }
            // [issue #117-4] Inline formulas: replace the line-level y with the
            // glyph-derived one (see inlineAttachmentOrigin). nil for every
            // other attachment kind, which keeps their existing behaviour.
            let inlineOrigin = self.inlineAttachmentOrigin(
                for: attachment, characterRange: range,
                glyphRange: glyphRange, layoutManager: layoutManager)

            let attachId = ObjectIdentifier(attachment)
            let view: UIView

            // For attachments that are cached (same object identity), reuse existing UIView
            // — but discard stale placeholders if the attachment has since loaded its content.
            if let existingView = previousViewMap[attachId] {
                var stale = false
                if let imageAttach = attachment as? ImageAttachment {
                    // File was rewritten since last load — force a rebuild
                    // so the new bitmap reaches the UIImageView inside.
                    if imageAttach.needsViewRebuild {
                        AppLogger(category: "AttachHotPath").info("[IMG][UAV] STALE-needsRebuild src=\(ImageAttachment.shortSrc(imageAttach.source)) ptr=\(attachId.hashValue & 0xFFFFFF)")
                        stale = true
                        imageAttach.needsViewRebuild = false
                    }
                    // Only (re-)arm onLoad and kick loading if the image isn't
                    // loaded yet. Otherwise a `NativeMediaImageCache` hit inside
                    // `beginLoadingIfNeeded` could fire `onLoad` synchronously
                    // and recurse back into `refreshAttachmentViews` during
                    // `updateAttachmentViews`. [AttachHang defensive guard]
                    if imageAttach.loadedImage == nil {
                        imageAttach.onLoad = { [weak self] in
                            DispatchQueue.main.async { self?.refreshAttachmentViews() }
                        }
                        imageAttach.beginLoadingIfNeeded()
                    } else if !stale {
                        // [T-img-placeholder-stuck-diag] The reported case: the
                        // bitmap IS loaded and the existing view is reused as-is
                        // (`stale == false`), so nothing rebuilds the subview. If
                        // that view was built while the image was still missing,
                        // it is a placeholder and stays one — height correct,
                        // content blank. Logged so a repro shows whether the
                        // reuse actually kept a placeholder view.
                        AppLogger(category: "AttachHotPath")
                            .info("[IMG][REUSE-LOADED] src=\(ImageAttachment.shortSrc(imageAttach.source)) ptr=\(attachId.hashValue & 0xFFFFFF) — image present, view NOT rebuilt")
                        imageAttach.onLoad = nil
                    } else {
                        // Clear any stale onLoad so a later invalidation path
                        // doesn't surface a synchronous refresh from an earlier
                        // incarnation of this attachment view.
                        imageAttach.onLoad = nil
                    }
                    if !stale && imageAttach.loadedImage != nil {
                        let hasImageView = existingView.subviews.contains(where: { $0 is UIImageView || ($0.subviews.contains(where: { $0 is UIImageView })) })
                        if !hasImageView {
                            AppLogger(category: "AttachHotPath").info("[IMG][UAV] STALE-placeholderToLoaded src=\(ImageAttachment.shortSrc(imageAttach.source)) ptr=\(attachId.hashValue & 0xFFFFFF) — replacing placeholder with image view")
                            stale = true
                        }
                    }
                } else if let videoAttach = attachment as? VideoAttachment {
                    videoAttach.onLoad = { [weak self] in
                        DispatchQueue.main.async { self?.refreshAttachmentViews() }
                    }
                    videoAttach.beginLoadingIfNeeded()
                    if videoAttach.thumbnail != nil {
                        stale = !existingView.subviews.contains(where: { $0 is UIImageView || ($0.subviews.contains(where: { $0 is UIImageView })) })
                    }
                } else if let mathAttach = attachment as? MathAttachment {
                    // [T-ios-math-invisible-dark-mode] The bitmap was dropped
                    // for a light/dark flip, so the overlay built from it holds
                    // the old (now invisible) glyph color. Must be checked
                    // BEFORE `beginRenderingIfNeeded` re-renders: once the new
                    // image lands, the `renderedImage != nil` branch below sees
                    // an existing UIImageView and concludes the view is fine.
                    if mathAttach.needsViewRebuild {
                        stale = true
                        mathAttach.needsViewRebuild = false
                    }
                    mathAttach.onLoad = { [weak self] in
                        self?.scheduleCoalescedMathRefresh()
                    }
                    mathAttach.beginRenderingIfNeeded()
                    if !stale, mathAttach.renderedImage != nil {
                        stale = !existingView.subviews.contains(where: { $0 is UIImageView || ($0.subviews.contains(where: { $0 is UIImageView })) })
                    }
                } else if let codeBlock = attachment as? CodeBlockAttachment {
                    // Code block with same object identity (content unchanged) — just track for future reuse
                    codeBlockViewCache[codeBlock.blockIndex] = existingView
                } else if let tableAttach = attachment as? TableAttachment {
                    // In-place content update during streaming markdown: the
                    // TableAttachment object identity is preserved (so the
                    // SelectableMarkdownView fast-path stays alive) but the
                    // rendered TableScrollView still holds the old rows.
                    // Force a rebuild so the user sees the new content.
                    //
                    // [T-ios-table-hscroll-stream-interrupt] EXCEPT while the
                    // user is actively scrolling THIS table horizontally.
                    // A rebuild removes the live TableScrollView from the
                    // hierarchy, which cancels the in-flight pan gesture —
                    // preservedScrollOffset keeps the position but not the
                    // gesture, so during streaming every chunk killed the drag
                    // after a few points. Defer instead: leave
                    // needsViewRebuild pending for the next streaming pass and
                    // arm a one-shot end-of-interaction callback so the
                    // rebuild still lands if the stream finishes mid-drag.
                    let liveScroll = TableAttachment.tableScrollView(in: existingView)
                    let sizeMismatch = abs(existingView.frame.size.height - boundingRect.height) > 1
                        || abs(existingView.frame.size.width - boundingRect.width) > 1
                    if let liveScroll,
                       liveScroll.isTracking || liveScroll.isDragging || liveScroll.isDecelerating {
                        if tableAttach.needsViewRebuild || sizeMismatch {
                            liveScroll.onInteractionEnded = { [weak self] in
                                DispatchQueue.main.async { self?.refreshAttachmentViews() }
                            }
                        }
                        // stale stays false — reuse the live view this pass.
                    } else if tableAttach.needsViewRebuild {
                        stale = true
                        tableAttach.needsViewRebuild = false
                    } else if sizeMismatch {
                        // [TableFrameFix] Even when `needsViewRebuild` is
                        // false (because the previous stale path already
                        // consumed it), the cached TableScrollView's inner
                        // stack/cells are sized against an out-of-date
                        // (typically smaller) layout. Trigger a rebuild
                        // whenever the existing view's size disagrees with
                        // the typesetter's boundingRect.
                        stale = true
                    }
                }

                if stale {
                    // Content loaded since last render — recreate the view
                    existingView.removeFromSuperview()
                    if let imageAttach = attachment as? ImageAttachment {
                        AppLogger(category: "AttachHotPath").info("[IMG][UAV] RECREATE src=\(ImageAttachment.shortSrc(imageAttach.source)) ptr=\(attachId.hashValue & 0xFFFFFF) — same attachment, but stale view → makeView")
                        view = imageAttach.makeView(width: boundingRect.width)
                    } else if let videoAttach = attachment as? VideoAttachment {
                        view = videoAttach.makeView(width: boundingRect.width)
                    } else if let mathAttach = attachment as? MathAttachment {
                        view = mathAttach.makeView(width: boundingRect.width)
                    } else if let tableAttach = attachment as? TableAttachment {
                        // Belt-and-suspenders capture of the live position
                        // right before teardown (onUserScroll normally keeps
                        // preservedScrollOffset current). Only when x > 0 —
                        // a transient 0 here (restore not yet applied) must
                        // not clobber the user's real preserved position.
                        if let oldScroll = TableAttachment.tableScrollView(in: existingView),
                           oldScroll.contentOffset.x > 0 {
                            tableAttach.preservedScrollOffset = oldScroll.contentOffset
                        }
                        // Re-wire onOpenURL on the new view (mirrors the new-attachment branch below).
                        tableAttach.onOpenURL = { [weak self] url in
                            if let coordinator = self?.delegate as? SelectableMarkdownView.Coordinator,
                               let openURL = coordinator.openURL {
                                openURL(url)
                            } else {
                                UIApplication.shared.open(url)
                            }
                        }
                        view = tableAttach.makeView(width: boundingRect.width)
                    } else {
                        view = existingView
                    }
                } else {
                    // Reuse: just update position and size
                    if let imageAttach = attachment as? ImageAttachment {
                        AppLogger(category: "AttachHotPath").info("[IMG][UAV] REUSE src=\(ImageAttachment.shortSrc(imageAttach.source)) ptr=\(attachId.hashValue & 0xFFFFFF) — view kept, only frame updated")
                    }
                    view = existingView
                }
                reusedIds.insert(attachId)
                view.frame = CGRect(origin: inlineOrigin ?? boundingRect.origin, size: view.frame.size)
            } else if let codeBlock = attachment as? CodeBlockAttachment {
                // New attachment object (content changed or first time).
                // Try to reuse the previous view at the same index via updateExistingView.
                if let previousView = codeBlockViewCache[codeBlock.blockIndex] {
                    codeBlock.updateExistingView(previousView)
                    view = previousView
                    // Trust the height computed by updateExistingView from the
                    // real code content. TextKit's boundingRect can be stale
                    // (glyph layout cached against a clamped textContainer
                    // height) and would otherwise collapse the view to the
                    // previous, smaller size.
                    view.frame = CGRect(
                        origin: boundingRect.origin,
                        size: CGSize(width: boundingRect.width, height: view.frame.size.height)
                    )
                } else {
                    view = codeBlock.makeView(width: boundingRect.width)
                }
                codeBlockViewCache[codeBlock.blockIndex] = view
            } else if let table = attachment as? TableAttachment {
                // Re-wire every render: the prior closure may have captured a
                // since-deallocated coordinator (`[weak self] → nil`), in which
                // case taps fell through to UIApplication.open and minis://
                // links failed silently. Closure assignment is cheap.
                table.onOpenURL = { [weak self] url in
                    if let coordinator = self?.delegate as? SelectableMarkdownView.Coordinator,
                       let openURL = coordinator.openURL {
                        openURL(url)
                    } else {
                        UIApplication.shared.open(url)
                    }
                }
                view = table.makeView(width: boundingRect.width)
            } else if let thematicBreak = attachment as? ThematicBreakAttachment {
                view = thematicBreak.makeView(width: boundingRect.width)
            } else if let imageAttach = attachment as? ImageAttachment {
                AppLogger(category: "AttachHotPath").info("[IMG][UAV] NEW src=\(ImageAttachment.shortSrc(imageAttach.source)) ptr=\(attachId.hashValue & 0xFFFFFF) — no previous view (first render OR ObjectIdentifier changed) → makeView")
                // Same guard as the reused-attachment branch above: only arm
                // onLoad when the image isn't already loaded, so a memory-cache
                // hit during beginLoadingIfNeeded can't synchronously recurse
                // into refreshAttachmentViews. [AttachHang defensive guard]
                if imageAttach.loadedImage == nil {
                    imageAttach.onLoad = { [weak self] in
                        DispatchQueue.main.async { self?.refreshAttachmentViews() }
                    }
                    imageAttach.beginLoadingIfNeeded()
                } else {
                    imageAttach.onLoad = nil
                }
                view = imageAttach.makeView(width: boundingRect.width)
            } else if let videoAttach = attachment as? VideoAttachment {
                videoAttach.onLoad = { [weak self] in
                    DispatchQueue.main.async { self?.refreshAttachmentViews() }
                }
                videoAttach.beginLoadingIfNeeded()
                view = videoAttach.makeView(width: boundingRect.width)
            } else if let audioAttach = attachment as? AudioAttachment {
                view = audioAttach.makeView(width: boundingRect.width)
            } else if let mathAttach = attachment as? MathAttachment {
                mathAttach.onLoad = { [weak self] in
                    self?.scheduleCoalescedMathRefresh()
                }
                mathAttach.beginRenderingIfNeeded()
                view = mathAttach.makeView(width: boundingRect.width)
            } else {
                return
            }

            // [T-attachment-zero-origin 2026-05-23] Per-attachment retry: even
            // after the up-front invalidateGlyphs(fullRange), TextKit can still
            // return boundingRect.origin == .zero on the first query for an
            // attachment glyph in a narrow textContainer (iPhone tcW≈370 +
            // CJK paragraph). The diagnostic experiment showed a SECOND
            // invalidate+ensureLayout consistently returns the real origin
            // (e.g. (0, 99.4, 369x254)). Pinning a fresh attachment view at
            // (0,0) overlays the cell's first text line, and the
            // layoutSubviews fallback (line ~4677) refuses to move it
            // because both the cached origin and boundingRect.origin are
            // zero — so the only chance to land it correctly is right here.
            // [issue #117-4] Re-derive the inline origin after a retry: the
            // retry re-runs layout, so the value computed before it describes
            // a superseded glyph position.
            var resolvedInlineOrigin = inlineOrigin
            if boundingRect.origin == .zero {
                layoutManager.invalidateGlyphs(forCharacterRange: range, changeInLength: 0, actualCharacterRange: nil)
                layoutManager.ensureLayout(forCharacterRange: NSRange(location: 0, length: textStorage.length))
                let retryGlyphRange = layoutManager.glyphRange(forCharacterRange: range, actualCharacterRange: nil)
                let retry = layoutManager.boundingRect(forGlyphRange: retryGlyphRange, in: self.textContainer)
                if retry.origin != .zero {
                    boundingRect = retry
                    resolvedInlineOrigin = self.inlineAttachmentOrigin(
                        for: attachment, characterRange: range,
                        glyphRange: retryGlyphRange, layoutManager: layoutManager)
                }
            }
            view.frame.origin = resolvedInlineOrigin ?? boundingRect.origin
            if view.superview !== self {
                self.addSubview(view)
            }
            newViews.append(view)
            newViewMap[attachId] = view
        }

        // Remove views that are no longer present.
        // Views reused via codeBlockViewCache may appear under a new ObjectIdentifier
        // (content changed → new attachment), so also check newViewMap.values before removing.
        let newViewSet = Set(newViewMap.values.map { ObjectIdentifier($0) })
        for (id, view) in previousViewMap where !reusedIds.contains(id) && newViewMap[id] == nil {
            if newViewSet.contains(ObjectIdentifier(view)) { continue }
            view.removeFromSuperview()
        }

        // Restore textContainer height after all boundingRect queries are done.
        // Only when it actually changed — see layoutSubviews for why we avoid
        // redundant setSize: calls.
        // [V54-C] 并且只在**本帧真的设过哨兵**时才恢复。没设哨兵的帧恢复它
        // 是纯浪费: 一次 setSize = 一次 CoreText 全量排版。
        if _v54probeApplied, self.textContainer.size.height != savedContainerHeight {
            self.textContainer.size.height = savedContainerHeight
        }

        attachmentViews = newViews
        attachmentViewMap = newViewMap
        // [AttachHotPath] Refresh dedupe fingerprint so the next UAV call
        // can short-circuit when storage / width / view count are unchanged.
        if let storage = self.textStorage as? NSTextStorage {
            lastUAVStorageLen = storage.length
            // [TableDedupBug] Snapshot the current sum of TableAttachment
            // contentGeneration so the next dedupe check can detect a
            // streaming `update()` that didn't change storage.length.
            var sum: UInt64 = 0
            storage.enumerateAttribute(.attachment, in: NSRange(location: 0, length: storage.length), options: []) { v, _, _ in
                if let table = v as? TableAttachment { sum &+= table.contentGeneration }
            }
            lastUAVTableGenSum = sum
        }
        lastUAVWidth = self.textContainer.size.width
        lastUAVViewCount = newViewMap.count
        // Force redraw so blockquote bars are painted with correct attachment
        // exclusion rects. draw() may fire before attachmentViews are populated,
        // causing bars to overlap tables on initial layout.
        setNeedsDisplay()
        #if DEBUG
        // [T-attachment-zero-origin] Capture immediately after attachment views
        // have been rebuilt — async image/video load completes also lands here
        // (via refreshAttachmentViews), so this is the most likely site where
        // table container frame gets reset to (0,0).
        MessageListSnapshotCollector.captureIfEnabled(
            from: self,
            trigger: "mtv.updateAttachmentViews",
            triggerDetail: String(format: "%p", Int(bitPattern: Unmanaged.passUnretained(self).toOpaque()))
        )
        #endif
    }

    /// Re-layout attachment views after an async image/video load completes.
    ///
    /// [T-ios-reuse-cachewipe] Method B — burst coalescing. A cell holding N
    /// LaTeX formulas gets N separate completion callbacks, and each one
    /// re-typesets the whole storage and invalidates the cell size. Field logs
    /// showed 7 height rewrites inside 200ms oscillating 7733↔8066 without
    /// converging, because every commit landed while later formulas were still
    /// rendering. Coalesce a burst into a single commit on the next runloop
    /// turn: correctness is unaffected (the work is idempotent — it rebuilds
    /// from current state, it does not accumulate), and the cell now resizes
    /// once, after the burst, instead of once per formula.
    private func refreshAttachmentViews() {
        guard !isCoalescingRefresh else {
            coalescedRefreshPending = true
            return
        }
        isCoalescingRefresh = true
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.isCoalescingRefresh = false
            let hadBurst = self.coalescedRefreshPending
            self.coalescedRefreshPending = false
            if hadBurst {
                AppLogger(category: "AttachHotPath").info("[REFRESH] burst coalesced — collapsed into a single updateAttachmentViews + invalidateCellSize")
            }
            self.performRefreshAttachmentViews()
        }
    }

    private func performRefreshAttachmentViews() {
        AppLogger(category: "AttachHotPath").info("[REFRESH] entry tv=\(String(describing: ObjectIdentifier(self))) tcW=\(String(format: "%.1f", textContainer.size.width)) — attachment refresh requested (width/media/recovery/interaction); will run updateAttachmentViews + invalidateCellSize")
        guard window != nil else {
            // Detached from window — defer the refresh until re-attach so an
            // async image load that completed mid-recycle still grows the
            // cell. Replayed in `didMoveToWindow`. (T-multi-image-last
            // d8a51f73)
            pendingRefreshAfterWindowAttach = true
            return
        }
        // Re-entry guard: `invalidateCellSizeIfNeeded` below triggers
        // `collectionViewLayout.invalidateLayout()`, which can synchronously
        // re-enter `layoutSubviews` → `refreshAttachmentViews` if the cell's
        // width changed. [AttachHang defensive guard]
        if isRefreshingAttachments {
            reentryGuardHits &+= 1
            attachLogger.warning("[AttachHang][Refresh] RE-ENTRY BLOCKED hits=\(self.reentryGuardHits) window=\(self.window != nil) attachmentViews=\(self.attachmentViews.count)")
            return
        }
        isRefreshingAttachments = true
        defer { isRefreshingAttachments = false }
        // [T-table-zero-y 2026-05-23] When an async-loaded attachment (Video
        // thumbnail / Image) finishes loading, its attachmentBounds height
        // changes (e.g. Video 200pt placeholder → 231pt thumbnail-aware). We
        // need (a) the typesetter to re-query attachmentBounds and (b) the
        // cell to grow before the typesetter can fit the new layout.
        //
        // (a) invalidate the layout so ensureLayout will re-typeset.
        if let layoutManager = self.layoutManager as? MinisLayoutManager,
           let textStorage = self.textStorage as? NSTextStorage {
            let full = NSRange(location: 0, length: textStorage.length)
            layoutManager.invalidateLayout(forCharacterRange: full, actualCharacterRange: nil)
            // [T-ios-math-height-measured-from-placeholders] Invalidating alone
            // is NOT enough — it only MARKS the range dirty. TextKit re-typesets
            // lazily, so the very next `systemLayoutSizeFitting` can still be
            // answered from the previous layout, i.e. with every formula still
            // contributing its 44pt (block) / 20pt (inline) PLACEHOLDER height
            // instead of its rendered size.
            //
            // Device evidence for this being the live path: on a build where the
            // scheduler logged `burst done rendered=42/42`, every [MemoWrite]
            // AFTER that line still recorded h=9501.5 while the text canvas
            // measured 11433.5 — a 1931.5pt (17%) deficit that no amount of
            // cache invalidation moved. On the field device the same shape was
            // 6166 vs 7154.7 across 31 display formulas: 988.7 / 31 = 31.9pt
            // short EACH, i.e. a rendered display formula (~76pt) being counted
            // as the 44pt placeholder.
            //
            // Forcing the re-typeset here means the measure that follows sees
            // the real `attachmentBounds`. Cost is bounded: this runs on the
            // coalesced async-media callback (at most one per runloop tick via
            // `scheduleCoalescedMathRefresh`), not per formula.
            if let container = self.textContainer as NSTextContainer? {
                layoutManager.ensureLayout(for: container)
            }
        }
        // (b) reset the sizeThatFits fingerprint so invalidateCellSizeIfNeeded
        // below cannot DEDUPE-SKIP. textStorage.length and measureWidth are
        // unchanged after Video.onLoad (the Video glyph is still 1 char), but
        // the attachment's intrinsic height changed — we MUST re-measure. The
        // cascade is: sizeThatFits → newH includes the larger Video → write
        // coordinator cache → collectionView self-sizing → cell grows →
        // live textView.bounds grows → tcH grows (UIKit clamps tcH to
        // bounds.h − inset) → subsequent layoutSubviews can fit the new
        // attachment height inside the container.
        lastSizedStorageLen = -1
        lastSizedWidth = -1
        lastComputedHeight = 0

        // [T-ios-refresh-teardown-guard] Only tear the attachment views down
        // when the CONTENT actually changed. Previously this ran
        // unconditionally on every async media-load callback.
        //
        // Why the unconditional teardown is harmful: with hundreds of formulas
        // each completing asynchronously (see `scheduleCoalescedMathRefresh`),
        // this path fires repeatedly — the field log shows 4 full
        // teardown+rebuild cycles inside ONE second. Each cycle destroys every
        // attachment view and recreates it, so any pass that lands while the
        // layout is mid-flight republishes every attachment at a freshly
        // computed origin. That is the window in which the reported overlap
        // (assistant header / tool capsule / attachment card drawn across the
        // prose) becomes possible.
        //
        // Why skipping the teardown is SAFE for the growth case — which is the
        // regression this must not cause ("image/video/math loads but the cell
        // never grows"):
        //   * `updateAttachmentViews` already REUSES and REPOSITIONS existing
        //     views through `previousViewMap` (see the `existingView` branches)
        //     and removes orphans at the end of that same pass. The teardown
        //     only DEFEATS that reuse by emptying the map first.
        //   * The three `lastSized*` resets above are untouched, so
        //     `invalidateCellSizeIfNeeded` below still cannot dedupe-skip and
        //     the cell still re-measures and grows. Growth comes from those
        //     resets plus the layoutManager invalidation, NOT from destroying
        //     subviews.
        //   * The UAV dedupe fingerprint is still reset, so the reposition pass
        //     runs in full rather than early-exiting.
        //
        // The discriminator is deliberately the same signal the rest of this
        // class already trusts: an async media load changes NEITHER
        // `storage.length` (the attachment is still a single
        // NSAttachmentCharacter) NOR the container width — only the
        // attachment's intrinsic size. So "same length, same width" means
        // "same content, a resource just finished loading" and the cheap
        // in-place path is correct. Anything else (content rewritten, width
        // changed, first pass) still takes the full teardown.
        let storageLen = (self.textStorage as? NSTextStorage)?.length ?? -1
        let widthNow = self.textContainer.size.width
        let sameContent = storageLen >= 0
            && storageLen == lastRefreshStorageLen
            && abs(widthNow - lastRefreshWidth) < 0.5
            && !attachmentViewMap.isEmpty
        lastRefreshStorageLen = storageLen
        lastRefreshWidth = widthNow

        if sameContent {
            AppLogger(category: "AttachHotPath").info("[REFRESH] in-place — same content (len=\(storageLen) w=\(String(format: "%.0f", widthNow))), repositioning \(self.attachmentViewMap.count) attachment view(s) without teardown")
        } else {
            // Remove old attachment subviews before clearing tracking state,
            // otherwise updateAttachmentViews sees an empty previousViewMap
            // and cannot clean up orphaned views — causing duplication/overlap.
            for view in attachmentViews { view.removeFromSuperview() }
            attachmentViews.removeAll()
            attachmentViewMap.removeAll()
            codeBlockViewCache.removeAll()
        }
        // Reset dedupe fingerprint so the next updateAttachmentViews fully runs.
        // Done in BOTH branches: the in-place path still needs the reposition
        // pass to run rather than early-exit on an unchanged fingerprint.
        lastUAVStorageLen = -1
        lastUAVWidth = -1
        lastUAVViewCount = -1
        updateAttachmentViews()
        // [T-ios-memo-key-ignores-render-state] Drop this block's memoised
        // height. This callback IS the moment an async attachment (math /
        // image) finished rendering and the block's true height changed, and it
        // was the one place on that path that never touched the memo — the
        // height stored before the render stayed authoritative and got seeded
        // back onto the cell on every later reuse.
        //
        // Belt-and-braces with the render-qualified key: the qualification
        // means the stale entry can no longer be FOUND, this makes sure it is
        // not merely orphaned in the dictionary. Cheap — one dictionary removal
        // on a callback that already does a full attachment reposition.
        if let cell = enclosingSelfSizingCell(),
           let cv = cell.superview as? UICollectionView,
           let layout = cv.collectionViewLayout as? MessageListLayout,
           let key = cell.contentKey {
            layout.invalidateMemo(forKey: SelfSizingCell.renderQualifiedKey(key, for: cell))
            layout.invalidateMemo(forKey: key)
        }
        // [T-ios-math-height-measured-from-placeholders] Drop the SwiftUI
        // representable's own size cache too.
        //
        // `sizeThatFits` memoises into `coord.cachedSizes[widthKey]`, keyed on
        // (markdown character count, width bucket) — and until now that cache
        // was only ever cleared on a WIDTH CHANGE. An async math render changes
        // the height while leaving both key components identical, so a height
        // computed from 44pt/20pt placeholders stayed servable forever and was
        // handed back on the next reuse.
        //
        // This is the same class of bug as the layout memo fixed in 22df168cf,
        // one level up: character count cannot see a formula rendering. It is
        // the route that survived that fix — measured on device as a cell still
        // reading 1462 against a 2089 canvas (+627) after scrolling, even
        // though the first display had been corrected to −4.5.
        if let coord = self.delegate as? SelectableMarkdownView.Coordinator {
            coord.cachedSizes.removeAll(keepingCapacity: true)
            coord.cachedSizeMarkdownCount = -1
        }
        // invalidateIntrinsicContentSize() alone is NOT enough for
        // UICollectionView self-sizing — it marks the intrinsic size dirty
        // but doesn't trigger preferredLayoutAttributesFitting. We must
        // go through invalidateCellSizeIfNeeded() which clears the
        // SelfSizingCell cache and invalidates the collection view layout.
        invalidateCellSizeIfNeeded()
    }

    /// [T-ios-memo-key-ignores-render-state] Walk up to the owning
    /// `SelfSizingCell`, if this text view is hosted in one.
    private func enclosingSelfSizingCell() -> SelfSizingCell? {
        var v: UIView? = self
        while let cur = v {
            if let cell = cur as? SelfSizingCell { return cell }
            v = cur.superview
        }
        return nil
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        if window == nil {
            // Release CALayer backing stores when removed from view tree
            layer.contents = nil
            for sub in attachmentViews {
                sub.layer.contents = nil
            }
        } else {
            // Replay any refresh dropped while we were detached. The
            // canonical case is the LAST image of a multi-image message
            // finishing its async load between scroll-out and scroll-in:
            // without this replay the cell stays at its pre-load size,
            // clipping the final image. Async so the rebind / collection
            // view's own layout pass settles first. (T-multi-image-last
            // d8a51f73)
            if pendingRefreshAfterWindowAttach {
                pendingRefreshAfterWindowAttach = false
                DispatchQueue.main.async { [weak self] in
                    self?.refreshAttachmentViews()
                }
            }
            // [T-ios-defer-debt-offscreen] Same replay for an unpaid HEIGHT
            // correction. The debt is created in `invalidateCellSizeIfNeeded`
            // when `deferSelfSizing` is active, and it has exactly two
            // consumers today:
            //
            //   1. `armDeferredRemeasureBackstop` — gives up after
            //      `maxDeferredRemeasureAttempts` (~6s of continuous drag) and
            //      explicitly hands the debt to "the settle hook";
            //   2. `settleAfterInteraction` — but that walks
            //      `cv.visibleCells` ONLY.
            //
            // So a cell that owes a correction and scrolls OFF-SCREEN before
            // the drag settles is seen by neither: the backstop has bowed out,
            // and settle cannot reach a view that is no longer a visible cell.
            // `deferredCorrectionPending` is cleared only where the debt is
            // actually paid (both sites are inside
            // `invalidateCellSizeIfNeeded`), so the flag correctly survives the
            // recycle — it just had nobody to act on it until now.
            //
            // This is the same shape as `pendingRefreshAfterWindowAttach`
            // directly above (T-multi-image-last d8a51f73), which already
            // replays a dropped async-load refresh on re-attach; the height
            // debt simply never got its counterpart. Async for the same reason:
            // let the rebind / collection view layout pass settle first.
            //
            // Cost on the happy path is one Bool test per re-attach.
            if deferredCorrectionPending {
                DispatchQueue.main.async { [weak self] in
                    self?.consumeDeferredCorrectionIfNeeded()
                }
            }
        }
    }

    // MARK: Layout

    override func layoutSubviews() {
        // TEMP(2026-05-13) — layoutSubviews slow-path probe. Most layout
        // work is fast; emit a direct-write line when a single
        // layoutSubviews pass takes >=50ms so a watchdog hang can be
        // attributed to a specific text view + its content.
        let layoutStart = CACurrentMediaTime()
        defer {
            let elapsed = (CACurrentMediaTime() - layoutStart) * 1000
            if elapsed >= 50 {
                let attrLen = self.textStorage.length
                let head = attrLen > 0
                    ? (self.textStorage.string as NSString)
                        .substring(to: min(40, attrLen))
                        .replacingOccurrences(of: "\n", with: "⏎")
                    : ""
                let ptr = String(format: "%p", Int(bitPattern: Unmanaged.passUnretained(self).toOpaque()))
                LoggingManager.shared.writeRawLine(
                    category: "MarkdownLayout",
                    level: "WARN",
                    message: "[HangFix][LayoutSubviews] 💀 \(String(format: "%.0f", elapsed))ms tv=\(ptr) attrLen=\(attrLen) bounds=\(String(format: "%.0fx%.0f", self.bounds.width, self.bounds.height)) head=\"\(head)\""
                )
                LoggingManager.shared.flush()
            }
        }
        super.layoutSubviews()

        // UIKit clamps textContainer.size.height to the view's bounds during
        // layout. For a non-scrolling text view (isScrollEnabled=false), this
        // causes NSLayoutManager to exclude text that extends beyond the
        // current bounds, making trailing paragraphs invisible. Reset to
        // unconstrained so the full text is always laid out and drawn.
        //
        // Only assign when the current value is NOT already unconstrained.
        // Unconditional assignment goes through `-[NSTextContainer setSize:]`
        // → `textContainerChangedGeometry:` → `_invalidateLayoutForExtended
        // CharacterRange:` → `_fillLayoutHoleAtIndex:` even when the value
        // is identical, because UIKit doesn't equality-check size on
        // NSTextContainer. In the BoundsChangeFading path that's the
        // recursion seed for the watchdog hang seen in
        // Minis-2026-05-13-084827.ips: every layout pass re-triggers a full
        // fillLayoutHole on tables, which calls back into attachmentBounds,
        // which re-enters typesetting.
        //
        // [V55-C] layoutSubviews 哨兵点(v54-C 漏掉的那处)
        //
        // v54-C 改了三处哨兵(attachmentBounds / invalidateCellSizeIfNeeded /
        // updateUIView), 唯独漏了这里, 而它自己的注释还写着
        // 「第二处/第三处哨兵点见 layoutSubviews 与 updateUIView」——
        // 注释与实现不符。layoutSubviews **每帧都跑**, 这处无条件设哨兵
        // ⇒ 每帧一次 setSize(358x2000) ⇒ 每帧一次 CoreText 全量排版。
        // 门控口径与 attachmentBounds 已有的成熟写法同源(用 usedRect 真实
        // 排版需求比容器高), 不发明新口径; 阈值 2pt 吸收亚像素噪声。
        //
        // ⚠ v55-C 这条判据在稳态下**恒真**: 稳态 `textContainer.size.height`
        //   恒等于 `usedRect.height`(装机 V46-ATTACH 198 个样本无一例外),
        //   于是 `_need + 2 > tcH` == `usedH + 2 > usedH` == 恒真 ⇒ 每帧设哨兵。
        //   v56 换成与 UIKit 钳位同向的口径, 见 [V56-A5]。
        let _v56lsUsed: CGFloat = {
            guard textStorage.length > 0 else { return 0 }
            return layoutManager.usedRect(for: textContainer).height
        }()
        // [V56-A5] 哨兵判据 v1: 与 UIKit 钳位口径对齐
        // 只有「容器此刻装不下内容」才解除高度约束; 稳态为假 ⇒ 零 setSize。
        let _v55lsNeed: Bool = _v56lsUsed > 0
            && textContainer.size.height + 2 <= _v56lsUsed
        if _v55lsNeed, textContainer.size.height < CGFloat.greatestFiniteMagnitude {
            textContainer.size.height = CGFloat.greatestFiniteMagnitude
        }

        // [IOS15-FIX] Render-path width clamp. On iOS 15 SwiftUI's recursive
        // layout passes transiently set this view's frame to bogus widths
        // (895 / 1382 / 1e7) and the text container (widthTracksTextView)
        // follows, so the text is typeset at that bogus width. The measurement
        // path is already clamped in invalidateCellSizeIfNeeded, but the render
        // geometry kept the wrong value: lines wrap at ~2x the real width and
        // every paragraph is clipped / mis-aligned. This view always lives
        // inside a collection-view cell, so its real width can never exceed
        // the collectionView width — restore it here.
        if let rCv = findCollectionView(), rCv.bounds.width > 1,
           bounds.width > rCv.bounds.width + 1 {
            var rf = frame
            rf.size.width = rCv.bounds.width
            frame = rf
        }
        // [IOS15-FIX] A transient unbounded-width pass can leave a stale
        // horizontal contentOffset on this non-scrolling text view; every line
        // then renders shifted and is clipped on BOTH edges.
        if !isScrollEnabled, contentOffset.x != 0 {
            struct _LeftClipDiag { static var lastLog: CFTimeInterval = 0 }
            let _now = CACurrentMediaTime()
            if _now - _LeftClipDiag.lastLog > 1.0 {
                _LeftClipDiag.lastLog = _now
                AppLogger(category: "CellSize").info("[LEFT-CLIP-DIAG] zeroing contentOffset.x=\(String(format: "%.1f", contentOffset.x)) frameOrigin=\(String(format: "%.1f,%.1f", frame.origin.x, frame.origin.y)) frameSize=\(String(format: "%.0fx%.0f", frame.size.width, frame.size.height)) boundsW=\(String(format: "%.0f", bounds.width)) tcW=\(String(format: "%.0f", textContainer.size.width)) storageLen=\(textStorage.length)")
            }
            contentOffset.x = 0
        }
        // [IOS15-DIAG] 左裁字诊断: frame.origin.x 为负 (文本起点被推出 cell 左边界)
        let _fminX = frame.origin.x
        if _fminX < -0.5 {
            struct _NegXDiag { static var lastLog: CFTimeInterval = 0 }
            let _now2 = CACurrentMediaTime()
            if _now2 - _NegXDiag.lastLog > 1.0 {
                _NegXDiag.lastLog = _now2
                AppLogger(category: "CellSize").info("[LEFT-CLIP-DIAG] NEGATIVE frame.origin.x=\(String(format: "%.1f", _fminX)) frameSize=\(String(format: "%.0fx%.0f", frame.size.width, frame.size.height)) superview=\(String(describing: type(of: superview))) boundsW=\(String(format: "%.0f", bounds.width))")
            }
        }

        // [IOS15-FIX-CLIP] 老会话双边裁字修复: 容器/自身宽度钳回 + 强制重排。
        // 仅限不可滚动视图 (可滚动的代码块视图自管宽度/偏移, 不动)。
            // [V42-GATE] 测量入口三道门的实际取值 — 见函数 docstring「诊断」。
            //
            // 【为什么必须打在这里】要区分"三道门哪一道没通", 就必须打在三道门
            // **之前**。挂在里面的诊断在门关着时是哑的 —— v39/v40/v41 连续三次
            // 把诊断挂错层, 连续三次误判成"代码没跑"。这条铁律不能再犯。
            //
            // 【Swift 编译坑·v42 实测踩到】这一段**不能**写成裸 `{ ... }`。
            // 它的上一行是 v18 补丁的注释 + 一个已结束的语句, Swift 会把 `{`
            // 解析成那个表达式的 **trailing closure**, 于是块内所有裸引用都被
            // 要求显式 `self.`, 并且报 "closure expression is unused"。
            // v42 第一次推送就是这样编译失败的(8 个 error, 全部集中在这段)。
            // 修法两条同时上: (1) 全部引用加 `self.` 前缀; (2) 用 `do { }` 而不是
            // 裸 `{ }` —— `do` 块是独立语句, 不可能被吸成 trailing closure。
            do {
                struct _GateLog { static var last: CFTimeInterval = 0 }
                let _gn = CACurrentMediaTime()
                if _gn - _GateLog.last > 1.0 {
                    _GateLog.last = _gn
                    let _gCV = self.findCollectionView()
                    NSLog("[V42-GATE] scrollOff=%d cvNil=%d cvW=%.1f latched=%.1f latchLen=%d latchW=%.1f raw=%.1f storageLen=%lu",
                          self.isScrollEnabled ? 0 : 1,
                          _gCV == nil ? 1 : 0,
                          _gCV?.bounds.width ?? -1,
                          self.ios15LatchedNeedH, self.ios15LatchLen, self.ios15LatchW,
                          self.ios15LastNeededH,
                          UInt(self.textStorage.length))
                }
            }
            if !isScrollEnabled, let rCv2 = findCollectionView(), rCv2.bounds.width > 1 {
            // [IOS15-FIX-CLIP v14] 状态判定 + 修复。
            // 污染 (太宽 > cvW+1 或 x < -0.5): 气泡被 SwiftUI 居中推出屏幕 → 行首裁字,
            //   必须抢 frame 还原 (inset 救不了已经移出屏幕的那部分)。
            // 贴边 (x<=0.5 且 w>=cvW-1): SwiftUI 的布局模型本身就是"全宽@0"。v12/v13 抢
            //   frame 还原 358@16 → SwiftUI 每个布局 pass 又把 superview 拉回 390@0, 两态
            //   交替渲染 = 闪屏闪字 (v13 日志 49 次拉锯实证)。v14 贴边不再抢 frame, 改用
            //   "内边距适应": 设 inset.left/right=16 让文字渲染在 16..374, 不贴边不裁字,
            //   SwiftUI 侧完全不动 → 布局稳定, 拉锯与闪烁的根没了。
            ios15InstallKVO()
            let _cvW = rCv2.bounds.width
            var _didFix = false
            var _widthChanged = false
            let _svf0 = superview?.frame ?? .zero
            let _polluted = _svf0.size.width > _cvW + 1 || _svf0.origin.x < -0.5
            // [V55-B] `_edgeTouch` 必须认出**贴边净宽**这一态。
            //
            // v54 装机日志铁证(11/11 帧): rawW=371.7 cvW=390.0 edge=0
            // 而同一帧 `picked=358.0`(已回落)⇒ 净宽明明是 358, 但 `edge=0`。
            // 原因: 判据是 `width >= _cvW - 1`(要接近**全屏宽** 390),
            // 而上游这一帧给的是 371.7(过渡态)⇒ 差 18.3 ⇒ edge=0
            // ⇒ 走不进贴边分支 ⇒ **inset 16/16 根本没被设上**(仍 0/0)
            // ⇒ 高度按 390 算、cell 只给 26.7 ⇒ 末行裁 22.3 ⇒ 「卡一半」。
            // 补高 103 次(`V41-KVOHEIGHT n=66→103`)每次都被按 371.7 重算回去。
            //
            // ★v52 当年只认全屏宽, 是因为那时「过渡宽度」只出现在 bounds 上;
            //   v52-B 已把判据改读 frame, 但 `>= _cvW - 1` 这个阈值没跟着放宽。
            // ★放行条件取「接近 cvW-32(贴边净宽)」或「接近 cvW(全屏宽)」,
            //   371.7 两边都不接近(差 13.7 / 18.3)⇒ 仍被排除, 不引入新污染。
            // ★**只改 edge 判定, 不写任何几何** —— inset 的写入是既有代码。
            // [V56-B-REVERTED] v56.1 装机实测: 认 origin.x≈16 为贴边态会打开
            // inset 16/16 + _realW-32 双重扣减, 而 v47/v48/v50 的宽度源仍按
            // 358 算 ⇒ 三值分歧 ⇒ 每帧重钳宽 ⇒ 布局自激 ⇒ 主线程卡死 8.1s
            // 并触发 CrashLoop(179 次 MAIN HANG, edge=1 全部落在卡死分钟内)。
            // `origin.x <= 0.5` 是必要保护, 不是 bug。详见 ios15_fallback.py
            // fix_v56_sentinel_probe 段内的完整证据链。
            let _v55edgeNet = abs(_svf0.size.width - (_cvW - 32)) <= 2
            let _edgeTouch = !_polluted && _svf0.origin.x <= 0.5
                && (_svf0.size.width >= _cvW - 1 || _v55edgeNet)
            if _polluted, let _sv = superview {
                var _fix = _svf0
                if let _last = ios15LastSaneSVFrame,
                   _last.size.width > 0, _last.size.width <= _cvW,
                   _last.origin.x > 0.5, _last.size.width < _cvW - 0.5 {
                    _fix.origin.x = _last.origin.x
                    _fix.size.width = _last.size.width
                } else {
                    _fix.origin.x = 16
                    _fix.size.width = _cvW - 32
                }
                    _sv.frame = _fix
                    _didFix = true
                    _widthChanged = true
                    // [v23] 发现污染帧 → 注册帧同步修正, 保证后续每帧绘制前都被拉回,
                    // 用户看不到污染帧 (闪字的视觉根源)。
                    SelectableMarkdownTextView.ios15RegisterFrameFix(self)
                } else if _svf0.size.width > 200 && _svf0.origin.x > 0.5 && _svf0.size.width < _cvW - 0.5 {
                // 只记录"带边距的正常帧", 全宽贴边帧(390@0)绝不入库, 防记忆被污染
                ios15LastSaneSVFrame = _svf0
            }
            // [v14] 内边距适应: 贴边 → inset 16/16; 正常帧 → inset 0/0。仅状态翻转才写,
            // 避免每 pass 赋值。
            if _edgeTouch {
                if textContainerInset.left < 15.5 {
                    textContainerInset = UIEdgeInsets(top: textContainerInset.top, left: 16, bottom: textContainerInset.bottom, right: 16)
                    _didFix = true
                    _widthChanged = true
                }
            } else if !_polluted, textContainerInset.left > 0.5 {
                textContainerInset = UIEdgeInsets(top: textContainerInset.top, left: 0, bottom: textContainerInset.bottom, right: 0)
                _didFix = true
                _widthChanged = true
            }
            // 容器/宽度钳制。贴边模式: 容器被 inset 自动收窄到 cvW-32, frame 保持 SwiftUI
            // 给的全宽 (不动它); 污染/正常模式: 按修正后的 superview 宽钳。
            // [V52-B] 宽度改读 **frame** 而非 bounds。
            // ★与同段上面的 `_svf0`(supview?.frame)同源 —— 闸门判据与污染修复
            //   读同一个字段, 不会同帧不同值。
            // ★本轮修正一条自己的错判: 装机前我以为"bounds 偶发 375.7 而 frame
            //   恒 358", 但 V41-DEBT 读的正是 frame.size.width, 它也报 375.7
            //   ⇒ frame 同样被污染, 单改这里无效。真正的价值是**同源**。
            let _v52frmW = superview?.frame.size.width ?? 0
            // [V52-GATE] 宽度合理性闸门 —— 见函数 docstring 的三条排除法。
            //
            // 背景: 装机日志里 `_cvW` 恒 390, 而 v18 的 `min(_svW, _cvW)` 会把
            // 任何 < 390 的候选值**原样当成净宽**。SwiftUI 递归排版的某一瞬
            // 给过 375.7 这个过渡宽度, 于是 textContainer 与 frame 全被钉到
            // 375.7, 文字排成 1 行(tcH=18.7), 而按 358 排需要 2 行(49.0)
            // ⇒ superview 只给 26.7 高 ⇒ 末行被裁 22.3pt。
            //
            // 规则: 候选宽必须「接近上一次已知良好宽度」或「接近全屏宽」,
            // 否则**回落到上一次已知良好的宽度**, 一个字节都不写进渲染链。
            // ★健康帧上闸门恒真(358 就在白名单里), 稳态零行为变化 ——
            //   这是**只读判据 + 回落**, 不是新的抢宽时机。
            var _v52w = _v52frmW > 1 ? min(_v52frmW, _cvW) : _cvW
            var _v52sane = 1
            // [V53-C1] 把闸门的判别结论暴露给下面的记忆位写入逻辑。
            // `_v52ok` = 「原始候选宽本身是合理的」。375.7 那种过渡宽度的
            // dev 只有 14.3，落在 [1, cvW*0.5] 区间内，纯靠区间判据**拦不住**
            // ⇒ 记忆位必须额外看这个标志，否则会被污染成 375.7。
            // 贴边态没有「候选宽是否合理」这个问题（目标就是 cvW-32），记 true。
            var _v52ok = true
            if _edgeTouch {
                // 贴边态: 目标净宽就是 cvW-32(inset 16/16 已在上面设好)。
                if abs(_v52w - (_cvW - 32)) > 2 {
                    _v52w = _cvW - 32
                    _v52sane = 0
                    _v52ok = false
                }
            } else {
                _v52ok = abs(_v52w - _cvW) <= 2
                if !_v52ok, let _v52last = ios15LastSaneContentW, _v52last > 100 {
                    _v52ok = abs(_v52w - _v52last) <= 2
                }
                // [V54-C1] 补上「贴边净宽」这一类。
                //
                // v53 装机日志(minis-2026-10-04 5.log, 08:27:21 起 272/272 条)：
                //   V52-GATE rawW=358.0 frmW=358.0 cvW=390.0 edge=0 sane=0 picked=358.0
                //   V53-MEM  saneHit=0 memHit=0 mem=-1.0 picked=358.0
                // `picked` 恒为 358.0(= cvW-32, **正确的净宽**), 但 `_v52ok`
                // 恒为 false ⇒ `_v53memW` 的 `guard _v52ok` 永远不放行 ⇒
                // `memHit` 136 次全为 0、记忆位 `mem` 恒 -1.0(从未写入)。
                //
                // 机理: 上面两条要求「等于全屏宽」或「等于上次记忆位」。358 与
                // 390 差 32 > 2, 而记忆位初始 nil ⇒ 两条全不成立 ⇒ 判不合理。
                // **358 明明是这一帧唯一正确的净宽, 却因为「不等于全屏宽」被否。**
                // v53 修 C-1 时把 `guard _v52ok` 当成防污染的**必要**约束
                // (375.7 的 dev=14.3 落在区间内, 光靠区间判据拦不住), 结果这条
                // 约束顺带把**正常值**也一起否了 —— 修死锁的守卫本身成了新死锁。
                //
                // 修法: `_v52ok` 的语义应是「这个宽度**不是** SwiftUI 递归排版
                // 给出的过渡宽度」, 而不是「必须等于全屏宽或上次记忆位」。
                // 第三条: 等于本段权威净宽 `_realW`(贴边态它就是 cvW-32)。
                // 375.7 仍会被拦: 它既不等于 358 也不等于 390, 而记忆位在它之前
                // 是 -1(首次)/358(之后) ⇒ 三条全不成立。
                //
                // ★用 `_cvW - 32` 而**不是**同段后面才声明的 `_realW`: run#130
                // 就是这么红的 —— `error: use of local variable '_realW' before
                // its declaration`(CI 上游 8236 用了、8321 才声明)。
                // 我本地那句「`_realW` 8271 行定义、早于此处」是**看错了行号**
                // (8271 附近是 `_realW2 = _realW` 的取值, 真正声明在 8335,
                // 仍在使用点之后)。⇒ 教训见纪律 36。
                // 口径与上面贴边分支的 `_cvW - 32` 完全一致(同为 inset 16/16),
                // 不会把 326 气泡撑爆: `_cvW` 是集合视图宽, 两种 cell 都是
                // 「集合视图宽 - 32」, 差别只在上游给的候选值是否等于它。
                if !_v52ok, abs(_v52w - (_cvW - 32)) <= 2 {
                    _v52ok = true
                }
                if !_v52ok {
                    // 回落: 上一次排版正确时用过的宽度。都没有就用全屏宽减内边距。
                    _v52w = ios15LastSaneContentW ?? (_cvW - 32)
                    _v52sane = 0
                }
            }
            // [V53-C1] 记忆位写入的死锁修复。
            //
            // v52 的死锁链条（装机日志 96/96 `sane=0`、`edge=0` 96/96 证实）：
            //   1. 记忆位只在 `_v52sane != 0`（闸门放行）时写
            //   2. 而 358（= cvW-32，正确净宽）要被认定放行，必须先与记忆位比对
            //   3. 记忆位初始 nil ⇒ 358 永比对失败 ⇒ 每帧回落 `_cvW - 32`
            //   4. ⇒ sane 恒 0 ⇒ 记忆位**永远得不到第一次写入**
            // 于是 `375.7` 确实归零了（实测 0 次），但那是靠「无条件回落到
            // cvW-32」这个硬编码兜住的，不是靠记忆位 —— 闸门退化成**常量 358
            // 强制器**。后果：气泡型 cell（真实净宽更窄，实测 326）会被误伤
            // 成 358 而超框。`edge=0` 96/96 证明贴边分支（唯一能正常放行并
            // 写入记忆位的路径）从未进入过。
            //
            // 修法：把「本 cell 真实想要的净宽」**独立记一份**，与闸门放行
            // 无关。这样记忆位总能拿到第一次写入，而闸门也恢复成真正的
            // 「合理性判别」而不是常量强制。
            //
            // `_v52seenW` 记的是**未被污染的原始候选宽**经合理性过滤后的结果：
            // - 贴边态 ⇒ 目标就是 cvW-32，直接写
            // - 非贴边态 ⇒ 候选宽在 [100, cvW] 内、闸门也认为合理(`_v52ok`)、
            //   且与 cvW 的偏差 `1 < dev <= cvW*0.5`，就认为它是真实布局宽。
            //
            // ★`_v52ok` 这条约束**不是可选的**：375.7 的 dev 只有 14.3，
            // 落在 [1, cvW*0.5=195] 区间内，光靠区间判据会被当成真实布局宽
            // 写进记忆位 ⇒ 下一帧的回落目标就变成 375.7 ⇒ 污染复活。
            // 加上 `_v52ok` 后：375.7 被 A 判为不合理 ⇒ 不写 ⇒ 记忆位保持干净。
            // 而 358（dev=32，合理）与 326（dev=64，气泡型）都能写进去。
            let _v53memW: CGFloat? = {
                if _edgeTouch { return _cvW - 32 }
                guard _v52ok else { return nil }          // 污染宽度, 不进记忆位
                if _v52w > 100, _v52w <= _cvW + 1 {
                    let _dev = abs(_v52w - _cvW)
                    if _dev <= 1 { return nil }              // 全屏宽, 无需记
                    if _dev <= _cvW * 0.5 { return _v52w }   // 合理布局宽
                }
                return nil
            }()
            if let _mw = _v53memW, _mw > 100 {
                ios15LastSaneContentW = _mw
            }
            if _v52sane != 0, _v52w > 100, abs(_v52w - _cvW) > 2 {
                ios15LastSaneContentW = _v52w
            }
            // [V53-PROBE] 记忆位写入诊断 —— 见 MSG_V53_C1。
            do {
                struct _MLog { static var last: CFTimeInterval = 0; static var saneHit: UInt = 0; static var memHit: UInt = 0 }
                if _v52sane != 0 { _MLog.saneHit &+= 1 }
                if _v53memW != nil { _MLog.memHit &+= 1 }
                let _mn = CACurrentMediaTime()
                if _mn - _MLog.last > 0.5 {
                    _MLog.last = _mn
                    NSLog("[V53-MEM] saneHit=%llu memHit=%llu mem=%.1f cvW=%.1f picked=%.1f edge=%d len=%d",
                          UInt64(_MLog.saneHit), UInt64(_MLog.memHit),
                          Double(ios15LastSaneContentW ?? -1), Double(_cvW),
                          Double(_v52w), _edgeTouch ? 1 : 0, Int(self.textStorage.length))
                }
            }
            // [V52-PROBE] 宽度来源诊断 —— 见 MSG_V52_C。
            do {
                struct _GLog { static var last: CFTimeInterval = 0 }
                let _gn = CACurrentMediaTime()
                if _gn - _GLog.last > 0.5 {
                    _GLog.last = _gn
                    NSLog("[V52-GATE] rawW=%.1f frmW=%.1f cvW=%.1f edge=%d sane=%d picked=%.1f len=%d",
                          superview?.bounds.width ?? -1, _v52frmW, _cvW,
                          _edgeTouch ? 1 : 0, _v52sane, _v52w, self.textStorage.length)
                }
            }
            // [V55-A] 宽高分源纯诊断 —— **只打一行, 不写任何几何**。
            //
            // v54 装机复盘的硬发现(日志 11/11 帧):
            //   rawW=371.7 frmW=371.7 cvW=390.0 edge=0 sane=0 picked=358.0
            // `picked`(= _v52w, 探针打在**回落之后**)恒为 358, 而 `rawW/frmW`
            // 恒为 371.7 ⇒ **v54 一直在治一个已经被回落治好”的问题**。
            // 真正卡住的是 371.7 这个**上游 frame 宽**本身, 它让
            //   _edgeTouch = !polluted && origin.x<=0.5 && width>=cvW-1  == 0
            // ⇒ inset 16/16 没被设上(仍是 0/0) ⇒ 高度按 390 算、cell 只给 26.7
            // ⇒ 末行裁掉 22.3 ⇒ 「卡一半」。补高 103 次也被改回。
            //
            // ★本行存在的唯一目的: 把「闸门实读值」「上游 frame 宽」「inset」
            // 三者放在**同一帧同一行**, 装机后一次就能判定 v55-B/C 的修法对不对。
            // ★纪律 42 的教训: 探针必须打在**被修改之前**的状态上,
            //   否则打出来的永远是修复后的值, 拿它验证修复必然"全绿"。
            do {
                struct _SALog { static var last: CFTimeInterval = 0 }
                let _san = CACurrentMediaTime()
                if _san - _SALog.last > 0.5 {
                    _SALog.last = _san
                    NSLog("[V55-A] gateW=%.1f svFrameW=%.1f svOriginX=%.1f insetL=%.1f insetR=%.1f picked=%.1f ok=%d mem=%d len=%d",
                          _v52frmW, superview?.frame.size.width ?? -1,
                          superview?.frame.origin.x ?? -1,
                          Double(self.textContainerInset.left), Double(self.textContainerInset.right),
                          Double(_v52w), _v52ok ? 1 : 0,
                          ios15LastSaneContentW == nil ? 0 : 1, Int(self.textStorage.length))
                }
            }
            let _svW = _v52w
            // [V34-WIDTH] 渲染宽回归 superview 基准 —— 对过渡态免疫。
            // v33 的 min(bounds.width,cvW)-insets 隐含"视图宽与内边距配套", 但 inset 是
            // v14 按上一帧状态设的、bounds 是本帧 SwiftUI 给的, 过渡态不同步时双重扣减:
            //   视图390+inset0 → 390(超框32, 字贴边/溢出); 视图358+inset16 → 326(窄32, 整体缩小)。
            //   log(10-03) tcW=390 ×27 / tcW=326 ×25 交替 → re-wrap 闪屏("上下闪屏字体")。
            // superview 宽 = 气泡真实宽, 不随两种布局态摆动: 贴边 390-32=358, 气泡 358-0=358。
            // 算出后写入 ios15LastRenderContentW, 测高端直接复用 → measure==render。
            var _realW = _svW > 1 ? min(_svW, _cvW) : _cvW
            if _edgeTouch {
                _realW = max(_realW - 32, 100)
            }
            ios15LastRenderContentW = _realW
            let _tcOldW = textContainer.size.width
            if textContainer.size.width > _realW + 1 {
                textContainer.size.width = _realW
                _didFix = true
                _widthChanged = true
            }
            if !_edgeTouch, bounds.width > _realW + 1 || frame.size.width > _realW + 1 {
                var _rf = frame
                _rf.size.width = _realW
                frame = _rf
                _didFix = true
                _widthChanged = true
            }
            if bounds.origin.x != 0 {
                var _rb = bounds
                _rb.origin.x = 0
                bounds = _rb
                _didFix = true
            }
            // [IOS15-FIX-CLIP v14] 高度欠账修复 (老会话半截字)。老会话一次性载入时按污染
            // 宽度测出的 cell 高度偏小 (286 字符只拿到 252pt), 渲染端钳宽后文字 re-wrap 需要
            // 更高 → 最后一行被拦腰裁断 (截图实证)。这里排版后按 usedRect 撑高自身与气泡;
            // ios15LastNeededH 记住需求高度, SwiftUI 重排把 frame 高拉回去时也能检出并重撑。
            // 刻意**不调用 setNeedsLayout** —— 那是 v12/v13 闪字的元凶。
            // [v26] 高度死锁修复 (末行半截字 / 整条不显示)。
            // v25 用"临时把容器高放开到 100000 + invalidate/ensureLayout"拿真实需求高,
            // 但排版期间 TextKit 对巨高容器的连环 setSize: 直接耗光守卫每 tick 40 次转发
            // 预算 (v9 日志实证: size=358x100000 被熔断 116 次, 正确的 358x550.9 被连坐
            // 丢弃 48 次) → 宽度修正进不来 → 容器宽停在旧值 → 文字不换行 → 横向裁切。
            // v26 改用 UITextView.sizeThatFits 标准 API 测量: 不改变 textContainer 状态、
            // 不触发重排风暴, 同样能拿到不受当前容器高限制的真实需求高度。
            // [V34-WIDTH2] 直接复用渲染宽 _realW(同作用域), 一处计算处处一致。
            // v28 教训: 这里独立算 cvW-32=358 会把 326 气泡撑爆; v33 教训: 独立算
            // contentW 又会在过渡态与 _realW 分歧(390/326 交替)。复用即根治。
            let _realW2 = _realW
            var _ios15WRegrabbed = false
            if abs(textContainer.size.width - _realW2) > 0.5 {
                textContainer.size.width = _realW2
                _ios15WRegrabbed = true
            }
            // [V47-REWRAP] log16 归因: 行碎片"按 390 排、需求高度按 358 算"。
            // 容器被 SwiftUI 每帧推回全屏 390, 于是同一段文字在两个宽度下
            // 排出的**行数不同**: 390 宽行少、358 宽行多。usedH 追不上 needH,
            // 差出的 44~67pt 是**空壳**(实测 tcH-needH 恒 -8.0 说明容器本身
            // 没问题), 下一个视图就画在空壳上 —— 用户看到的"终端框盖住上面的字"。
            //
            // 原来的 `_ios15WRegrabbed` 只表示"**有没有改过容器宽**", 不表示
            // "**行碎片有没有按目标宽重排过**"。`invalidateLayout` 才是让碎片
            // 按新宽重排的那一步; 而 SwiftUI 每帧把容器宽推回全屏 390(实测
            // tcW 恒为 390), 当某帧没有再走 v18 时, 碎片就停在旧宽上,
            // 而 `_needH` 恒按 358 算 —— **两个数不同源**。
            //
            // 修法: 把重排判据从"tcW 此刻是否偏了"换成"**上次排版用的宽是否
            // 等于目标宽**"。只在两者不等时多排一次, 稳态下零额外开销; 排完
            // 立刻记下, 下帧相等则不进 if → 幂等, 不会每帧重排。
            //
            // **不新增任何宽度写入点**(仍只有上面那两处) —— v13/v34 反复因
            // 抢宽引起闪屏与整体缩小, 那是改钳宽翻的车, 这里只加同宽重排。
            // **不碰高度** —— v45 的 tvH 补高已实测有效(debt 全 0)。
            if abs((self.ios15LastLaidOutW ?? -1) - _realW2) > 0.5 {
                _ios15WRegrabbed = true
            }
            // [V48-PIN] log17 归因: v47 只治了一半 —— 重排触发了(tcW=390 的帧
            // 69→48), 但 `textContainer.size.width` 仍是 390, 于是
            // `ensureLayout` 照着 390 重排, 与按 358 算出的 `_needH` 依旧
            // 不同源。log17 里 tcW 与 gap 完全同构、零例外:
            //     tcW=358.0 → tvH-usedH 恒 8.0~8.3  (textContainerInset, 正常)
            //     tcW=390.0 → tvH-usedH 为 30.5/117.5(空壳)
            // len=229 那组最直接: 同一段文字, 358 宽 gap=8.1, 390 宽 gap=30.5。
            //
            // 修法: 碎片与目标宽不一致时, **连容器宽一起钉回** _realW2。
            // 两者合起来才是完整条件 —— 容器宽==目标宽, 且碎片按目标宽重排过。
            //
            // **这不是新的抢宽时机**: 写在 v18 段内, 复用 v18 已算好的
            // _realW2(与 sizeThatFits 测高用的是同一个值), 不引入第三方宽度。
            // 判据 `abs(tcW-_realW2)>0.5` 保证幂等 —— 已在 358 时不写不重排,
            // 稳态零开销; 被推回 390 才纠偏一次, 是**纠偏**不是**竞争**。
            // v13/v34 翻车是因为在布局 pass 外无条件抢宽、与 SwiftUI 竞争,
            // 本版恰好相反。只写 size.width, **不碰 frame/bounds/origin/高度**,
            // 所以不会引起"整体缩小"那类几何漂移, 也不推翻 v45 的 tvH 补高。
            if _ios15WRegrabbed, abs(textContainer.size.width - _realW2) > 0.5 {
                textContainer.size.width = _realW2
            }
            // [V50-PINW-WRITE] 把钉宽后的目标净宽交给 attachment 链 ——
            // 见函数 docstring 的归因与三条红线。**与上面那行同一处、
            // 同一帧**: 早一帧则拿到的是还没钉的 390, 晚一帧则本帧
            // 的行碎片已经按脏宽排完了。
            TableAttachment.ios15PinnedW = _realW2
            // [V50-PINW-DIAG] 纯诊断: 记"钉宽帧"看到的两个宽, 装机后
            // 用来确认 attachment 链真的读到了新值(R2 的实机证据)。
            do {
                struct _PinDiag { static var last: CFTimeInterval = 0 }
                let _pn = CACurrentMediaTime()
                if _pn - _PinDiag.last > 0.5 {
                    _PinDiag.last = _pn
                    NSLog("[V50-PINW] pinnedW=%.1f tcW=%.1f len=%d",
                          _realW2, self.textContainer.size.width,
                          self.textStorage.length)
                }
            }
            // [V49-WWRITER-V18] log18 归因: **谁**把容器宽推回 390。
            // 纯诊断, 段内零赋值 —— 与 v44/v46 同纪律, 行为改动必须另起一版。
            //
            // log18 逐毫秒铁证(00:07:42):
            //   .678 [V42-MISS] tcW=358.0  usedH=1727.6  ← 排版正确
            //   .679 V46-ATTACH tcW=390.0  usedH=1638.1  ← 1ms 后被推回
            // 而 v48 的钉宽写在 v18 段内(本段之前就跑完了) ⇒ 纠偏早于推宽,
            // 追不上。所以 v48 治好了轻文本(len=122 在 390 宽下 gap=8.2)
            // 却治不了重文本(len=1013 在 358 宽下 gap=8.1、在 390 下 97.6)。
            //
            // 候选写入者至少三个(V46 附件测量链 / v37 probe 钳位链 /
            // SwiftUI 布局 pass), 修法互相冲突, 先探针定位到行再动刀。
            _V49W.tick &+= 1
            self.ios15V18W = textContainer.size.width
            _V49W.v18W = textContainer.size.width
            _V49W.v18Tick = _V49W.tick
            // [V49-WWRITER-V18-END] 段结束标记 —— 见 v49 判据第 3 组。
            // [V51-FRAMEPIN] 把**画字的那个视图自己**的 frame 宽也钉到 _realW2
            // —— 见函数 docstring 的归因与三条红线。
            //
            // v18 段从 v32 到 v48 一路钉的全是 `textContainer.size.width`,
            // 从来没碰过 `self.frame.size.width`。而 UITextView 才是画字的视图,
            // 它的 bounds 宽 390 而父容器只有 358(log19: svW 358 零例外 / tvW 390
            // 占 50/59)⇒ 右侧 32pt 恒被自己的 bounds 裁掉, 用户看到的就是
            // 「字卡住不显示完全」。V43-WIDTH 的 dh=22.3(18 次)就是这笔账。
            //
            // 第 8128 行那道钳制救不回来: 它带 `!_edgeTouch` 前缀, 贴边态
            // (x<=0.5 && w>=cvW-1)整段跳过 ⇒ tvW 在 390/358 之间**逐帧交替**,
            // 交替帧 TextKit 全量重排 ⇒ 「滑动整体动卡闪」。
            //
            // 【A1】只写 size.width —— 不碰 origin/height/bounds/整个 size。
            //   写 frame.origin 就足以让整棵 cell 重新布局(v34 翻车)。
            // 【A2】判据单调: 只在**偏大**时写, 绝不缩、绝不在已达标时写。
            //   这是纠偏不是竞争 —— v13/v34 翻车正是无条件抢宽与 SwiftUI 争 frame。
            //   稳态下 tvW 已是 358, 条件恒 false, 零写入零开销。
            // 【A3】必须与本段内 v48 钉 textContainer 宽**同一帧** ——
            //   早一帧则行碎片已按脏宽排完, 晚一帧则渲染已提交。
            //   落点选在 v49 探针段之后正是为此: 仍在 layoutSubviews 的
            //   同一次调用内, 与钉 textContainer 之间只隔 v49 的三行纯读数。
            //
            // ★不违反 v45 的「绝不碰 width」: v45 碰的是 KVO 抢帧器
            //   (布局 pass **之外**, 与 SwiftUI 同栈竞争); 本版在
            //   layoutSubviews 的 v18 段内、与 v48 钉 textContainer 同一帧,
            //   时序性质完全不同。
            if frame.size.width > _realW2 + 1 {
                var _v51f = frame
                _v51f.size.width = _realW2
                frame = _v51f
            }
            // [V51-FRAMEPIN-DIAG] 纯诊断: 记钉 frame 宽那一刻的三个宽。
            // 装机判据: fvW 应与 tcW 同时为 358; 若 fvW 仍 390 说明
            // 写进去的 frame 宽度又被 SwiftUI 在下一 pass 推回。
            do {
                struct _V51FLog { static var last: CFTimeInterval = 0 }
                let _v51n = CACurrentMediaTime()
                if _v51n - _V51FLog.last > 0.5 {
                    _V51FLog.last = _v51n
                    NSLog("[V51-FRAMEPIN] fvW=%.1f tcW=%.1f svW=%.1f len=%d",
                          self.frame.size.width, self.textContainer.size.width,
                          superview?.frame.size.width ?? -1, self.textStorage.length)
                }
            }
            // [IOS15-FIX-RELC v28] 抢回宽度后必须强制重排。log11 实证: SwiftUI poll 每帧把
            // 容器宽打回 390 (cvW=390), TextKit 行碎片按 ~374pt 排版; v18 抢回 358 时仅改
            // textContainer.size 而不 invalidate, 旧行碎片不会被重排 → 358 视口裁掉行尾
            // 16pt ("字显示不完全"/行尾半截字)。签名 invalidateLayout(forCharacterRange:
            // actualCharacterRange:) 为 v25-fix2 编译验证过的合法形式; 不碰容器高 (v26 已定),
            // 不会引发 100000 风暴。先 invalidate 再 sizeThatFits, 保证测高按新宽 re-wrap。
            if _ios15WRegrabbed, textStorage.length > 0 {
                layoutManager.invalidateLayout(forCharacterRange: NSMakeRange(0, textStorage.length), actualCharacterRange: nil)
            }
            // [V52-DEBT-PRE] 自愈判据用的**进入时**容器高快照。
            //
            // ★为什么必须取在撑高之前: v18 段紧跟着就把容器高撑到 _needH,
            //   所以下游任何「读当前容器高」的判据都看不到欠账状态 ——
            //   v38-A 就是这么变成死代码的(见函数 docstring)。把快照提前到
            //   这里, 撑高与自愈读的是**两个不同时刻的高度**, 于是不再互斥。
            // 纯只读快照, 不改任何几何。
            let _v52PreSVH = superview?.frame.size.height ?? 0
            let _needH = sizeThatFits(CGSize(width: _realW2, height: .greatestFiniteMagnitude)).height
            if _ios15WRegrabbed {
                layoutManager.ensureLayout(for: textContainer)
            }
            // [V50-LAIDW] "碎片已按目标宽定型"的记忆, **无条件**更新。
            //
            // 【为什么必须提出来 —— v49 实测 laidW=-1 出现 138/143 次】
            // 原先它被关在 `if _ios15WRegrabbed` 里, 而 `_ios15WRegrabbed`
            // 只表示"容器宽此刻偏离目标宽": 滑动时容器宽**恰好已经**是目标宽
            // ⇒ 条件不成立 ⇒ 记忆永不写入。
            // ⇒ 判据与执行互相拆台: `laidW` 空 ⇒ 下次
            // `abs(laidW - _realW2) > 0.5` 恒成立 ⇒ 每帧都判"该重排",
            //   却在 if 里跳过实际重排。而滑动正是最需要重排的时刻。
            //
            // 【为什么无条件写是安全的】
            //   记忆的语义 = "本视图最近一次拿到的目标宽是多少", 与本帧
            //   是否真的重排无关 —— `_realW2` 每帧都由 superview 宽算出,
            //   实测 147/147 都是 358, 是权威值。
            //   ★而 `ensureLayout` 绝不能无条件调: 它是排版开销,
            //     v30 的流式节流就是为它设的; 每帧调就是 v13/v34 抢宽翻车。
            //   ⇒ 本版只多写一个 CGFloat(零开销、幂等), 不新增排版调用。
            //
            // 【v47-REWRAP 标记保留在下方, 判据的 find 仍能定位到本段】
            // [V47-REWRAP] 行碎片已按 _realW2 定型, 记下来供下次比对。
            self.ios15LastLaidOutW = _realW2
            // [160648-TEXT] An unchanged layout must not dirty intrinsic again:
            // SwiftUI's next intrinsic query itself performs fitting/layout.
            // Content commits already invalidate explicitly in updateUIView.
            let needsIntrinsicUpdate = _widthChanged || _ios15WRegrabbed
                || abs(ios15LastNeededH - _needH) > 0.5
            ios15LastNeededH = _needH
            // [V50-LAIDW-DIAG] 纯诊断: 确认记忆这次真的写进去了
            // (v49 实测 138/143 是 -1, 装机后这里应恒为 358)。
            // ★故意放在 `ios15LastNeededH` 之后 —— v47 判据的纯度段到
            //   `sizeThatFits` 那行为止, 这里已在它之外。
            do {
                struct _LwDiag { static var last: CFTimeInterval = 0 }
                let _lw = CACurrentMediaTime()
                if _lw - _LwDiag.last > 0.5 {
                    _LwDiag.last = _lw
                    NSLog("[V50-LAIDW] laidW=%.1f regrabbed=%d len=%d",
                          self.ios15LastLaidOutW ?? -1,
                          _ios15WRegrabbed ? 1 : 0, self.textStorage.length)
                }
            }
            // [V42-LATCH-SET] 刷新闩锁的键与值。**直接覆盖, 不是取 max** ——
            // 每次成功测量都是当前内容的权威值; 取 max 会在视图复用时留下
            // 旧长文本的高度, 把新短文本撑出大片空白。详见 ios15LatchedNeedH 声明处。
            //
            // 【Swift 编译坑】这里同样可能落在 trailing closure 语境里, 所以
            // 属性引用一律写 `self.`, 与上面的 V42-GATE 保持同一防御口径。
            self.ios15LatchedNeedH = _needH
            self.ios15LatchLen = self.textStorage.length
            // [V43-LATCHW] 键里的宽度必须是**抢回后的净宽** _realW2, 不能存
            // textContainer.size.width(此刻是 SwiftUI 刚写下的脏宽 390)。
            // 两链不同源 -> 键在"抢回前/抢回后"之间反复失效 -> 退化成每次自测,
            // 而每次自测用的又是脏宽, 于是值也错。log11 证据: V42-MISS 102 次
            // vs V42-LATCH 103 次看似平衡, 但 THROTTLE 只命中 3 次, 说明
            // 绝大多数自测发生在"距上次自测 > 120ms"之后 —— 键压根没起作用。
            self.ios15LatchW = _realW2
            self.ios15LatchHash = self.textStorage.mutableString.hash
            if textStorage.length > 0, _needH > 1 {
                if frame.size.height < _needH - 0.5 {
                    var _hf = frame
                    _hf.size.height = _needH
                    frame = _hf
                    _didFix = true
                }
                if let _sv = superview, _sv.frame.size.height > 1, _sv.frame.size.height < _needH - 0.5 {
                    var _sf = _sv.frame
                    _sf.size.height = _needH
                    _sv.frame = _sf
                    _didFix = true
                }
                if needsIntrinsicUpdate {
                    invalidateIntrinsicContentSize()
                }
            }
            // [V38A-HEIGHTDEBT] 高度欠账自愈 — 见函数 docstring 的完整推导。
            //
            // 到这里 _needH 是**按抢回后的真实宽 _realW2** 走 sizeThatFits 得到的
            // 权威需求高; 上面那段已经尝试把 frame / superview 撑到它。但 SwiftUI
            // 下一 pass 会按被污染的 superview 宽(实测 1096)把高度压回去, 于是
            // frameH=1748.0 而 sv0 高只有 1299.67 —— 448.3pt 被 clipsToBounds 裁掉,
            // 末行整段不显示。日志 poll=true 19 次 + sv0 高度恒定 1299.67 = 拉锯从未赢。
            //
            // v18 改的是**结果**(frame), 赢不了 SwiftUI 的**布局诉求**; 这里补上
            // 诉求侧: 走 invalidateCellSizeIfNeeded 让 cell 高度按真实宽提交。
            if !_edgeTouch, _needH > 1, textStorage.length > 0,
               _v52PreSVH > 1,
               _v52PreSVH < _needH - 0.5 {
                // [V52-DEBT-PRE] 判据源从「当前容器高」换成「进入时快照」。
                // 撑高已把容器改到 _needH, 读当前高度永远看不见欠账 ⇒ 这道
                // 门自 v38-A 注入以来一次都没开过(装机日志 deferred debt
                // CONSUMED / HELD / DeferDebt OWED 三项全 0 次)。
                // 诊断: preSVH 是进入时的容器高, needH 是权威需求高, 二者之差
                // 即被裁掉的末行高度(装机实测 26.7 vs 49.0 ⇒ 差 22.3 ≈ 一行半)。
                // hits 若恒为 0 ⇒ 快照位置选错了(判据恒假), E 等于没做。
                struct _V52Log { static var last: CFTimeInterval = 0; static var hits: UInt = 0 }
                _V52Log.hits &+= 1
                let _v52Now = CACurrentMediaTime()
                if _v52Now - _V52Log.last > 0.5 {
                    _V52Log.last = _v52Now
                    NSLog("[V52-DEBT] preSVH=%.1f needH=%.1f debt=%.1f hits=%u len=%lu",
                          _v52PreSVH, _needH, _needH - _v52PreSVH,
                          _V52Log.hits, UInt(textStorage.length))
                }
                let _v38WasPending = deferredCorrectionPending
                // 借上游既有开关绕过 SKIP-DEDUPE 指纹早退(该 flag 的既有语义就是
                // "有欠账, 不许被指纹吞掉")。用完立刻还原, 不污染 deferSelfSizing 那条路。
                deferredCorrectionPending = true
                // [V53-C2] 把欠账告诉 cell, 让它的三条滑动期短路
                // (dedup / windowCached / seeded) 在欠账「熟」之后放行。
                // 装机铁证: preSVH 全程恒为 1004.0 而 needH 恒为 1272.3 ——
                // clearCachedHeight() 每帧都调, 高度却一动不动, 因为 A 路 dedup
                // 短路在所有其它短路之前无条件返回 lastComputedHeight(1004)。
                // 不上报的话 cell 完全不知道这个高度已经欠了 268.3pt(≈8 行)。
                _v53ReportDebtToCell(_needH - _v52PreSVH)
                invalidateCellSizeIfNeeded()
                deferredCorrectionPending = _v38WasPending
            } else {
                // [V53-C2] 欠账已清 ⇒ 通知 cell 复位计数, 否则 v53DebtSeenCount
                // 会永远停在 >=2, 让所有短路对该 cell 永久失效(退化成每帧
                // 全量重测, 正是 [ScrollDecel][cell-measure] 要压的成本)。
                _v53ReportDebtToCell(0)
            }
            if _didFix {
                struct _ClipFixLog { static var lastLog: CFTimeInterval = 0 }
                let _nowF = CACurrentMediaTime()
                if _nowF - _ClipFixLog.lastLog > 1.0 {
                    _ClipFixLog.lastLog = _nowF
                    AppLogger(category: "CellSize").info("[LEFT-CLIP-FIX v18] tcW " + String(describing: _tcOldW) + " -> " + String(describing: textContainer.size.width) + " sv0=" + String(describing: _svf0) + " (svW=" + String(describing: _svW) + " cvW=" + String(describing: _cvW) + " edge=" + String(describing: _edgeTouch) + " poll=" + String(describing: _polluted) + ") frameW=" + String(describing: frame.size.width) + " frameH=" + String(describing: frame.size.height) + " needH=" + String(describing: ios15LastNeededH) + " insetL=" + String(describing: textContainerInset.left) + " storageLen=" + String(describing: textStorage.length))
                }
            }
        }
        // [LEFT-CLIP-DIAG v2] 旧 relX=frameX-svFrameX 跨坐标系相减没有意义
        // (文本框在 x=16 容器内从 0 起永远触发)。改为低频打印自身几何,
        // 供验证双边裁字是否根除。
        // [V41-DEBT] pass 末尾回写侦测 — 见函数 docstring「诊断打穿 pass 内 vs pass 后」。
        // 与下面的 LEFT-CLIP-DIAG2 同一时刻采样、同一节流周期, 可逐条对照:
        //   DIAG2 高度 == needH  → 本pass 内修好了, 欠账是 SwiftUI 事后写回的
        //   V41-DEBT 触发        → 证实"事后写回"确实发生, 且欠账幅度是多少
        // 诊断挂在**一定执行**的位置(函数末尾无条件路径), 不像 v40 那样
        // 挂在"结果已修好"的分支里导致永远打不出来。
        if ios15LastNeededH > 1, (superview?.frame.size.height ?? 0) + 0.5 < ios15LastNeededH {
            struct _DebtLog { static var last: CFTimeInterval = 0; static var hits: UInt = 0 }
            struct _DebtSum { static var sum: CGFloat = 0; static var n: UInt = 0 }
            _DebtLog.hits &+= 1
            let _nowDebt = CACurrentMediaTime()
            if _nowDebt - _DebtLog.last > 5.0 {
                _DebtLog.last = _nowDebt
                _DebtSum.sum += ios15LastNeededH - (superview?.frame.size.height ?? 0)
                _DebtSum.n &+= 1
                NSLog("[V41-DEBT] passEnd svH=%.1f needH=%.1f debt=%.1f svW=%.1f hits=%u avgDebt=%.1f storageLen=%lu",
                      superview?.frame.size.height ?? 0, ios15LastNeededH,
                      ios15LastNeededH - (superview?.frame.size.height ?? 0),
                      superview?.frame.size.width ?? 0,
                      _DebtLog.hits,
                      _DebtSum.n > 0 ? _DebtSum.sum / CGFloat(_DebtSum.n) : CGFloat(0),
                      UInt(textStorage.length))
            }
        }
        struct _ClipDiag2 { static var lastLog: CFTimeInterval = 0 }
        let _nowD = CACurrentMediaTime()
        if _nowD - _ClipDiag2.lastLog > 5.0 {
            _ClipDiag2.lastLog = _nowD
            AppLogger(category: "CellSize").info("[LEFT-CLIP-DIAG2] frame=" + String(describing: frame) + " boundsO=" + String(describing: bounds.origin) + " tcW=" + String(describing: textContainer.size.width) + " svFrame=" + String(describing: (superview?.frame ?? .zero)) + " scroll=" + String(describing: isScrollEnabled) + " storageLen=" + String(describing: textStorage.length))
        }

        let currentWidth = textContainer.size.width
        let previousLayoutWidth = lastLayoutWidth

        // UAV may finish before the first layout of a new text view. Do not
        // clear its caches again for that same width. Keep the existing width
        // correction/recovery path when no attachment views were built yet.
        if Self.consumeAttachmentWidthChange(
            currentWidth,
            lastWidth: &lastLayoutWidth,
            attachmentWidth: lastUAVWidth,
            hasAttachmentViews: !attachmentViews.isEmpty
        ) {
            AppLogger(category: "AttachHotPath").info("[WIDTH-REFRESH] tv=\(String(describing: ObjectIdentifier(self))) previous=\(previousLayoutWidth) current=\(currentWidth) uav=\(self.lastUAVWidth) views=\(self.attachmentViews.count)")
            // [RotationFix] On a real width change (rotation / size class), the
            // Coordinator's per-width size cache may hold a stale entry for
            // this width that was written before content settled (e.g. while
            // a table attachment was still computing). Clearing forces the
            // next sizeThatFits to recompute, which is required for the
            // trailing-paragraph truncation seen on rotation back to portrait.
            // Also reset the invalidateCellSizeIfNeeded fingerprint so it
            // doesn't short-circuit when the storage length is unchanged.
            if let coord = (self.delegate as? SelectableMarkdownView.Coordinator) {
                coord.cachedSizes.removeAll(keepingCapacity: true)
            }
            lastSizedStorageLen = -1
            lastSizedWidth = -1
            // [RotationTableFix] Reset every TableAttachment's cached layout so
            // `computeLayout`'s "reuse cached columnWidths at new width"
            // branch doesn't keep returning the old portrait-width columns
            // when the bubble has expanded for the new orientation. Without
            // this, the rendered table view sticks at the pre-rotation width.
            // Also invalidate the layoutManager for each attachment's char
            // range so ensureLayout asks for fresh `attachmentBounds`.
            if let storage = self.textStorage as? NSTextStorage, storage.length > 0 {
                var ranges: [NSRange] = []
                storage.enumerateAttribute(.attachment, in: NSRange(location: 0, length: storage.length), options: []) { value, range, _ in
                    if let table = value as? TableAttachment {
                        table.invalidateCachedLayoutForWidthChange()
                        ranges.append(range)
                    }
                }
                if !ranges.isEmpty, let lm = self.layoutManager as? MinisLayoutManager {
                    for r in ranges {
                        lm.invalidateLayout(forCharacterRange: r, actualCharacterRange: nil)
                    }
                }
            }
            if !attachmentViews.isEmpty {
                refreshAttachmentViews()
            } else if hasUnrenderedAttachments {
                // Width just became available (e.g. UIHostingConfiguration finished layout)
                // but updateAttachmentViews was skipped earlier because width was 0.
                updateAttachmentViews()
                invalidateIntrinsicContentSize()
                invalidateCellSizeIfNeeded()
            } else {
                // No attachments — still need a fresh measurement so the cell
                // resizes for the new width. Without this, attachment-free
                // messages keep their pre-rotation height and clip trailing
                // lines.
                invalidateIntrinsicContentSize()
                invalidateCellSizeIfNeeded()
            }
            return
        }

        // Width unchanged — just re-position attachment views so their origins
        // match the freshly computed glyph bounding rects.  This corrects the
        // first-load case where updateAttachmentViews() runs before sizeThatFits
        // has set the correct textContainer size.
        guard !attachmentViews.isEmpty,
              let layoutManager = self.layoutManager as? MinisLayoutManager,
              let textStorage = self.textStorage as? NSTextStorage else { return }
        let fullRange = NSRange(location: 0, length: textStorage.length)

        // textContainer.size.height is already unconstrained (set above after
        // super.layoutSubviews), so boundingRect queries return correct positions
        // for all attachments including those near the end of the text.
        textStorage.enumerateAttribute(.attachment, in: fullRange, options: []) { value, range, _ in
            guard let attachment = value as? NSTextAttachment else { return }
            let attachId = ObjectIdentifier(attachment)
            guard let view = attachmentViewMap[attachId] else { return }
            let glyphRange = layoutManager.glyphRange(forCharacterRange: range, actualCharacterRange: nil)
            var boundingRect = layoutManager.boundingRect(forGlyphRange: glyphRange, in: self.textContainer)
            // [T-attachment-zero-origin 2026-05-23] Mirror the per-attachment
            // retry from updateAttachmentViews. If TextKit returns
            // boundingRect.origin == .zero here (stale controlCharacter glyph
            // property), an invalidateGlyphs + ensureLayout consistently
            // yields the real origin on the second query.
            var inlineOrigin = self.inlineAttachmentOrigin(
                for: attachment, characterRange: range,
                glyphRange: glyphRange, layoutManager: layoutManager)
            if boundingRect.origin == .zero {
                layoutManager.invalidateGlyphs(forCharacterRange: range, changeInLength: 0, actualCharacterRange: nil)
                layoutManager.ensureLayout(forCharacterRange: NSRange(location: 0, length: textStorage.length))
                let retryGlyphRange = layoutManager.glyphRange(forCharacterRange: range, actualCharacterRange: nil)
                let retry = layoutManager.boundingRect(forGlyphRange: retryGlyphRange, in: self.textContainer)
                if retry.origin != .zero {
                    boundingRect = retry
                    // [issue #117-4] Re-derive after the relayout — see the
                    // matching comment in updateAttachmentViews.
                    inlineOrigin = self.inlineAttachmentOrigin(
                        for: attachment, characterRange: range,
                        glyphRange: retryGlyphRange, layoutManager: layoutManager)
                }
            }
            // Only reposition if boundingRect has a valid origin (non-zero rect).
            // A zero rect means layout hasn't been computed yet — keep current position.
            // [issue #117-4] The gate stays keyed on boundingRect (the
            // "is layout ready" signal); only the value written changes.
            if boundingRect.origin != .zero || view.frame.origin == .zero {
                let target = inlineOrigin ?? boundingRect.origin
                if view.frame.origin != target {
                    view.frame.origin = target
                }
            }
        }
        #if DEBUG
        // [T-attachment-zero-origin] Capture render snapshot — disabled by default.
        let msgId = (self.delegate as? SelectableMarkdownView.Coordinator)?.renderer.messageId?.uuidString.prefix(8)
        MarkdownSnapshotCollector.captureIfEnabled(
            textView: self,
            phase: "afterLayoutSubviews",
            messageId: msgId.map(String.init),
            isMeasureView: false
        )
        // Also: full message-list capture so we can see the entire collection
        // state at the same moment a cell's textView finished layout.
        MessageListSnapshotCollector.captureIfEnabled(
            from: self,
            trigger: "mtv.layoutSubviews",
            triggerDetail: String(format: "%p", Int(bitPattern: Unmanaged.passUnretained(self).toOpaque()))
        )
        #endif
    }

    // MARK: Cell Self-Sizing Invalidation

    /// Called after content changes to detect height growth and invalidate the
    /// parent UICollectionView cell's self-sizing so the layout re-measures it.
    /// Without this, UIHostingConfiguration may not propagate height changes
    /// caused by nested @ObservedObject updates (e.g. AssistantBlock.content
    /// growing from 1 line to 2 lines during streaming).
    private let cellSizeLogger = AppLogger(category: "CellSize")

    /// Sum of `TableAttachment.contentGeneration` over every table attachment
    /// currently in `textStorage`, PLUS every `CodeBlockAttachment`'s
    /// `contentFingerprint`. Used as part of the cell-size dedup fingerprint
    /// so in-place attachment mutations defeat the early-exit even when
    /// textStorage.length is constant.
    ///
    /// [CodeGenDedup] Code blocks stream inside a single NSAttachmentCharacter
    /// exactly like tables: each chunk swaps in a fresh CodeBlockAttachment
    /// (new content hash) while storage length and width stay fixed, so the
    /// (storageLen, width, tableGenSum) fingerprint matched on every chunk and
    /// [SKIP-DEDUPE] pinned the host cell at its pre-stream height — the code
    /// view kept growing past the cell bounds and overlapped the neighbouring
    /// cell for the whole stream.
    private func currentTableGenerationSum() -> UInt64 {
        guard let storage = textStorage as? NSTextStorage, storage.length > 0 else { return 0 }
        var sum: UInt64 = 0
        storage.enumerateAttribute(.attachment, in: NSRange(location: 0, length: storage.length), options: []) { value, _, _ in
            if let table = value as? TableAttachment {
                sum &+= table.contentGeneration
            } else if let code = value as? CodeBlockAttachment {
                sum &+= UInt64(bitPattern: Int64(code.contentFingerprint))
            }
        }
        return sum
    }

    /// [T-ios-memo-key-ignores-render-state] How much vertical space this
    /// block's ASYNC attachments currently occupy, quantised to a stable
    /// integer.
    ///
    /// The height memo (`measuredHeightByContentKey`) is keyed on
    /// `block.content.count`. A LaTeX formula does not change that count when
    /// it renders — the markdown source `$P_A$` is byte-identical before and
    /// after MathJax turns it into a tall glyph — so a height measured while
    /// the formulas were still blank placeholders is stored under the SAME key
    /// as the finished layout, and is then seeded back onto the cell forever.
    /// Measured on device: cell frame 6166pt vs text canvas 7154.7pt, a 989pt
    /// (16%) deficit that never re-measured because the seed short-circuits
    /// `preferredLayoutAttributesFitting` before the real measure runs.
    ///
    /// Summing the rendered heights makes the key move exactly when the
    /// rendered geometry moves: 0 while every formula is an unrendered
    /// placeholder, non-zero and stable once they have all resolved. Rounded to
    /// whole points so sub-pixel jitter cannot churn the key.
    func asyncAttachmentRenderSignal() -> Int {
        guard let storage = textStorage as? NSTextStorage, storage.length > 0 else { return 0 }
        var total: CGFloat = 0
        storage.enumerateAttribute(.attachment, in: NSRange(location: 0, length: storage.length), options: []) { value, _, _ in
            if let math = value as? MathAttachment {
                total += math.renderedSize.height
            } else if let img = value as? ImageAttachment {
                // [T-ios-image-squish-memo-blind] Use the LOADED bitmap's
                // intrinsic height, not `img.bounds.height`. `bounds` is
                // NSTextAttachment's stored property — ImageAttachment only
                // overrides the attachmentBounds(for:) METHOD and never writes
                // the property, so it is permanently .zero and every image
                // contributed 0 here regardless of load state. The memo key
                // therefore never changed when images finished loading, and
                // MessageListLayout kept serving the height measured while the
                // images were still 200pt placeholders — the multi-image
                // "text overlaps the pictures" squish, the exact analogue of
                // the math bug this signal was built to fix (22df168cf).
                // The intrinsic height is 0 until loaded, non-zero and stable
                // once the bitmap is in (a later re-downsample changes it and
                // costs one extra re-measure, which is harmless).
                total += img.loadedImage?.size.height ?? 0
            } else if let video = value as? VideoAttachment {
                // [T-ios-video-squish] Same signal contract as images: the
                // thumbnail's intrinsic height is 0 until AVAssetImageGenerator
                // finishes, stable non-zero after. Without this branch the memo
                // key never moved when a video thumbnail landed — the exact
                // signal blindness 0d34dfa6c fixed for images, and worse here
                // because thumbnail generation is slower than image decode.
                total += video.thumbnail?.size.height ?? 0
            }
        }
        return Int(total.rounded())
    }

    func invalidateCellSizeIfNeeded() {
        guard textContainer.size.width > 1 else {
            return
        }
        // Re-entry guard: `cv.collectionViewLayout.invalidateLayout()` below
        // can synchronously re-enter `preferredLayoutAttributesFitting` →
        // `sizeThatFits` → `invalidateCellSizeIfNeeded`. Without this guard
        // a height that is still settling can spin for the full watchdog
        // window. [AttachHang defensive guard]
        if isInvalidatingCellSize {
            reentryGuardHits &+= 1
            cellSizeLogger.warning("[AttachHang][CellSize] RE-ENTRY BLOCKED hits=\(self.reentryGuardHits) tcW=\(String(format: "%.0f", self.textContainer.size.width)) lastH=\(String(format: "%.1f", self.lastComputedHeight))")
            return
        }
        // Fingerprint early-exit: when textStorage and width are unchanged
        // from the last successful measurement, the height can't have moved.
        // The full path below pays for `sizeThatFits` (~2-4ms on long
        // attributed strings) before discovering NOOP. Skipping here saves
        // that cost on every repeated call (SwiftUI reuse / didMoveToWindow
        // bursts each trigger an UAV chain that includes this).
        // [IOS15-FIX] Measure at the actual render width, but clamp the
        // proposed width to the collectionView's content width. On iOS 15 SwiftUI's
        // recursive layout passes transiently set bounds.width to bogus values
        // (895 / 1382 / 1e7); measuring at those makes sizeThatFits lay the text
        // out far too wide, returning a height that is far too short — the cell
        // commits that wrong height and the message body renders clipped / mis-
        // aligned ("不显示不对齐"). The text view always lives inside a
        // collection-view cell, so its real width can never exceed the
        // collectionView content width; clamp to that.
        let cvContentWidth = (findCollectionView()?.bounds.width ?? 0)
        let proposedMeasureW = bounds.width
        // [IOS15-FIX v17] 测量宽必须与渲染宽一致: 渲染端 (v14) 把正文视图钳到
        // cvW-32 (=358, 16pt 双边距) 排版, 测量若用更宽的 cvW(390) 或污染宽
        // (494/895) 算出的 cell 高度偏小 → 末行被拦腰裁断 ("上下一半一半");
        // 卡住的 252 正是按 494 污染宽排出的高度。统一钳到 cvW-32。
        // [V34-WIDTH] 测高宽优先用渲染端最近一次算出的真实 contentW, 严格 measure==render,
        // 且不受本函数里 bounds/inset 过渡态影响。无有效值时退回与渲染同构的 superview
        // 基准式。v32/v33 的独立式会在过渡态算出 390/326, 与渲染宽(358)分歧 → 双引擎
        // 高度忽大忽小 → "上下闪屏字体"。
        let measureWidth: CGFloat = {
            if let _lastW = ios15LastRenderContentW, _lastW > 200 { return _lastW }
            let _svWm = superview?.bounds.width ?? 0
            var _w = _svWm > 1 ? min(_svWm, cvContentWidth) : cvContentWidth
            if _svWm >= cvContentWidth - 1 { _w = max(_w - 32, 100) }  // 贴边: 视图占满, 文字区 = cvW-32
            return max(200.0, _w)
        }()
        // [IOS15-FIX] [IOS15-BADWIDTH-GUARD] 宽度兜底消毒: 若上面三分支仍落到离谱瞬态宽度
        // (1e7 / 2273 / 1382 等, 来自 SwiftUI 递归排版或 widthTracksTextView
        // 把 textContainer 设到 greatestFiniteMagnitude 再经 Guard 钳到 1e7),
        // 直接放弃本次测量, 避免写出荒谬 newHeight (850/712) 触发 FIRST-MEASURE
        // 死循环 -> 主线程卡死。集合视图 cell 真实宽度恒 < 2000, 这里以此封顶。
        if !(measureWidth.isFinite && measureWidth > 1 && measureWidth < 2000) {
            cellSizeLogger.info("[invalidateCell][SKIP-BADWIDTH] boundsW=\(String(format: "%.0f", bounds.width)) tcW=\(String(format: "%.0f", textContainer.size.width)) cvW=\(String(format: "%.0f", (findCollectionView()?.bounds.width ?? 0))) — unstable width, skip measure")
            return
        }

        // [TableGenDedup] Compute the sum of every TableAttachment's generation
        // counter. Streaming tables mutate rows in place without changing
        // textStorage.length, so the (storageLen, width) fingerprint alone
        // can't detect those mutations and would short-circuit the remeasure
        // — visible as a streaming table rendering only its first column
        // until the entire message stops streaming.
        let tableGenSum = currentTableGenerationSum()
        // [T-ios-defer-retry-never-consumed] A pending deferred correction must
        // NOT be swallowed by the fingerprint. The skip path left
        // `lastComputedHeight` at the stale value on purpose, so "fingerprint
        // matches" here does not mean "height is right" — it means the content
        // stopped changing (stream ended) while the height was still wrong.
        // Fall through to the real `sizeThatFits` so the correction can land.
        if lastSizedStorageLen >= 0,
           !deferredCorrectionPending,
           textStorage.length == lastSizedStorageLen,
           abs(measureWidth - lastSizedWidth) < 0.5,
           tableGenSum == lastSizedTableGenSum,
           lastComputedHeight > 0 {
            cellSizeLogger.info("[invalidateCell][SKIP-DEDUPE] storageLen=\(textStorage.length) measureW=\(String(format: "%.0f", measureWidth)) tcW=\(String(format: "%.0f", textContainer.size.width)) lastH=\(String(format: "%.1f", lastComputedHeight)) tableGen=\(tableGenSum) — fingerprint match, skipping sizeThatFits")
            return
        }
        // [V30-THROTTLE] 120ms 内的重复完整测高合并为一次延后补测
        // (log13: 流式期间每 token 一次全量 TextKit 排版, 主线程被占满)。
        if !deferredCorrectionPending {
            let _v30Now = CACurrentMediaTime()
            if _v30Now - ios15LastFullMeasureAt < 0.12 {
                if !ios15ThrottleRearmScheduled {
                    ios15ThrottleRearmScheduled = true
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.13) { [weak self] in
                        guard let self else { return }
                        self.ios15ThrottleRearmScheduled = false
                        self.invalidateCellSizeIfNeeded()
                    }
                }
                return
            }
            ios15LastFullMeasureAt = _v30Now
        }
        isInvalidatingCellSize = true
        defer { isInvalidatingCellSize = false }
        let newHeight = sizeThatFits(CGSize(width: measureWidth, height: .greatestFiniteMagnitude)).height
        // sizeThatFits clamps textContainer.size.height — restore it (only
        // when actually clamped, to avoid a redundant setSize: → fillLayoutHole).
        // [V54-C] 但「被钳了就恢复」这一条挡不住**每帧往返**: sizeThatFits 每次
        // 都会把高度钳回, 于是本行下一帧又恒真 ⇒ 每帧一次 setSize ⇒ 每帧一次
        // CoreText 全量排版(装机 setSize(358x2000) 跨 251 tick × 314 次)。
        // 判据: sizeThatFits 刚返回的 newHeight 已是**真实需求高**, 拿它跟
        // 容器高比 —— 装得下就没有容器外内容, 不需要解除约束。
        //
        // [V55-C] v54 这条判据**在稳态下恒真**, 所以它等于没加 —— 这就是
        // v54 的 setSize 不降反升(314/251tick → 524/415tick)的真因。
        // 算术: 稳态下 `bounds.height == newHeight`(sizeThatFits 返回的就是
        // 当前布局应有的高度), 于是 `newHeight + 2 > bounds.height`
        //        == `newHeight + 2 > newHeight` == **恒真**。
        // ⇒ 每个稳态帧都设哨兵 ⇒ 每帧一次全量排版。
        // ⚠ v55 初版猜的是「bounds 在哨兵态下变成 1.79e80」, **已被否证**:
        //    v54 全日志 tvH 最大 1631.0, bounds 读数无一接近 1.79e80 ——
        //    设哨兵写的是 textContainer.size.height, 不会反向污染 bounds。
        // ✔ 真正要引入的第三个量是「容器当前高度是否**已经是**哨兵」:
        //    已经解开的帧不再重复解, 这才切得断自循环。
        //    (换比较方向没用: `bounds.height + 2 < newHeight` 与原式等价。)
        // v55.2 的 `_v55notUnbound`(容器是否已是哨兵)已被装机数据否证:
        // 198 个 V46-ATTACH 样本里 tcH 为哨兵值的 = 0 个 ⇒ 恒为 true ⇒ 等于没判。
        // 改成与 UIKit 钳位口径对齐: 容器高确实装不下内容时才解约束。
        let _v55tcH = textContainer.size.height
        let _v54needUnbound2: Bool = _v55tcH + 2 <= newHeight
            && newHeight + 2 > max(bounds.height, 1)
        if _v54needUnbound2, textContainer.size.height < CGFloat.greatestFiniteMagnitude {
            textContainer.size.height = CGFloat.greatestFiniteMagnitude
        }
        let previousHeight = lastComputedHeight
        if abs(newHeight - previousHeight) <= 1 {
            // Unchanged — refresh the fingerprint so subsequent calls can
            // SKIP-DEDUPE, exactly as before.
            lastSizedStorageLen = textStorage.length
            lastSizedWidth = measureWidth
            lastSizedTableGenSum = tableGenSum
            // [T-ios-defer-retry-never-consumed] Do NOT clear
            // `deferredCorrectionPending` here. Reaching this branch means the
            // TEXT VIEW's own height is stable, but the debt we owe is on the
            // HOST CELL: the skip path returned before `cell.clearCachedHeight()`
            // + `invalidateLayout()`, so SelfSizingCell may still be serving the
            // pre-correction height even though this view now measures fine.
            // Clearing here is what made the first attempt at this fix a no-op —
            // the 0.6s backstop timer landed in this branch ~250ms before settle,
            // dropped the flag, and every subsequent `[SettleConsume]` reported
            // `pending=0` while the cell stayed wrong (device trace 11:25:50).
            // The debt is settled only where the correction is actually applied.
            if deferredCorrectionPending {
                // Clear the debt ONLY if the correction actually landed.
                // `applyCellCorrection` refuses while deferSelfSizing is open,
                // because its `invalidateLayout()` mid-scroll is exactly what
                // 879ce867's skip guards against. When it refuses, keep the flag
                // so the settle hook consumes it the moment the window closes —
                // the same "wait, don't drop it" contract the backstop timer
                // follows. Dropping it here regardless is what made the first
                // version of this fix a silent no-op.
                if applyCellCorrection() {
                    // [V53-C2] `applyCellCorrection()` 返回 true 只证明
                    // `clearCachedHeight()` + `invalidateLayout()` **调用成功**，
                    // 不证明 cell 的高度真的改了。v52 装机日志里它打印了 105 次
                    // `CONSUMED`，而同一 tick 的 `preSVH` 恒为 1004.0（欠 268.3pt）
                    // —— 105 次全是在宣告一个没落地的纠正。
                    //
                    // 病根在 A 路 dedup 短路：它只问「缓存里有没有高度、宽度
                    // 匹不匹配」，不知道这个高度欠账，于是 invalidate 之后立刻把
                    // 同一个欠账值又返回回来。v53 已让欠账「熟」之后短路放行，
                    // 但**这里仍不能只信返回值** —— 欠账尚未清掉时（第一次上报，
                    // 计数 < 2）短路依旧生效，cell 高度不会动。
                    //
                    // 因此改用**可验证的判据**：cell 的实际容器高必须已经达到
                    // 需求高（误差 1pt 内）才算真的还清。达不到就保持 pending，
                    // 交给下一 pass —— 那时 v53DebtSeenCount 已经 >= 2，
                    // 短路已放行，真实测量会把它顶到正确高度。
                    let _cellH = superview?.frame.size.height ?? 0
                    let _settled = _cellH > 1 && _cellH >= newHeight - 1
                    if _settled {
                        cellSizeLogger.info("[invalidateCell] deferred debt CONSUMED — view height stable at \(String(format: "%.1f", newHeight)), cell height \(String(format: "%.1f", _cellH)) reached it")
                        deferredCorrectionPending = false
                        _v53ReportDebtToCell(0)
                    } else {
                        // [V53-C2] 纠正未落地 —— 保持 pending 让下一 pass 重试,
                        // 并给 cell 再记一次欠账把计数推到「熟」, 逼它放行短路。
                        struct _V53HoldLog { static var last: CFTimeInterval = 0; static var n: UInt = 0 }
                        _V53HoldLog.n &+= 1
                        let _vn = CACurrentMediaTime()
                        if _vn - _V53HoldLog.last > 0.5 {
                            _V53HoldLog.last = _vn
                            NSLog("[V53-HOLD] cellH=%.1f need=%.1f stillShort=%.1f retries=%u len=%lu",
                                  _cellH, newHeight, newHeight - _cellH,
                                  _V53HoldLog.n, UInt(textStorage.length))
                        }
                        _v53ReportDebtToCell(newHeight - _cellH)
                    }
                } else {
                    cellSizeLogger.info("[invalidateCell] deferred debt HELD — view height stable at \(String(format: "%.1f", newHeight)) but deferSelfSizing still open; leaving it to settle")
                    armDeferredRemeasureBackstop()
                }
            }
            return
        }
        let delta = newHeight - previousHeight

        // [T-ios-lastcell-clip-defer-lost] Height genuinely moved. Decide the
        // defer-skip BEFORE consuming the measurement. The old order refreshed
        // the dedup fingerprint + lastComputedHeight first and THEN bailed on
        // deferSelfSizing / first-measure — after which every later call hit
        // [SKIP-DEDUPE] and the correction could never fire again. Combined
        // with SelfSizingCell's unbounded same-width height cache (which never
        // re-enters SwiftUI on its own), the cell stayed frozen at the
        // too-short first-commit height and clipsToBounds cropped the tail —
        // the "last message truncated mid-sentence, survives restart" repro
        // (A71D8A0D: CTFramesetter first-commit under-measured the 839-char
        // CJK block by ~1 line vs TextKit's later authoritative measure; the
        // cold-open auto-scroll glide kept deferSelfSizing=true at exactly the
        // moment this correction tried to run).
        let cvOpt = findCollectionView()
        let layout = cvOpt?.collectionViewLayout as? MessageListLayout
        let isDeferred = layout?.deferSelfSizing ?? false

        // When deferSelfSizing is active (user scrolling), skip the full layout
        // invalidation — it causes contentSize changes that push the streaming
        // cell into other cells during deceleration. The height change will be
        // picked up naturally via preferredLayoutAttributesFitting when the
        // deferred heights are flushed after scrolling ends.
        //
        // EXCEPTION: image-attachment placeholder→loaded transition. On cold
        // enter the auto `scrollToBottom` triggers a decel (deferSelfSizing=true)
        // *while* the inline images are still placeholders at 200pt. When an
        // image resolves from the memory cache (synchronous) and refreshes
        // attachments, sizeThatFits now returns the real height (e.g. 327pt).
        // If we skip invalidation here, the cell stays frozen at the 240pt
        // placeholder height and the UIImageView — which was laid out at the
        // correct 280pt by updateAttachmentViews — is clipped by the cell's
        // bounds, producing the "bottom truncated" symptom. The condition is
        // narrow: image attachment present AND a large growth (>30pt). This
        // preserves the existing defer behaviour for streaming text growth.
        // [AttachHang image-attachment defer escape]
        if isDeferred {
            // [T-ios-video-squish] Videos join the escape: a thumbnail landing
            // mid-scroll produces the same placeholder→real large delta as an
            // image load, and it used to be swallowed here (image-only check),
            // leaving the cell pinned short with content overlapping the
            // thumbnail. Video windows are longer (AVAssetImageGenerator),
            // so mid-scroll completion is MORE likely, not less.
            let cellHasGrowableMediaAttachment: Bool = {
                var found = false
                textStorage.enumerateAttribute(.attachment, in: NSRange(location: 0, length: textStorage.length), options: []) { value, _, stop in
                    if value is ImageAttachment || value is VideoAttachment {
                        found = true
                        stop.pointee = true
                    }
                }
                return found
            }()
            let isLargeGrowth = delta > 30
            // [IOS15-FIX-BLANK] A large NEGATIVE correction (tool console
            // output collapsing from full text into its card, long blocks
            // re-wrapping) that stays deferred during deferSelfSizing leaves a
            // multi-second blank void exactly where the reply renders. Removing
            // phantom space cannot overlap neighbouring cells the way a growth
            // can, so large shrinks are safe to apply immediately.
            if delta < -100 {
                cellSizeLogger.info("[CellSize] ALLOW through defer — large shrink " + String(format: "%.1f", delta) + " applies immediately (IOS15-FIX-BLANK)")
                // Fall through to the normal invalidate path below.
            } else if cellHasGrowableMediaAttachment && isLargeGrowth {
                cellSizeLogger.info("[AttachHang][CellSize] ALLOW through defer — media attachment placeholder→loaded growth prev=\(String(format: "%.1f", previousHeight))→new=\(String(format: "%.1f", newHeight)) delta=\(String(format: "%+.1f", delta))")
                // Fall through to the normal invalidate path below.
            } else {
                // [T-ios-lastcell-clip-defer-lost] Return WITHOUT touching the
                // fingerprint / lastComputedHeight / coord cache — the
                // correction is NOT consumed, so the next call re-measures and
                // retries. Streaming cost is unchanged: token growth mutates
                // storage length, which already defeats the fingerprint today.
                // Arm one guaranteed post-settle retry in case no further
                // measure call arrives after the glide ends.
                cellSizeLogger.info("[invalidateCell] SKIPPED — deferSelfSizing active (correction NOT consumed, delta=\(String(format: "%+.1f", delta)); will retry)")
                // [T-ios-defer-retry-never-consumed] Remember that a real
                // correction is owed. The authoritative consumer is
                // `consumeDeferredCorrectionIfNeeded()`, invoked the moment
                // `settleAfterInteraction` clears deferSelfSizing. The timer is
                // only a backstop for the mid-drag window (stream finishes while
                // the finger is still down), and it re-arms itself while that
                // window stays open — see armDeferredRemeasureBackstop.
                // [T-ios-defer-debt-offscreen] Mark WHEN the debt was created so
                // an unpaid one can be attributed later. `wasPending` shows the
                // debt is being re-owed (an earlier correction was still
                // outstanding), which is the signature of a long drag over
                // async-rendering content.
                let wasPending = deferredCorrectionPending
                cellSizeLogger.info("[DeferDebt] OWED delta=\(String(format: "%+.1f", delta)) attached=\(self.window != nil) reOwed=\(wasPending)")
                // [V54-B] 这里也把欠账上报给 cell。
                //
                // v53 的上报点只有一处(`[V53-C2]` 那行, 在 settle 侧), 而**本
                // 分支在它之前就 return 了**。装机日志铁证:
                //   V53-SHORT dedup=29 … debt=0.0     ← 恒为 0.0, 123/123 条
                //   V52-DEBT  preSVH=818.7 needH=1087.0 debt=268.3   ← 真有 268.3
                // 差值算得出来、却送不出去 ⇒ `v53PendingHeightDebt` 恒 0 ⇒
                // `v53NotePendingDebt` 走 `debt <= 1` 的复位分支 ⇒
                // `v53DebtSeenCount` 永远是 0 ⇒ `v53DebtIsRipe` 恒 false ⇒
                // 三条短路后面的 `!v53DebtIsRipe` 守卫**全部放行不了**。
                // 结果 A 路 dedup 独吞(装机 dedup=2307 / window=0 / live=0)
                // ⇒ C-2 完全没生效, `preSVH` 继续卡在 818.7。
                //
                // ★为什么这里必须补: 滚动期恰恰是欠账最大的时候(容器被拉高但
                // cell 高度没跟上), 也恰恰是唯一需要「放行真实测量」的时候。
                // 补在 settle 侧等于永远错过滚动期。
                _v53ReportDebtToCell(delta)
                deferredCorrectionPending = true
                armDeferredRemeasureBackstop()
                return
            }
        }

        // Commit the measurement: fingerprint + authoritative height + the
        // Coordinator's sizeThatFits width-bucket cache. Streaming code blocks /
        // tables grow inside a single NSAttachmentCharacter, so `textLen` stays
        // fixed and the `(width, textLen)`-keyed cache would otherwise return
        // the previous (smaller) height, pinning the cell. We already paid for
        // a real `sizeThatFits` here; sharing the result costs zero additional
        // TextKit work and lets the next `preferredLayoutAttributesFitting`
        // probe HIT the fresh value without another full relayout (the 8s hang
        // `d0d3ffc` fixed).
        lastSizedStorageLen = textStorage.length
        lastSizedWidth = measureWidth
        lastSizedTableGenSum = tableGenSum
        lastComputedHeight = newHeight
        // [T-ios-defer-retry-never-consumed] The correction is being committed
        // for real here, so the debt is settled. Clearing it re-arms the
        // fingerprint early-exit for subsequent calls (no permanent extra cost).
        if deferredCorrectionPending {
            deferredCorrectionPending = false
            cellSizeLogger.info("[invalidateCell] DEFERRED CORRECTION CONSUMED newH=\(String(format: "%.1f", newHeight)) delta=\(String(format: "%+.1f", delta))")
        }
        if let coord = self.delegate as? SelectableMarkdownView.Coordinator {
            // [JitterFix] Key by render width (measureWidth), matching the
            // SwiftUI sizeThatFits cache key. Using textContainer.size.width
            // here would insert under whichever stale probe width was last
            // committed, missing future render-width cache lookups.
            // [T-ios-lastcell-clip-defer-lost] REPLACE the whole bucket dict
            // instead of upserting one key: stale near-width buckets (±2pt
            // probe rounding) written by the CTFramesetter fast path would
            // otherwise be copied back over this authoritative TextKit height
            // by sizeThatFits' near-width reuse, re-pinning the cell short.
            let widthKey = Int(measureWidth.rounded())
            coord.cachedSizes.removeAll(keepingCapacity: true)
            coord.cachedSizes[widthKey] = newHeight
            // [T-ios-lastcell-clip-defer-lost] Key the cache generation by the
            // RAW MARKDOWN length — sizeThatFits gates hits on
            // `bindingLen == cachedSizeMarkdownCount`, and bindingLen is the
            // raw `markdown` binding's NSString length. The old write used
            // textStorage.length (the RENDERED length), which never equals
            // bindingLen once markdown syntax is stripped — so this
            // authoritative TextKit height was permanently unreachable and the
            // correction re-measure fell back to the CTFramesetter path (the
            // short height), re-pinning the cell.
            let bindingLenForKey = rawMarkdown.isEmpty
                ? textStorage.length
                : (rawMarkdown as NSString).length
            coord.cachedSizeMarkdownCount = bindingLenForKey
        }

        // First measurement (previousHeight == 0): normally the layout queries
        // the cell naturally during the initial pass and no invalidation is
        // needed. BUT if the host cell has ALREADY committed a conflicting
        // height (cold-load: the SwiftUI sizeThatFits probe committed a
        // CTFramesetter-measured height that disagrees with this TextKit
        // measure by a line), that commit is frozen by SelfSizingCell's
        // same-width cache and MUST be invalidated here — this is the only
        // correction point. Threshold 8pt: above the ~4pt vertical padding
        // delta between the markdown view and its cell, below one text line.
        if previousHeight <= 0 {
            guard let cell = findCell() as? SelfSizingCell,
                  cell.bounds.height > 4,
                  // [IOS15-FIX] 仅当文本实测高度比已提交 cell 高度更高(有末行裁切
                  // 风险)时才纠偏。newH < cellH 表示 cell 比文本需要的高(多余空间
                  // 不可见, 无害); 原来的 abs() 在 newH<cellH 时也 invalidate, 但
                  // preferredLayoutAttributesFitting 的 reconcile 取 max() 永远
                  // 维持较高的 cellH → 每次纠偏都不被采纳 → 109.3↔100.3 永久震荡
                  // (日志实测), 持续喂 DeferDebt OWED/CONSUME 循环参与 setSize 风暴。
                  (newHeight - cell.bounds.height) > 8 else { return }
            cellSizeLogger.info("[invalidateCell] FIRST-MEASURE CORRECTION cellH=\(String(format: "%.1f", cell.bounds.height)) newH=\(String(format: "%.1f", newHeight)) — cell committed a conflicting height, invalidating")
        }

        // Clear SelfSizingCell's cached height so preferredLayoutAttributesFitting
        // re-measures instead of returning the stale cached value. Without this,
        // the precalcHeight-based initial measurement (from applySnapshot) gets
        // locked in, even though the actual TextKit layout produced a different height.
        if let cell = findCell() as? SelfSizingCell {
            cell.clearCachedHeight()
        }

        cvOpt?.collectionViewLayout.invalidateLayout()
    }

    /// [T-ios-defer-retry-never-consumed] Backstop for the settle-driven
    /// consumer, and the reason the 0.6s timer is kept rather than deleted.
    ///
    /// `deferSelfSizing` has exactly one setter — `scrollViewWillBeginDragging`
    /// — and both exits of that gesture (`didEndDragging(willDecelerate:false)`
    /// and `didEndDecelerating`) run `settleAfterInteraction`, which clears the
    /// flag and immediately calls `consumeDeferredCorrectionIfNeeded()`. So the
    /// event path covers the normal case. What it does NOT cover is the window
    /// while the finger is still down: if the stream finishes mid-drag, the
    /// correction would otherwise wait for the user to lift their finger.
    ///
    /// The original timer (879ce867) fired exactly once. If it landed while the
    /// drag was still in progress it hit the same skip branch, cleared
    /// `pendingDeferredRemeasure`, and never re-armed — so the backstop silently
    /// gave up precisely when it was needed. Re-schedule instead while the
    /// window is still open, bounded so a stuck flag cannot tick forever.
    private func armDeferredRemeasureBackstop(attempt: Int = 0) {
        guard !pendingDeferredRemeasure else { return }
        guard attempt < Self.maxDeferredRemeasureAttempts else {
            cellSizeLogger.info("[invalidateCell] backstop GAVE UP after \(attempt) attempts — leaving the debt to the settle hook")
            return
        }
        pendingDeferredRemeasure = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { [weak self] in
            guard let self else { return }
            self.pendingDeferredRemeasure = false
            // Debt already paid (settle got there first, or a natural measure
            // call consumed it) — nothing to do.
            guard self.deferredCorrectionPending else { return }
            let stillDeferred = (self.findCollectionView()?.collectionViewLayout
                as? MessageListLayout)?.deferSelfSizing ?? false
            if stillDeferred {
                // Window still open: re-measuring now would just hit the same
                // skip branch. Wait another interval instead of giving up.
                self.armDeferredRemeasureBackstop(attempt: attempt + 1)
                return
            }
            self.invalidateCellSizeIfNeeded()
        }
    }

    /// Bound on `armDeferredRemeasureBackstop` re-arming (~6s of drag). Past
    /// that the settle hook is the only consumer, which is correct: a drag that
    /// long always ends in `settleAfterInteraction`.
    private static let maxDeferredRemeasureAttempts = 10

    /// [T-ios-defer-retry-never-consumed] Drop the host cell's frozen height and
    /// ask the layout to re-flow. Same two statements the normal commit path
    /// ends with, extracted so the "view height already stable, but the CELL is
    /// still stale" case can apply the correction without pretending to
    /// re-measure. That case is real: after a skip, SwiftUI may re-render the
    /// text view to the right height on its own while `SelfSizingCell` keeps
    /// serving the pre-correction value from its width-matched cache (which
    /// b4268586 made unbounded), so the cell never asks again.
    ///
    /// Returns false when the deferSelfSizing window is still open, in which
    /// case NOTHING was applied and the caller must keep the debt.
    ///
    /// The guard lives here rather than at the call site so it covers every
    /// caller, including future ones. It is not optional politeness: this method
    /// ends in `invalidateLayout()`, and 879ce867's skip exists precisely because
    /// a full layout invalidation mid-scroll "causes contentSize changes that
    /// push the streaming cell into other cells during deceleration" — i.e.
    /// running it inside the window can produce the very overlap this whole
    /// change set is removing. The `abs(delta) <= 1` caller sits ~40 lines ABOVE
    /// the `isDeferred` gate in `invalidateCellSizeIfNeeded`, so it does not
    /// inherit that protection, and `updateUIView` calls into that path on every
    /// SwiftUI re-render — including while a finger is down mid-stream.
    @discardableResult
    private func applyCellCorrection() -> Bool {
        let deferred = (findCollectionView()?.collectionViewLayout
            as? MessageListLayout)?.deferSelfSizing ?? false
        guard !deferred else { return false }
        if let cell = findCell() as? SelfSizingCell {
            cell.clearCachedHeight()
        }
        findCollectionView()?.collectionViewLayout.invalidateLayout()
        return true
    }

    /// [T-ios-defer-retry-never-consumed] Consume a correction that was skipped
    /// during a deferSelfSizing window. Called by the message list's Coordinator
    /// at settle, right after it sets `deferSelfSizing = false` — the first
    /// moment the correction can actually be applied.
    ///
    /// This is what makes the "will retry" promise real. The 0.6s timer alone
    /// could not keep it: it fires on a fixed delay that may still land inside
    /// the drag, and even when it lands correctly the fingerprint early-exit
    /// swallows it once the stream has stopped changing the text storage.
    /// `deferredCorrectionPending` bypasses that early-exit, so this call
    /// re-measures for real.
    func consumeDeferredCorrectionIfNeeded() {
        // [V53-DEBT] 判据源从「flag 是否为 true」换成「**cell 是否真的欠账**」。
        //
        // 装机铁证（v52，len=56 那条「新会话第一段」）：
        // ```
        // V44-TEXTFRAME   tvH=83.3 svAfter=83.3           ← 视图侧正确
        // V52-DEBT        preSVH=61.3 needH=83.3 debt=22.0 ← cell 侧欠 22pt
        // ```
        // ★引日志同样**不带方括号** —— 见上面 applyCellCorrection 的说明:
        //   老判据对带方括号的标记名做裸 count(), 注释里照抄会把它顶爆。
        //
        // `preSVH=61.3` 从第 1 帧一直到第 168 帧**从未变过** —— 每个新会话的
        // 第一段都立刻进入欠账状态且永不退出（用户原话：「每次重新开始新的
        // 对话第一段总是卡字」）。22pt ≈ 半行，正是录屏 `f_010` 里第一段第二行
        // 只剩上半的原因。
        //
        // 为什么 flag 早就是 false：v52 的 CONSUMED 判据只验 `applyCellCorrection()`
        // 的返回值（调用成功就宣告还清），于是它**提前把 flag 清了**，
        // `guard deferredCorrectionPending` 直接把这个视图挡在门外。
        // v53 改了 CONSUMED 判据（要 cell 实际高达标才清），但已经空转耗尽的
        // 那批视图仍需要一条不依赖 flag 的入口 —— 就是这里。
        //
        // 代价可控：只在「settle 时刻 + 确实欠账 > 1pt」时才做一次真实测量，
        // 正常视图走 `guard` 早退，零额外开销。
        let _need = sizeThatFits(CGSize(width: lastSizedWidth > 1 ? lastSizedWidth : bounds.width,
                                        height: .greatestFiniteMagnitude)).height
        let _cellH = superview?.frame.size.height ?? 0
        // [V64R-INNER-SURPLUS] Device repro 08:30:27/43, len=365: TextKit
        // needs 457pt, the immediate host is already 457pt, but this text
        // view remains 723pt and its collection cell is cached at 774pt.
        // Looking only at _cellH misses this surplus and the cached cell never
        // receives the first shrink that V31 now permits. Repair only a
        // settled, visible, non-streaming text row at the drag/decel settle
        // hook; do not change heights during SwiftUI's KVO layout pass.
        if _need > 4, frame.height - _need > 80,
           abs(_cellH - _need) < 8,
           let cell = findCell() as? SelfSizingCell,
           let cv = findCollectionView(),
           let ip = cv.indexPath(for: cell),
           let layout = cv.collectionViewLayout as? MessageListLayout,
           !layout.deferSelfSizing, !layout.isStreamingCell(ip.item),
           cell.bounds.height - _need > 80 {
            let oldTextHeight = frame.height
            let oldCellHeight = cell.bounds.height
            var corrected = frame
            corrected.size.height = _need
            frame = corrected
            // Evict the SwiftUI representable's own size cache as well as the
            // UIKit cell cache: it can otherwise return the old 723pt answer
            // immediately and write the same 774pt cell height back.
            if let coord = delegate as? SelectableMarkdownView.Coordinator {
                coord.cachedSizes.removeAll()
            }
            invalidateIntrinsicContentSize()
            // The host has an independent V61 high-water lock; reset only
            // this cell's hosting instance after its own TextKit confirms the
            // oversized text view. Separate untagged host readings are not
            // assumed to belong to this row.
            var hostAncestor: UIView? = superview
            var resetHosts = 0
            while let view = hostAncestor, view !== cell {
                if let host = view as? IOS15HostingHeightResettable {
                    host.resetIOS15HostingHeightForConfirmedShrink()
                    resetHosts += 1
                }
                hostAncestor = view.superview
            }
            cell.clearCachedHeight()
            layout.invalidateHeight(at: ip.item)
            if let key = cell.contentKey {
                layout.invalidateMemo(forKey: SelfSizingCell.renderQualifiedKey(key, for: cell))
            }
            cellSizeLogger.info("[V64R-INNER-SURPLUS] idx=\(ip.item) text=\(String(format: "%.1f", oldTextHeight))→\(String(format: "%.1f", frame.height)) host=\(String(format: "%.1f", _cellH)) need=\(String(format: "%.1f", _need)) cellWas=\(String(format: "%.1f", oldCellHeight)) hostResets=\(resetHosts)")
            layout.invalidateLayout()
            return
        }
        let _debt = _need - _cellH
        let _stillOwing = _cellH > 1 && _need > 1 && _debt > 1
        // [V62-SURPLUS] 盈余(cell 比 need 高 40pt+)同样触发 settle 纠正 ——
        // 收缩没有欠账通道那样的撑高驱动, 没有这条 invalidate 就没人重问
        // cell 高度, 三条短路返回的 337/384 会永远留在布局里(空白留存)。
        let _v62oversized = _cellH > 1 && _need > 1 && (_cellH - _need) > 40
        // [V63-UNCYCLE] 打破 v53/v62 的循环依赖, 让「第二拍」真的能到来。
        //
        // 【实测铁证】装机日志 debt= 唯一取值 {0.0}, live= 唯一取值 {0}:
        //   debt 只在本函数(settle 时刻)上报, 而本函数的 guard 又依赖欠账
        //   是否成立 ⇒ 要放行测量需 debt 熟, debt 熟需 settle, settle 需先
        //   放行测量 —— 环。v53DebtSeenCount 因此永远停在 1, 第二拍从未到来,
        //   三条短路永远命中 ⇒ 高度锁死旧值(798→903→1057→1205→1336→1518,
        //   6 次全 cached=true)。
        //
        // 【本条做什么】_v63drift 不看 debt 计数, 只看**当前 cell 高与真实
        // 测量之差**是否够大(>8pt, 8 = 排除行高/间距级噪声)。够大就直接
        // 放行, 不等计数成熟。根因 A(V63-INTSIZE/V63-UPDATE)把 invalidate
        // 通道修好后, 这里再给一把不依赖计数的兜底 —— 双管齐下。
        // 阈值 8pt 故意小于 v61-MONO 的 8pt 容差同量级: 只拦"真的差很多"。
        let _v63drift = _cellH > 1 && _need > 1 && abs(_cellH - _need) > 8
        guard deferredCorrectionPending || _stillOwing || _v62oversized || _v63drift else { return }
        // [V53-DEBT] 把欠账告诉 cell, 逼它的滑动期短路放行(见 _v53ReportDebtToCell)。
        // [V62-SURPLUS] 盈余时上报负 debt, 喂给 cell 的盈余镜像计数走向「熟」。
        _v53ReportDebtToCell(_stillOwing || _v62oversized ? _debt : 0)
        cellSizeLogger.info("[DeferDebt] CONSUME — paying deferred correction attached=\(self.window != nil) stillOwing=\(_stillOwing) cellH=\(String(format: "%.1f", _cellH)) need=\(String(format: "%.1f", _need))")
        invalidateCellSizeIfNeeded()
    }

    // MARK: Blockquote Bars

    override func draw(_ rect: CGRect) {
        super.draw(rect)
        drawBlockquoteBars(in: rect)
    }

    private func drawBlockquoteBars(in rect: CGRect) {
        guard let context = UIGraphicsGetCurrentContext(),
              let textStorage = self.textStorage as? NSTextStorage,
              let layoutManager = self.layoutManager as? MinisLayoutManager else { return }

        let theme = SelectableMarkdownTheme()
        let fullRange = NSRange(location: 0, length: textStorage.length)

        // Collect contiguous blockquote spans and compute their union bounding rects.
        // Multiple attributed-string ranges may have the same depth but different styling
        // (bold, italic, etc.), so we merge adjacent ranges into one continuous bar.
        struct BarSpan {
            let depth: Int
            var rect: CGRect
        }
        var spans: [BarSpan] = []

        // Helper: process a single non-attachment character range for bar drawing.
        //
        // Uses per-line fragment `usedRect`s (not `boundingRect(forGlyphRange:)`)
        // so the resulting span excludes trailing paragraphSpacing. Without this,
        // when a blockquote is followed by a paragraph containing inline code
        // that wraps, the bar overshoots into the next paragraph.
        func addBarSpan(depth: Int, range: NSRange) {
            let glyphRange = layoutManager.glyphRange(forCharacterRange: range, actualCharacterRange: nil)
            guard glyphRange.length > 0 else { return }

            var spanRect: CGRect = .null
            layoutManager.enumerateLineFragments(forGlyphRange: glyphRange) { _, usedRect, _, _, _ in
                spanRect = spanRect.isNull ? usedRect : spanRect.union(usedRect)
            }
            guard !spanRect.isNull, spanRect.height > 0 else { return }

            if let last = spans.last, last.depth == depth,
               spanRect.minY <= last.rect.maxY + 2 {
                spans[spans.count - 1].rect = last.rect.union(spanRect)
            } else {
                spans.append(BarSpan(depth: depth, rect: spanRect))
            }
        }

        textStorage.enumerateAttribute(.blockquoteDepth, in: fullRange, options: []) { value, range, _ in
            guard let depth = value as? Int, depth > 0 else { return }
            // [T-blockquote-bar-attachment-holes] Measure the WHOLE quoted
            // range, attachment characters included. This used to split the
            // range at every attachment character, which fragmented the span
            // before it was ever drawn — a quote containing only a code block
            // produced no span at all and therefore no bar. Attachment glyphs
            // occupy real line fragments inside the quote, so including them is
            // what makes the bar span the quote's true extent.
            addBarSpan(depth: depth, range: range)
        }

        // Draw each bar as ONE continuous run.
        //
        // [T-blockquote-bar-attachment-holes] This used to punch holes wherever
        // an attachment view's frame overlapped the span *on the Y axis only* —
        // it never checked whether the attachment actually intersected the bar
        // in X (x = depth*13 + 1, width 3). That broke the bar for every
        // attachment kind: a code block indents by `quoteDepth * 13` and never
        // covers the bar at all, yet still cut it; inline math and inline
        // images punched a line-height gap nowhere near the bar; and a quote
        // holding only a code block lost its bar entirely.
        //
        // No clipping is needed. Attachments are SUBVIEWS and therefore
        // composite above `draw(_:)`, so wherever one is genuinely opaque over
        // the bar it already hides it — exactly what the punch-out did — while
        // the transparent regions (a code card's 13pt left inset) now keep the
        // continuous bar they should always have had.
        //
        // The same fix was applied to MarkdownRenderView in e235132f, but that
        // view has no call sites; this is the copy the chat actually renders
        // through, which is why OpenMinis#123 stayed reproducible after it.
        for span in spans {
            let height = span.rect.maxY - span.rect.minY
            guard height > 1 else { continue }
            context.saveGState()
            context.setFillColor(theme.blockquoteBarColor.cgColor)
            for d in 1...span.depth {
                let x = CGFloat(d - 1) * 13 + 1
                let barRect = CGRect(x: x, y: span.rect.minY, width: 3, height: height)
                context.addPath(UIBezierPath(roundedRect: barRect, cornerRadius: 2).cgPath)
            }
            context.fillPath()
            context.restoreGState()
        }
    }
}

// MARK: - SelectableMarkdownView (UIViewRepresentable)

/// SwiftUI wrapper for the UITextView-based selectable Markdown renderer.
struct SelectableMarkdownView: UIViewRepresentable {
    let markdown: String
    /// Only set on standalone, uncached table chunks in an adaptive export.
    var exportTableWidth: CGFloat?
    var cachedContent: MarkdownContent?
    var cachedAttributedString: NSAttributedString?
    /// Optional owning assistant message id. When set, inline image tap
    /// gestures route to a paged gallery of all markdown-embedded images in
    /// that message. Leave nil for standalone markdown rendering.
    var messageId: UUID?
    /// Optional block identity for table slot-cache keying. In V3
    /// cell-per-block, each AssistantBlock has its own UUID — using it as
    /// the slot key guarantees uniqueness even when two tables in the same
    /// message have identical content.
    var blockId: UUID?
    /// Called when the user taps a blank (non-link, non-code) area of the text view.
    /// The CGPoint is the tap location in **window coordinates**.
    var onTapBlank: ((CGPoint) -> Void)?
    /// Called when the user picks "Copy Screenshot" from the text selection menu.
    var onCopyScreenshot: (() -> Void)?
    /// [T-selection-menu-minis-tts] "Read from Start" (whole reply) via Minis TTS.
    var onReadAloud: (() -> Void)?
    /// [T-selection-menu-minis-tts] "Read Selection" (selected text) via Minis TTS.
    var onSpeakText: ((String) -> Void)?
    @Environment(\.openURL) private var openURL

    func makeCoordinator() -> Coordinator {
        let coord = Coordinator()
        // [TableIdentityFix] When the same messageId remounts a fresh
        // Coordinator (cell reuse / SwiftUI body re-evaluation), hand the
        // new Coordinator the previously-cached renderer for that message.
        // Without this every cell reuse produces a fresh renderer →
        // fresh TableAttachment objects → layoutManager sees attachments
        // with no identity continuity and keeps the early-stream glyph
        // rects cached.
        if let mid = messageId, let existing = SelectableMarkdownView.rendererCache[mid] {
            coord.renderer = existing
            SelectableMarkdownView.touchRenderer(mid)
        } else if let mid = messageId {
            SelectableMarkdownView.rendererCache[mid] = coord.renderer
            SelectableMarkdownView.touchRenderer(mid)
        }
        return coord
    }

    /// [TableIdentityFix] Per-message renderer cache: keyed by `messageId`,
    /// kept across Coordinator recreations so TableAttachment identity (and
    /// the streaming `update(...)` path) survives SwiftUI body re-evaluations
    /// / cell reuses that throw away the previous Coordinator. Without this
    /// we observed up to 6 distinct Coordinators (each with its own renderer
    /// + fresh attachments) inside a single streaming response — every
    /// throwaway one writing new attachments into textStorage and leaving
    /// the layout manager with stale glyph rects for the early small-table
    /// state. The cache uses a regular dictionary because the keys are
    /// stable across the chat session and entries are cheap; in practice
    /// it grows at the rate of unique assistant messages in the live chat.
    /// [T-renderer-cache-bounded] It used to be exactly that — an unbounded
    /// dictionary with no removal path anywhere in the app. "Entries are cheap"
    /// held per entry, but the map is keyed by MESSAGE id and lives on the
    /// type, so it was reclaimed by nothing: not by leaving a chat, not by
    /// ViewModelCache eviction (which is keyed by session), not by a memory
    /// warning. Every assistant message rendered since launch kept its
    /// renderer, and with it the attachments and layout it had built.
    ///
    /// Now bounded by an LRU cap, and drained explicitly on the three
    /// occasions the owner disappears: a message goes away, a session's VM is
    /// released, or the system asks for memory back.
    @MainActor private static var rendererCache: [UUID: MarkdownNSRenderer] = [:]

    /// LRU order for `rendererCache`, oldest first.
    @MainActor private static var rendererLRU: [UUID] = []

    /// Renderers kept resident. Sized for "a long conversation the user is
    /// actively scrolling" — well past a screenful so scrolling back never
    /// re-parses, but far below the unbounded growth this replaces.
    @MainActor private static let rendererCacheCap = 80

    /// Record a renderer as most-recently-used and trim the tail.
    @MainActor
    private static func touchRenderer(_ id: UUID) {
        if let i = rendererLRU.firstIndex(of: id) { rendererLRU.remove(at: i) }
        rendererLRU.append(id)
        while rendererLRU.count > rendererCacheCap, let oldest = rendererLRU.first {
            rendererLRU.removeFirst()
            rendererCache.removeValue(forKey: oldest)
        }
    }

    /// Drop one message's renderer. Safe to call for an id that was never
    /// cached. Called from `AIChatViewModel.releaseRenderState`.
    ///
    /// Dropping is always safe: the renderer is a CACHE. The next render for
    /// this message simply builds a fresh one — which is the same thing that
    /// happens today for any message that was never rendered. What the cache
    /// buys is attachment identity ACROSS coordinator recreations within one
    /// live message; a message whose VM has been released is not live.
    @MainActor
    static func dropRenderer(for messageId: UUID) {
        guard rendererCache.removeValue(forKey: messageId) != nil else { return }
        if let i = rendererLRU.firstIndex(of: messageId) { rendererLRU.remove(at: i) }
    }

    /// Drop every cached renderer. Wired to the same memory-warning hook
    /// ViewModelCache / BrowserTabPool / ThumbnailCache already use.
    @MainActor
    static func dropAllRenderers() -> Int {
        let n = rendererCache.count
        rendererCache.removeAll()
        rendererLRU.removeAll()
        return n
    }

    func makeUIView(context: Context) -> SelectableMarkdownTextView {
        // A reused coordinator must finish the OLD storage before owning a new view.
        context.coordinator.fadeAnimator.cancelAll()
        context.coordinator.fadeTextView = nil
        context.coordinator.cancelDeferredRender()
        let textView = SelectableMarkdownTextView()
        textView.delegate = context.coordinator
        textView.setContentHuggingPriority(.required, for: .vertical)
        textView.setContentCompressionResistancePriority(.required, for: .vertical)
        // [V60-ZHAO-MAKE] 初建即 sane(zhaoxiufei 3ccdff6 同款):
        // SwiftUI 首趟布局问尺寸时容器宽已是净宽, 不再从 1e7 初值起步。
        let defaultWidth = exportTableWidth ?? (UIScreen.main.bounds.width - 32)
        textView.textContainer.size = CGSize(width: defaultWidth, height: .greatestFiniteMagnitude)
        context.coordinator.lastMarkdown = ""
        context.coordinator.openURL = openURL
        textView.onTapBlank = onTapBlank
        textView.onCopyScreenshot = onCopyScreenshot
        textView.onReadAloud = onReadAloud
        textView.onSpeakText = onSpeakText
        #if DEBUG
        // [T-ios-markdown-rerender-burst] makeUIView creates a FRESH textView +
        // resets lastMarkdown="", forcing the next updateUIView through a full
        // re-render (the markdown != lastMarkdown dedup can never hit on a brand
        // new view). Log rnd (coordinator's renderer id) so we can count
        // makeUIView churn against the [RND] burst — same rnd across many
        // [MK-VIEW] => SwiftUI is re-creating the view for a reused coordinator.
        let rId = String(ObjectIdentifier(context.coordinator.renderer).hashValue & 0xFFFFFF, radix: 16)
        AppLogger(category: "MarkdownRenderer").info("[MK-VIEW] new textView rnd=\(rId)")
        #endif
        return textView
    }

    static func dismantleUIView(_ textView: SelectableMarkdownTextView, coordinator: Coordinator) {
        coordinator.fadeAnimator.cancelAll()
        coordinator.fadeTextView = nil
        coordinator.cancelDeferredRender()
    }

    func updateUIView(_ textView: SelectableMarkdownTextView, context: Context) {
        let updateStart = CFAbsoluteTimeGetCurrent()
        // [T-stream-fade-ios15] iOS 15 也走逐字淡入。之前这里对 iOS 15 直接把
        // 动画取消掉，导致 15.5 上整段文字一次性贴上去（用户 2026-10-26 报「一大段
        // 内容直接一片出来」）。淡入只改 foregroundColor 的 alpha，不触发布局，
        // iOS 15 的 TextKit 1 同样适用；真正需要收尾的地方（整块重排、宽度变化）
        // 下面各自有 cancelAll。
        context.coordinator.openURL = openURL
        textView.onTapBlank = onTapBlank
        textView.onCopyScreenshot = onCopyScreenshot
        textView.onReadAloud = onReadAloud
        textView.onSpeakText = onSpeakText

        let currentFontSize = FontSettings.shared.scaledMessage(16.5)
        let fontChanged = context.coordinator.lastFontSize != currentFontSize

        // [V60-ZHAO-UPD] 每次更新前容器宽 sane 兜底(zhaoxiufei 3ccdff6 同款):
        // 上一趟若有任何路径把容器宽写成垃圾值(<=1 或 >=100_000),
        // 在本轮排版前用 bounds/屏宽-32 拉回, 不让垃圾宽进排版。
        if textView.textContainer.size.width <= 1 || textView.textContainer.size.width >= 100_000 {
            let fallbackW = textView.bounds.width > 1 && textView.bounds.width < 100_000 ? textView.bounds.width : (UIScreen.main.bounds.width - 32)
            textView.textContainer.size = CGSize(width: fallbackW, height: .greatestFiniteMagnitude)
        }

        // [AttachHotPath] updateUIView entry — only log when this textView has
        // image attachments in its renderer's cache (the only scenario that can
        // trigger the streaming + image re-layout problem). Skips noise from
        // pure-text blocks.
        let imgCacheN = context.coordinator.renderer.imageAttachmentCache.count
        if imgCacheN > 0 {
            let prevLen = context.coordinator.lastMarkdown.count
            let curLen = markdown.count
            let isAppend = curLen > prevLen && markdown.hasPrefix(context.coordinator.lastMarkdown)
            AppLogger(category: "AttachHotPath").info("[UPD] entry imgCache=\(imgCacheN) prevLen=\(prevLen) curLen=\(curLen) Δ\(curLen - prevLen) appendOnly=\(isAppend ? 1 : 0) fontChanged=\(fontChanged ? 1 : 0)")
        }

        // [RotationTableFix] Detect (markdown unchanged + width changed) — the
        // rotation path. SwiftUI calls updateUIView with the textView already
        // at the new textContainer width, but `markdown` is unchanged so the
        // guard below early-returns. Without this branch the TableAttachment
        // cachedLayout never invalidates and the rendered table sticks at the
        // old portrait column widths. We invalidate just the attachment caches
        // (not a full re-render) so the next layout pass asks for fresh
        // `attachmentBounds` at the new width and makeView rebuilds the
        // SelectableTableView with the new columns.
        let _curW = textView.textContainer.size.width
        let _prevW = context.coordinator.lastRenderedWidth
        let _widthChanged = _curW > 1 && _prevW > 1 && abs(_curW - _prevW) > 0.5
        if _widthChanged && markdown == context.coordinator.lastMarkdown && !fontChanged {
            // [WordFade] Width change (rotation) re-lays-out everything; snap
            // any mid-fade words to full opacity so none stick translucent.
            context.coordinator.fadeAnimator.cancelAll()
            if let storage = textView.textStorage as? NSTextStorage, storage.length > 0 {
                var ranges: [NSRange] = []
                storage.enumerateAttribute(.attachment, in: NSRange(location: 0, length: storage.length), options: []) { value, range, _ in
                    if let table = value as? TableAttachment {
                        table.invalidateCachedLayoutForWidthChange()
                        ranges.append(range)
                    }
                }
                if !ranges.isEmpty, let lm = textView.layoutManager as? MinisLayoutManager {
                    for r in ranges {
                        lm.invalidateLayout(forCharacterRange: r, actualCharacterRange: nil)
                    }
                }
            }
            context.coordinator.cachedSizes.removeAll(keepingCapacity: true)
            textView.updateAttachmentViews()
            textView.invalidateIntrinsicContentSize()
            textView.setNeedsLayout()
            textView.invalidateCellSizeIfNeeded()
        }
        if _curW > 1 {
            context.coordinator.lastRenderedWidth = _curW
        }
        guard markdown != context.coordinator.lastMarkdown || fontChanged else {
            let shouldRecover = textView.window != nil
                && textView.needsAttachmentRecovery
                && !textView.hasScheduledRecoveryForCurrentContent

            if shouldRecover {
                textView.hasScheduledRecoveryForCurrentContent = true
                DispatchQueue.main.async { [weak textView] in
                    guard let textView, textView.window != nil else { return }
                    textView.updateAttachmentViews()
                    textView.invalidateIntrinsicContentSize()
                    textView.setNeedsDisplay()
                    textView.setNeedsLayout()
                }
            }
            // [DIAG-RENDER-1] markdown matches lastMarkdown — no re-render.
            // If the cell appears empty, it means the PREVIOUS updateUIView call
            // set lastMarkdown but didn't actually render the text (e.g. was skipped
            // due to background state, or attributedText was empty/truncated).
            if !markdown.isEmpty && (textView.attributedText?.length ?? 0) == 0 {
                AppLogger(category: "StreamDiag").info("[RENDER] ⚠️ EMPTY-DESPITE-MATCH markdown len=\(markdown.count) lastMarkdown len=\(context.coordinator.lastMarkdown.count) attrText len=\(textView.attributedText?.length ?? 0) window=\(textView.window != nil) — CELL APPEARS EMPTY")
            }
            return
        }

        // [DIAG-RENDER-2] Three paths based on application state:
        //   .background                   → defer (always; final streaming
        //                                   frame would otherwise be blank
        //                                   until SwiftUI re-evaluates)
        //   .inactive ≥ 30s               → defer (long-running .inactive is
        //                                   indistinguishable from background
        //                                   for watchdog purposes — commit
        //                                   e6efac23 fixed crashes here)
        //   .inactive < 30s               → render normally (control center
        //                                   swipe, incoming call banner,
        //                                   app-switcher peek — short enough
        //                                   that the scene-transition
        //                                   watchdog window has settled)
        //   .active                       → render normally (falls through)
        //
        // Deferred frames are stashed on the coordinator and replayed by the
        // didBecomeActive observer once applicationState is genuinely
        // `.active` again, so the expensive setAttributedText + ensureLayout
        // pass never runs while the watchdog is timing.
        let appState = UIApplication.shared.applicationState
        let inactiveDuration: TimeInterval = appState == .inactive
            ? (context.coordinator.inactiveEnteredAt.map { Date().timeIntervalSince($0) } ?? 0)
            : 0
        let shouldDefer: Bool = {
            switch appState {
            case .background: return true
            case .inactive: return inactiveDuration >= 30.0
            default: return false
            }
        }()
        if shouldDefer {
            context.coordinator.deferRender(markdown) { [weak textView] in
                guard let textView else { return }
                // Defeat the content-hash skip so the deferred frame actually
                // re-renders even if an intervening pass set the same hash.
                context.coordinator.lastRenderedContentHash = nil
                self.updateUIView(textView, context: context)
            }
            return
        }
        let oldMarkdown = context.coordinator.lastMarkdown
        context.coordinator.lastMarkdown = markdown

        if fontChanged {
            context.coordinator.renderer.updateFontSize(currentFontSize)
            context.coordinator.lastFontSize = currentFontSize
            context.coordinator.lastRenderedContentHash = nil
            // Math images are rendered at a specific font size — clear stale caches.
            context.coordinator.renderer.mathAttachmentCache.removeAll()
            textView.clearAllAttachmentViews()
        }

        // [T-ios-reuse-cachewipe] Identity of what we are about to render.
        // Prefer `blockId` — under V3 cell-per-block a single message spans
        // many text views, so `messageId` alone would report "same content"
        // for two different blocks of one message.
        let contentId = blockId ?? messageId
        let previousContentId = context.coordinator.lastContentId
        context.coordinator.lastContentId = contentId
        // True only when this view is being recycled onto DIFFERENT content.
        // `previousContentId == nil` is a first render, not a reuse.
        let isDifferentContent = contentId != nil
            && previousContentId != nil
            && contentId != previousContentId

        // [T-ios-reuse-cachewipe] `isNewMessage` is a misnomer: it only asks
        // whether the new text is a prefix-extension of the old. That is a
        // sound "content was rewritten" test DURING STREAMING, but it is also
        // trivially true whenever a cell is recycled onto an unrelated message
        // — and recycling is exactly what a large jump (the "previous turn"
        // button) produces en masse.
        //
        // Field evidence (2026-08-13, three separate reports): 9 rapid
        // prevUserTurn taps traversed ~58,000pt; each one recycled cells and
        // tripped this branch, so `oldLen/newLen` jumped between the lengths
        // of entirely different messages (3998→1702, 3866→4014). Every hit
        // dropped the math cache and tore down every attachment view, so all
        // the LaTeX in the newly-shown message had to re-render
        // asynchronously; each completion called back into
        // `updateAttachmentViews + invalidateCellSize`, producing 57
        // FIRST-MEASURE CORRECTIONs oscillating 7733↔8066 without converging.
        // Screenshots caught the midpoint: text laid out for not-yet-rendered
        // formulas while tool-card / table / code-block attachment views still
        // sat at their pre-teardown coordinates — the "collapse".
        //
        // So only take the destructive path for a genuine same-content
        // rewrite. A recycled view gets the rebuild path below instead, which
        // reuses the prebuilt attributed string and lays out synchronously.
        let isContentRewrite = !oldMarkdown.isEmpty
            && !markdown.hasPrefix(oldMarkdown)
            && !isDifferentContent
        if isDifferentContent {
            // Recycled onto different content. The caches are keyed per
            // message/block and the incoming content brings its own, so the
            // previous occupant's attachment VIEWS must go — but we must not
            // strand the text in a laid-out-without-attachments state the way
            // the wipe branch did. `clearAllAttachmentViews` is paired with a
            // synchronous re-layout below (the `cachedAttributedString` fast
            // path), so the very first frame this view presents already has
            // its attachments positioned.
            //
            // Deliberately NOT cleared: the renderer's per-content caches
            // (image/video/audio/code/math). They are keyed by content hash,
            // so the incoming block simply misses them and renders its own;
            // wiping them would throw away entries the PREVIOUS occupant will
            // want the moment it scrolls back into view — that repeated
            // discard-and-re-render is what drove the burst.
            context.coordinator.fadeAnimator.cancelAll()
            textView.clearAllAttachmentViews()
            // Force the render below to actually run: the incoming content may
            // hash-collide with whatever this view last drew.
            context.coordinator.lastRenderedContentHash = nil
        }
        if isContentRewrite {
            // [WordFade] The storage is about to be rebuilt from scratch; any
            // in-flight fade ranges are stale. Drop them before the rewrite.
            context.coordinator.fadeAnimator.cancelAll()
            // [AttachHotPath] If this fires DURING streaming (i.e. between
            // tokens of the same message), it means markdown.hasPrefix(oldMarkdown)
            // returned false despite being the same message — every
            // ImageAttachment is destroyed and recreated on the next render,
            // ObjectIdentifier changes, and updateAttachmentViews rebuilds
            // every UIImageView. This is the smoking gun if it appears in
            // the streaming log stream.
            let imgN = context.coordinator.renderer.imageAttachmentCache.count
            let vidN = context.coordinator.renderer.videoAttachmentCache.count
            let audN = context.coordinator.renderer.audioAttachmentCache.count
            let codeN = context.coordinator.renderer.codeBlockAttachmentCache.count
            let tailOld = String(oldMarkdown.suffix(40)).replacingOccurrences(of: "\n", with: "⏎")
            let headNew = String(markdown.prefix(40)).replacingOccurrences(of: "\n", with: "⏎")
            // [T-ios-reuse-cachewipe] `sameId=true` is the invariant this
            // branch now guarantees: a wipe may only happen for content that
            // kept its identity. A cross-message oldLen/newLen jump here
            // means the identity check regressed.
            let idStr = contentId?.uuidString.prefix(8) ?? "nil"
            AppLogger(category: "AttachHotPath").info("[CACHE-WIPE] contentRewrite id=\(idStr) sameId=true — clearing img=\(imgN) vid=\(vidN) aud=\(audN) code=\(codeN) oldLen=\(oldMarkdown.count) newLen=\(markdown.count) oldTail=\"\(tailOld)\" newHead=\"\(headNew)\"")
            let renderer = context.coordinator.renderer
            renderer.imageAttachmentCache.removeAll()
            renderer.videoAttachmentCache.removeAll()
            renderer.audioAttachmentCache.removeAll()
            renderer.codeBlockAttachmentCache.removeAll()
            renderer.codeBlockContentHashes.removeAll()
            // HangFix(2026-05-14) — DO NOT wipe tableAttachmentCache /
            // tableAttachmentLRU. They are keyed by contentHash with a
            // 64-entry LRU bound; identical tables across messages
            // legitimately share the same TableAttachment instance (and
            // its precomputed `cachedLayout`), which is the only thing
            // that prevents a 6-table cell from costing seconds inside
            // `attachmentBounds` on every typesetter pass.
            renderer.mathAttachmentCache.removeAll()
            textView.clearAllAttachmentViews()
        }

        let prepStart = CFAbsoluteTimeGetCurrent()
        // REPRO-FIX(2026-05-16): split off in-flight table tail before
        // markdown parsing. The plain suffix is appended below after
        // markdown rendering completes; it bypasses cmark entirely so no
        // inline syntax (`*`, `**`, `` ` ``, `_`) inside the partial
        // table cells is parsed during streaming.
        //
        // Don't split once the message has finished streaming — the
        // presence of either a prebuilt `cachedAttributedString` or a
        // prebuilt `cachedContent` is the finalised-message signal sent
        // by `AIChatViewModel.cacheAttributedString(for:)`. After that
        // point cmark must see the full markdown so a trailing
        // un-terminated `|...|` final row (no trailing `\n`) is still
        // rendered as a real table row.
        let _isFinalised = cachedAttributedString != nil || cachedContent != nil
        let _splitForUpdate = _isFinalised ? (prefix: markdown, plainSuffix: "") : splitStreamingTableTail(markdown)
        let _hasPlainSuffix = !_splitForUpdate.plainSuffix.isEmpty
        let prepared = prepareMarkdownForRender(_splitForUpdate.prefix)
        // If we split off a suffix, the prebuilt cache (which was rendered
        // from the full markdown) no longer matches what we'll render —
        // force a fresh MarkdownContent parse and skip cachedContent.
        let content = (_hasPlainSuffix ? nil : cachedContent) ?? MarkdownContent(prepared)
        let prepElapsed = (CFAbsoluteTimeGetCurrent() - prepStart) * 1000
        // Image-related diagnostics — only walk the parsed block tree when
        // the raw markdown actually contains image syntax. The block walk
        // is O(N) over every node in every block, which on long messages
        // becomes a measurable chunk of every updateUIView pass (and
        // updateUIView runs on each SwiftUI body re-evaluation, so it
        // multiplies during streaming and self-sizing measurement loops).
        let imageMatches = MinisRegex.ranges(markdown, "!\\[([^\\]]*)\\]\\(([^)]+)\\)")
        if !imageMatches.isEmpty {
            for match in imageMatches {
                let matchStr = String(markdown[match])
                imgLogger.info("[MinisImage][StreamParse] image markdown found: \(matchStr)")
            }
            let imageBlockCount = content.blocks.flatMap { Self.collectImageNodes(from: $0) }.count
            if imageBlockCount > 0 {
                imgLogger.info("[MinisImage][StreamParse] parsed \(imageBlockCount) image node(s) from \(content.blocks.count) block(s), markdownLen=\(markdown.count)")
            }
        }

        var hasher = Hasher()
        hasher.combine(cachedContent != nil ? cachedContent!.blocks.hashValue : markdown.hashValue)
        hasher.combine(FontSettings.shared.scaledMessage(16.5))
        let contentHash: Int = hasher.finalize()
        if contentHash == context.coordinator.lastRenderedContentHash {
            // [DIAG-RENDER-3] Content hash matches — skip re-render.
            // If text was already set correctly, this is fine. But if
            // attributedText is empty despite matching hash, we have a bug.
            if !markdown.isEmpty && (textView.attributedText?.length ?? 0) == 0 {
                AppLogger(category: "StreamDiag").info("[RENDER] ⚠️ HASH-MATCH-BUT-EMPTY markdown len=\(markdown.count) hash=\(contentHash) attrText len=0 — SKIPPING RENDER OF NON-EMPTY CONTENT")
            }
            if textView.textContainer.size.width > 1 {
                textView.updateAttachmentViews()
            }
            return
        }
        #if DEBUG
        // [T-ios-markdown-rerender-burst] Hash MISS — log why so we can tell if
        // the content hash is genuinely changing each updateUIView (unstable
        // hash input) vs lastRenderedContentHash being reset between calls.
        // Gated to non-streaming messages with prebuilt cache so it only fires
        // on the scroll-rerender case, not live streaming.
        if cachedContent != nil || cachedAttributedString != nil {
            let prev = context.coordinator.lastRenderedContentHash
            let usingBlocks = cachedContent != nil
            AppLogger(category: "MarkdownRenderer").info("[RND-MISS] hash=\(contentHash) prev=\(prev.map(String.init) ?? "nil") src=\(usingBlocks ? "blocks" : "markdown") hasPlainSuffix=\(_hasPlainSuffix) fontChanged=\(fontChanged) mdLen=\(markdown.count)")
        }
        #endif
        context.coordinator.lastRenderedContentHash = contentHash

        let renderStart = CFAbsoluteTimeGetCurrent()
        let renderer = context.coordinator.renderer
        let attributed: NSAttributedString
        let usedCache: Bool
        // [TablePathFix] When the prebuilt attributed string contains a
        // TableAttachment we must NOT use it — the cached path comes from
        // `AIChatViewModel.cacheAttributedString(for:)` which uses a fresh
        // `MarkdownNSRenderer` each call and therefore creates a *new*
        // TableAttachment object every flush. During streaming this
        // detaches the live attachments from the coordinator's
        // `tableAttachmentCache` (which is what `update()` mutates with
        // proper `contentGeneration` bumps and `cachedLayout = nil` resets).
        // The visible symptom is the "table rendered as a single column"
        // / "stale layout cached for old probe width" case logged via
        // [TableDiag]. Falling through to `coord.renderer.render` preserves
        // TableAttachment object identity across renders, so `update()`
        // works as intended and the layout manager sees the correct bounds.
        let prebuiltHasTable: Bool = {
            guard let prebuilt = cachedAttributedString, prebuilt.length > 0 else { return false }
            var found = false
            prebuilt.enumerateAttribute(.attachment, in: NSRange(location: 0, length: prebuilt.length), options: []) { value, _, stop in
                if value is TableAttachment {
                    found = true
                    stop.pointee = true
                }
            }
            return found
        }()
        // REPRO-FIX(2026-05-16): when we split off an in-flight plain
        // suffix above, the prebuilt cache covers the wrong content —
        // bypass it and re-render so the appended suffix lives in the
        // current view's storage (the prebuilt was for the full markdown).
        if let prebuilt = cachedAttributedString, !fontChanged, !prebuiltHasTable, !_hasPlainSuffix {
            attributed = prebuilt
            usedCache = true
        } else {
            renderer.messageId = messageId
            renderer.blockId = blockId
            let renderedBody = autoreleasepool {
                renderer.render(blocks: content.blocks)
            }
            if _hasPlainSuffix {
                let mut = NSMutableAttributedString(attributedString: renderedBody)
                let suffixAttrs: [NSAttributedString.Key: Any] = [
                    .font: UIFont.systemFont(ofSize: FontSettings.shared.scaledMessage(16.5)),
                    .foregroundColor: UIColor.label,
                ]
                mut.append(NSAttributedString(string: _splitForUpdate.plainSuffix, attributes: suffixAttrs))
                attributed = mut
            } else {
                attributed = renderedBody
            }
            usedCache = false
        }
        // Walk every inline image attachment so we can:
        //   1. patch `messageId` (the cached path via renderMarkdownBlocks
        //      creates attachments without one)
        //   2. invalidate any stale bitmap if the underlying file was
        //      rewritten since the attachment last loaded (size+mtime
        //      fingerprint mismatch). Skips the on-disk stat for
        //      non-minis schemes.
        attributed.enumerateAttribute(.attachment,
                                      in: NSRange(location: 0, length: attributed.length),
                                      options: []) { value, _, _ in
            if let exportTableWidth, let table = value as? TableAttachment {
                table.exportTableWidth = exportTableWidth
            }
            guard let att = value as? ImageAttachment else { return }
            if let messageId { att.messageId = messageId }
            if let loadedFp = att.loadedFingerprint {
                let currentFp = minisMediaCacheKey(for: att.source)
                if loadedFp != currentFp {
                    imgLogger.info("[MinisImage][CachedAttr] FINGERPRINT CHANGED src=\(att.source) old=\(loadedFp) new=\(currentFp) — invalidating cached image")
                    att.invalidateLoadedImage()
                }
            }
        }
        let renderElapsed = (CFAbsoluteTimeGetCurrent() - renderStart) * 1000

        let assignStart = CFAbsoluteTimeGetCurrent()
        // [AttachHotPath] Append-only fast path: when the new attributed string
        // is a strict extension of what's already in textStorage, only replace
        // the tail. The prefix's glyphs / line fragments / attachment bounds
        // stay laid out — TextKit doesn't re-call attachmentBounds for the
        // image attachments in the prefix, which was the per-token hot path
        // (see `[IMG][BOUNDS]` log series climbing into the hundreds during
        // streaming).
        // [WordFade] Compute the freshly-revealed character range BEFORE we
        // mutate storage, using a pure STRING-prefix diff — exactly how
        // Microsoft's SwiftStreamingMarkdown keys its per-word fade
        // (`newContentLength = attr.length - oldLength`). This is deliberately
        // decoupled from the append fast path below: the fade must fire whether
        // or not the attributed-string fast path is taken, and the renderer's
        // attribute churn (CJK NSFont fallback, NSOriginalFont, fresh paragraph
        // styles) must NOT gate it. We only require the OLD text to be a literal
        // prefix of the NEW text — true for every streamed token. [T-ios-word-fade-animation]
        var fadeRevealRange: NSRange? = nil
        if let oldStorage = textView.textStorage as? NSTextStorage,
           oldStorage.length > 0,
           attributed.length > oldStorage.length {
            let oldStr = oldStorage.string as NSString
            let newStr = attributed.string as NSString
            // [T-stream-fade-lcp] 用最长公共前缀，而不是要求「旧串是新串的严格前缀」。
            //
            // 流式渲染时，Markdown 每补全一层结构（换行收尾、加粗/编号/引用标记
            // 被解析掉、行尾空格被裁掉），渲染出来的字符串都会在中间改几个字，
            // 严格前缀比较立刻失败 → fadeRevealRange 为 nil → 这一批不淡入。
            // 中文回答里这种现象极频繁，结果就是用户看到的「一大段字一下子全部
            // 出现」（2026-10-27 反馈）。改按公共前缀切：只把真正新增的那一段
            // 拿去淡入，中间改动一两个字也不影响。
            let common = Self.commonPrefixLength(oldStr, newStr)
            if newStr.length > common {
                // 只在「新增区域」里淡入；万一整篇被重排，最多重塑尾部 1200 字，
                // 不把一整篇长文重新淡一遍。
                let maxReveal = 1200
                var start = common
                if newStr.length - start > maxReveal { start = newStr.length - maxReveal }
                fadeRevealRange = NSRange(location: start, length: newStr.length - start)
            }
        }

        var fastPathTaken = false
        var newAttachInTail = 0
        if let oldStorage = textView.textStorage as? NSTextStorage,
           oldStorage.length > 0,
           attributed.length > oldStorage.length {
            let prefixLen = oldStorage.length
            let newPrefix = attributed.attributedSubstring(from: NSRange(location: 0, length: prefixLen))
            // isEqual on NSAttributedString compares both string AND attribute
            // dictionaries (including attachment object identity). Since the
            // renderer reuses ImageAttachment objects via imageAttachmentCache,
            // a token-only append produces an identical prefix here. Ignore the
            // TextKit-injected NSOriginalFont / substituted NSFont so CJK
            // streams (whose laid-out prefix differs only by font fallback)
            // still take the fast path instead of a full re-render.
            let _oldPrefix = oldStorage.attributedSubstring(from: NSRange(location: 0, length: prefixLen))
            if Self.prefixesEqualIgnoringFontSubstitution(newPrefix, _oldPrefix) {
                let tailRange = NSRange(location: prefixLen, length: 0)
                let tail = attributed.attributedSubstring(from: NSRange(location: prefixLen, length: attributed.length - prefixLen))
                tail.enumerateAttribute(.attachment, in: NSRange(location: 0, length: tail.length), options: []) { v, _, _ in
                    if v != nil { newAttachInTail += 1 }
                }
                oldStorage.beginEditing()
                oldStorage.replaceCharacters(in: tailRange, with: tail)
                oldStorage.endEditing()
                fastPathTaken = true
            }
        }
        if !fastPathTaken {
            // Finish OLD ranges before replacing storage; cancelling afterwards
            // would paint their saved colors onto the NEW content at stale offsets.
            context.coordinator.fadeAnimator.cancelAll()
            textView.attributedText = attributed
        }

        // [WordFade] 两条赋值路径都要排动画（iOS 15 起同样启用，见文件顶部
        // [T-stream-fade-ios15]）。
        // Schedule only AFTER the old generation has been cancelled and assigned.
        if let revealRange = fadeRevealRange,
           let liveStorage = textView.textStorage as? NSTextStorage {
            context.coordinator.fadeTextView = textView
            context.coordinator.fadeAnimator.scheduleAnimation(for: revealRange, in: liveStorage)
        }
        let assignElapsed = (CFAbsoluteTimeGetCurrent() - assignStart) * 1000
        textView.rawMarkdown = markdown
        textView.invalidateTextMeasurementKeys()
        textView.resetAttachmentRecoveryState()
        // [HangRepro] Record the full markdown just assigned to this
        // textView so a subsequent main-thread hang (caught by
        // HangDetector) can dump the actual input that triggered the
        // typesetter feedback loop. Bounded ring of last 10 entries.
        StreamingHangLogger.shared.recordAssignedText(
            messageId: messageId,
            markdown: markdown,
            attrLen: attributed.length,
            path: fastPathTaken ? "fast-append" : "full-assign"
        )

        // Walk attachments that mutated their content in place (currently
        // TableAttachment via `update(...)`) and invalidate JUST those
        // character ranges in the layout manager. With identity-stable
        // attachments TextKit otherwise keeps the cached attachment-bounds
        // (and therefore the wrong rendered height) for the table.
        if let storage = textView.textStorage as? NSTextStorage {
            let storageLen = storage.length
            if storageLen > 0 {
                storage.enumerateAttribute(.attachment,
                                           in: NSRange(location: 0, length: storageLen),
                                           options: []) { value, range, _ in
                    if let table = value as? TableAttachment, table.needsLayoutInvalidation {
                        textView.layoutManager.invalidateLayout(forCharacterRange: range, actualCharacterRange: nil)
                        table.needsLayoutInvalidation = false
                    }
                }
            }
        }

        let layoutStart = CFAbsoluteTimeGetCurrent()
        var ensureLayoutMs: Double = 0
        if fastPathTaken {
            // Prefix is already laid out. Don't ensureLayout the whole range —
            // TextKit will lay out the appended tail on demand. setNeedsLayout
            // is enough so the text view re-draws and re-measures intrinsic size.
            textView.setNeedsLayout()
        } else if (cachedContent != nil || cachedAttributedString != nil) && textView.textContainer.size.width > 1 {
            // Bounded slow-path layout: only ensure the visible glyph range
            // plus a small overscan. Replacing the full-range ensureLayout
            // here was the second prong of the NSTypesetter watchdog fix —
            // even when the fast path is missed (e.g. a new attachment
            // appeared in the prefix), we no longer pay O(N) layout cost
            // synchronously on the main thread for the entire message.
            let tEnsure = CFAbsoluteTimeGetCurrent()
            let containerSize = textView.textContainer.size
            let visibleRect: CGRect
            if textView.bounds.width > 1, textView.bounds.height > 1 {
                visibleRect = CGRect(x: 0, y: 0, width: containerSize.width, height: textView.bounds.height + 800)
            } else {
                visibleRect = CGRect(x: 0, y: 0, width: containerSize.width, height: 1200)
            }
            let visibleGlyphRange = textView.layoutManager.glyphRange(forBoundingRect: visibleRect,
                                                                     in: textView.textContainer)
            if visibleGlyphRange.length > 0 {
                textView.layoutManager.ensureLayout(forGlyphRange: visibleGlyphRange)
            } else {
                textView.setNeedsLayout()
            }
            ensureLayoutMs = (CFAbsoluteTimeGetCurrent() - tEnsure) * 1000
        } else {
            textView.setNeedsLayout()
        }
        textView.invalidateIntrinsicContentSize()
        textView.setNeedsDisplay()
        textView.invalidateCellSizeIfNeeded()
        let layoutElapsed = (CFAbsoluteTimeGetCurrent() - layoutStart) * 1000
        // [WATCHDOG-DIAG] Log when updateUIView's ensureLayout runs long — this
        // is the other hot site that can burn main-thread wall-clock time.
        if ensureLayoutMs >= 50 || attributed.length >= 10_000 {
        }

        let attachStart = CFAbsoluteTimeGetCurrent()
        // When fast path was taken AND no new attachment was introduced in the
        // appended tail, existing attachment views' character indices are
        // unchanged, their boundingRects are stable, and we can skip the full
        // updateAttachmentViews enumeration. If a new attachment did appear
        // (rare during text streaming after an image), fall through to refresh.
        let skipAttachUpdate = fastPathTaken && newAttachInTail == 0
        if skipAttachUpdate {
            // No-op. Existing attachment views remain correctly placed.
        } else if textView.textContainer.size.width > 1 {
            textView.updateAttachmentViews()
        } else {
            DispatchQueue.main.async { [weak textView] in
                guard let textView, textView.window != nil else { return }
                textView.updateAttachmentViews()
                textView.invalidateIntrinsicContentSize()
                textView.setNeedsDisplay()
                textView.setNeedsLayout()
                textView.invalidateCellSizeIfNeeded()
            }
        }
        _ = (CFAbsoluteTimeGetCurrent() - attachStart) * 1000
        let updateElapsed = (CFAbsoluteTimeGetCurrent() - updateStart) * 1000

        // [WatchdogProbe] watchdog crash repro lead — the iOS 26 hang stack
        // shows _performTextKit1LayoutCalculation re-running per cell on
        // collection-view bounds change. Emit when a single updateUIView
        // takes >300ms; chain of these in one main-runloop iteration is the
        // direct cause of a 0x8BADF00D termination.
        #if DEBUG
        let msgIdShort = messageId?.uuidString.prefix(8) ?? "—"
        if updateElapsed >= 300 {
            Self.watchdogProbe.warning("[WatchdogProbe][upd] slow updateUIView elapsed=\(String(format: "%.1f", updateElapsed))ms attrLen=\(textView.attributedText?.length ?? 0) markdownLen=\(markdown.count) msgId=\(msgIdShort)")
        }
        Self.recordUpdateUIView(elapsedMs: updateElapsed, attrLen: textView.attributedText?.length ?? 0, msgId: messageId)
        #endif

        // Keep textContainer height unconstrained so subsequent boundingRect
        // queries return correct positions for attachments near the end.
        // Only assign when it's actually clamped — see layoutSubviews.
        // [V54-C] 同上: 只在真的有容器外内容时才解除高度约束。光靠「被钳就
        // 恢复」会每帧往返一次 setSize。判据与前两处同源。
        // [V56-A4] 哨兵判据 v1: 与 UIKit 钳位口径对齐
        //
        // 与 [V56-A] 同一个错误的另一次复制: `_need + 2 > max(bounds.height, 1)`
        // 恒为真(内容高 vs 被内容高决定的容器高)。v54 的注释写着「判据与前两处
        // 同源」—— 同源到**一起错**。v55.2 只修了 a3, 这两处原封不动。
        let _v56usedH4 = textView.layoutManager.usedRect(
            for: textView.textContainer).height
        var _v56attN4 = 0
        if let _v56St4 = textView.textStorage as? NSTextStorage {
            _v56St4.enumerateAttribute(
                .attachment,
                in: NSRange(location: 0, length: _v56St4.length),
                options: []) { _v, _, _ in
                if _v as? NSTextAttachment != nil { _v56attN4 += 1 }
            }
        }
        let _v54needUnbound3: Bool = _v56attN4 > 0
            && textView.textContainer.size.height + 2 <= _v56usedH4
            && _v56usedH4 + 2 > max(textView.bounds.height, 1)
        if _v54needUnbound3, textView.textContainer.size.height < CGFloat.greatestFiniteMagnitude {
            textView.textContainer.size.height = CGFloat.greatestFiniteMagnitude
        }
        #if DEBUG
        // [T-attachment-zero-origin] Snapshot at end of updateUIView (live uiView).
        MarkdownSnapshotCollector.captureIfEnabled(
            textView: textView,
            phase: "afterUpdateUIView",
            messageId: context.coordinator.renderer.messageId?.uuidString,
            isMeasureView: false
        )
        #endif
    }

    /// Key TextKit injects on laid-out storage to remember the pre-fallback
    /// font (CJK / emoji substitution). It never appears on a freshly-rendered
    /// attributed string, so a literal `isEqual` between the renderer's output
    /// and the already-laid-out storage always differs by exactly this key.
    private static let nsOriginalFontKey = NSAttributedString.Key("NSOriginalFont")

    /// True when `newPrefix` (renderer output) and `oldPrefix` (already
    /// laid-out storage) are equal once TextKit's font-substitution bookkeeping
    /// is normalized away. When TextKit lays out CJK / emoji, it swaps `NSFont`
    /// to a fallback face and stashes the pre-fallback font under
    /// `NSOriginalFont`. The renderer's fresh string has neither — just the
    /// original `NSFont`. A literal `isEqual` therefore fails on every token,
    /// silently disabling the append fast path (and the word-fade) for CJK.
    ///
    /// We accept the run as equal when, after dropping `NSOriginalFont` and
    /// `NSFont` from both sides, all OTHER attributes (color, paragraph style,
    /// attachment identity, …) match exactly AND the fonts are reconcilable:
    /// either the raw `NSFont`s are equal, or the new side's `NSFont` equals the
    /// old side's `NSOriginalFont` (i.e. old is just `new` after fallback).
    /// A genuine font/size change still breaks the match. [T-ios-word-fade-animation]
    /// 两个 NSString 的公共前缀长度（UTF-16 单位，二分查找，O(log n) 次子串比较）。
    static func commonPrefixLength(_ a: NSString, _ b: NSString) -> Int {
        var lo = 0
        var hi = min(a.length, b.length)
        while lo < hi {
            let mid = (lo + hi + 1) / 2
            if a.substring(to: mid) == b.substring(to: mid) {
                lo = mid
            } else {
                hi = mid - 1
            }
        }
        return lo
    }

    private static func prefixesEqualIgnoringFontSubstitution(
        _ newPrefix: NSAttributedString,
        _ oldPrefix: NSAttributedString
    ) -> Bool {
        guard newPrefix.length == oldPrefix.length else { return false }
        guard (newPrefix.string as NSString).isEqual(oldPrefix.string) else { return false }
        let fontKey = NSAttributedString.Key.font
        // Walk the UNION of both effective-range boundaries. Sampling only
        // the start of a new run can miss a changed old run inside it (e.g.
        // the second half still has an old color, font, or zero fade alpha).
        var offset = 0
        while offset < newPrefix.length {
            var newRange = NSRange(location: 0, length: 0)
            var oldRange = NSRange(location: 0, length: 0)
            let aN = newPrefix.attributes(at: offset, effectiveRange: &newRange)
            let aO = oldPrefix.attributes(at: offset, effectiveRange: &oldRange)
            // Reconcile fonts: equal as-is, or new.NSFont == old.NSOriginalFont.
            let fontN = aN[fontKey] as? UIFont
            let fontO = aO[fontKey] as? UIFont
            let originalO = aO[nsOriginalFontKey] as? UIFont
            let fontsOK = (fontN == fontO) || (fontN != nil && fontN == originalO)
            guard fontsOK else { return false }
            // Compare everything else with font bookkeeping removed.
            var nN = aN; nN.removeValue(forKey: fontKey); nN.removeValue(forKey: nsOriginalFontKey)
            var nO = aO; nO.removeValue(forKey: fontKey); nO.removeValue(forKey: nsOriginalFontKey)
            guard (nN as NSDictionary).isEqual(to: nO) else { return false }
            let next = min(NSMaxRange(newRange), NSMaxRange(oldRange), newPrefix.length)
            guard next > offset else { return false }
            offset = next
        }
        return true
    }

    /// Recursively collect `.image` inline nodes from a block tree for logging.
    private static func collectImageNodes(from block: BlockNode) -> [String] {
        var results: [String] = []
        func walkInlines(_ inlines: [InlineNode]) {
            for inline in inlines {
                switch inline {
                case .image(let src, _):
                    results.append(src)
                case .emphasis(let ch), .strong(let ch), .strikethrough(let ch), .link(_, let ch):
                    walkInlines(ch)
                default: break
                }
            }
        }
        func walkBlocks(_ blocks: [BlockNode]) {
            for b in blocks {
                switch b {
                case .paragraph(let inlines), .heading(_, let inlines):
                    walkInlines(inlines)
                case .blockquote(let children):
                    walkBlocks(children)
                case .bulletedList(_, let items):
                    for item in items { walkBlocks(item.children) }
                case .numberedList(_, _, let items):
                    for item in items { walkBlocks(item.children) }
                case .taskList(_, let items):
                    for item in items { walkBlocks(item.children) }
                default: break
                }
            }
        }
        walkBlocks([block])
        return results
    }

    /// [T-ios-longreply-boundingRect-watchdog] Measure attributed-string height with
    /// bare CoreText `CTFramesetter` instead of `NSAttributedString.boundingRect`
    /// (which wraps TextKit1 / `NSLayoutManager` and has near-O(n²) cost in line
    /// count — 100 lines ≈ 1.7s, 1000 lines ≈ 17.7s, the 8.7–10.8s SLOW MEASUREs
    /// behind the 0x8BADF00D watchdog kills). `CTFramesetter` uses the same CoreText
    /// typesetter foundation with no TextKit wrapper: 100 lines ≈ 24ms (71×), 1000
    /// lines ≈ 24ms (738×), and it barely grows with line count.
    ///
    /// Only valid for **attachment-free** text — `CTFramesetter` cannot see the
    /// custom `attachmentBounds` of TableAttachment/CodeBlockAttachment/ImageAttachment
    /// (those need TextKit to invoke the line-fragment typesetter), so callers MUST
    /// gate on "no attachments" before using this. Returns the text height only;
    /// callers add `textContainerInset` (top+bottom) to match `UITextView.sizeThatFits`.
    static func ctFramesetterHeight(for attrStr: NSAttributedString, width: CGFloat) -> CGFloat {
        guard attrStr.length > 0, width > 0 else { return 0 }
        let framesetter = CTFramesetterCreateWithAttributedString(attrStr)
        let constraint = CGSize(width: width, height: .greatestFiniteMagnitude)
        let size = CTFramesetterSuggestFrameSizeWithConstraints(
            framesetter,
            CFRange(location: 0, length: 0),   // 0 length = whole string
            nil,
            constraint,
            nil
        )
        return ceil(size.height)
    }

    @available(iOS 16.0, *)
    @available(iOS 16.0, *) // ios15-port
    @available(iOS 16.0, *) // ios15-port
    @available(iOS 16.0, *) // ios15-port
    @available(iOS 16.0, *) // ios15-port
    @available(iOS 16.0, *) // ios15-port
    @available(iOS 16.0, *) // ios15-port
    @available(iOS 16.0, *) // ios15-port
    @available(iOS 16.0, *) // ios15-port
    @available(iOS 16.0, *) // ios15-port
    @available(iOS 16.0, *) // ios15-port
    @available(iOS 16.0, *) // ios15-port
    @available(iOS 16.0, *) // ios15-port
    @available(iOS 16.0, *) // ios15-port
    @available(iOS 16.0, *) // ios15-port
    @available(iOS 16.0, *) // ios15-port
    @available(iOS 16.0, *) // ios15-port
    @available(iOS 16.0, *) // ios15-port
    @available(iOS 16.0, *) // ios15-port
    @available(iOS 16.0, *) // ios15-port
    @available(iOS 16.0, *) // ios15-port
    func sizeThatFits(_ proposal: ProposedViewSize, uiView: SelectableMarkdownTextView, context: Context) -> CGSize? {
        let width = proposal.width ?? UIScreen.main.bounds.width
        // Key the size cache on the SwiftUI binding length, not
        // uiView.textStorage.length. Within a single render pass SwiftUI calls
        // sizeThatFits BEFORE updateUIView, so textStorage still reflects the
        // previous commit. Streaming providers that push tokens in bursts with
        // pauses (DeepSeek V4 especially) would otherwise hit cached heights
        // keyed on the stale length, locking the cell at the old size and
        // clipping the newly arrived characters until the cell was recycled.
        let bindingLen = (markdown as NSString).length
        let storageLen = uiView.textStorage.length

        let coord = context.coordinator
        coord.sizeThatFitsCallCount &+= 1
        let callIdx = coord.sizeThatFitsCallCount
        let t0 = CFAbsoluteTimeGetCurrent()

        // Cache key includes the width bucket (1pt precision) AND the binding
        // length. Multi-width cache survives SwiftUI's recursive sizeThatFits
        // probing where the same view is measured at 2–3 nearby widths during
        // a single preferredLayoutAttributesFitting pass.
        let widthKey = Int(width.rounded())
        if bindingLen == coord.cachedSizeMarkdownCount,
           let cachedHeight = coord.cachedSizes[widthKey] {
            coord.sizeThatFitsCacheHitCount &+= 1
            if callIdx % 50 == 0 {
            }
            return CGSize(width: width, height: cachedHeight)
        }

        // [T-ios-markdown-table-double-render] Near-width cache hit for FULLY
        // COMMITTED (non-streaming) content. During a deceleration glide UIKit
        // probes a cell's sizeThatFits several times at WIDTHS that differ by
        // 1–2pt of rounding (preferredLayoutAttributesFitting passes), so the
        // exact-`widthKey` hit above misses each time and we fall through to the
        // off-screen measure path — which renders the markdown again (the [RND]
        // burst). For a message whose binding is fully laid into storage
        // (`bindingLen == storageLen`, i.e. NOT mid-stream), a height measured
        // 1–2pt away is correct to the pixel for our purposes; reuse it and skip
        // the re-render entirely. This was the table-message "rendered 6×/decel"
        // cost (measure renderer ×3 + display renderer ×3). Gated to non-streaming so token growth
        // (bindingLen != storageLen) is unaffected, and to a tight ±2pt window so
        // a genuine width change (rotation / sidebar) still re-measures. No new
        // measurement happens — we return a height the SAME content already
        // produced — so this cannot reintroduce the historical
        // sizeThatFits→fillLayoutHole typesetter loop.
        if bindingLen == coord.cachedSizeMarkdownCount,
           bindingLen == storageLen,
           !coord.cachedSizes.isEmpty {
            var nearestHeight: CGFloat?
            var nearestDelta = Int.max
            for (bucket, h) in coord.cachedSizes {
                let delta = abs(bucket - widthKey)
                if delta <= 2, delta < nearestDelta {
                    nearestDelta = delta
                    nearestHeight = h
                }
            }
            if let nearestHeight {
                coord.sizeThatFitsCacheHitCount &+= 1
                // Memoize at the exact requested width so the next identical
                // probe takes the exact-hit fast path above (and a flapping
                // width sequence still respects the 4-bucket cap below).
                coord.cachedSizes[widthKey] = nearestHeight
                if coord.cachedSizes.count > 4, let firstKey = coord.cachedSizes.keys.first {
                    coord.cachedSizes.removeValue(forKey: firstKey)
                }
                return CGSize(width: width, height: nearestHeight)
            }
        }

        // HangFix(2026-05-14) — streaming-aware approximate cache hit.
        // If we have a recent full-measurement anchor at this width, and the
        // binding has only grown by a small amount (typical streaming
        // delta), extrapolate the new height linearly to avoid an expensive
        // off-screen measurement. This avoids the 0x8BADF00D watchdog
        // crash on iPhone 17 Pro Max where every token chunk used to spawn
        // a 50-200ms typesetter pass.
        //
        // Strict guards to avoid runaway estimates (the very-tall-table
        // bug seen 2026-05-14 20:21: prevLen=2 prevH=14 → 7pt/char → 200
        // chars later 1547pt) — the anchor must be substantial enough to
        // give a meaningful per-char rate, the delta must be modest, the
        // estimate is bounded by an absolute cap, and the estimate is NOT
        // written back to cachedSizes so a later sizeThatFits at the same
        // length doesn't reuse it.
        let useMeasureTextView = bindingLen != storageLen
        // [T-ios-streaming-est-attachment-clip] STREAM-EST disabled again.
        // It was restored in de4d3df6 to kill visible-streaming hangs, but the
        // linear pxPerChar extrapolation under-measures cells that contain
        // fixed-height attachments (tool capsules, code/shell blocks, images):
        // those blocks don't grow with character count, so the estimate came
        // out too short and the NEXT cell overlapped the tail of a finished
        // message (user report, macOS, "Minis Feedback Review" — the shell
        // preview + tool capsule covered the body text of the last message).
        // Gate it back off so every streaming sizeThatFits takes a real
        // measurement; the hang de4d3df6 fixed is the tradeoff to revisit with
        // an attachment-aware estimate rather than this whole-cell linear one.
        let disableStreamEst = true
        if !disableStreamEst,
           useMeasureTextView,
           let prevHeight = coord.lastFullMeasureHeight[widthKey],
           coord.lastFullMeasureBindingLen >= 64,                        // anchor must represent enough characters
           prevHeight >= 30,                                              // and a real laid-out block
           bindingLen > coord.lastFullMeasureBindingLen,
           bindingLen - coord.lastFullMeasureBindingLen < 128 {           // tighter delta window
            let prevLen = coord.lastFullMeasureBindingLen
            let pxPerChar = prevHeight / CGFloat(prevLen)
            let delta = CGFloat(bindingLen - prevLen)
            // Cap the extrapolated growth to 1.5× the anchor and to an
            // absolute ceiling matching the on-screen viewport (avoids
            // table/code blocks blowing the estimate past the screen).
            let rawEstimate = prevHeight + delta * pxPerChar
            let estimated = min(rawEstimate, prevHeight * 1.5, 1200)
            // DO NOT write `estimated` to `cachedSizes` — that would let
            // the next sizeThatFits at the same bindingLen think it has a
            // real measurement and skip re-measurement entirely. Just
            // return the estimate for this probe; the next probe will
            // re-enter and either compute a real value (storage catches
            // up) or extrapolate again (delta still in range).
            return CGSize(width: width, height: estimated)
        }

        // If the binding length changed, the old cache is invalid — flush all
        // width buckets. Otherwise we're just adding a new width bucket.
        if bindingLen != coord.cachedSizeMarkdownCount {
            coord.cachedSizes.removeAll(keepingCapacity: true)
            coord.cachedSizeMarkdownCount = bindingLen
        }

        // If textStorage hasn't caught up to the binding yet (SwiftUI's
        // sizeThatFits-before-updateUIView ordering), measure against an
        // off-screen textView. Previously we committed the pending
        // attributedText into `uiView` here so its own sizeThatFits saw the
        // new content — but that rebuilds attachment subviews and calls
        // `addSubview` / `setNeedsLayout` on the live textView during
        // SwiftUI's measurement pass, which causes SwiftUI to re-invoke
        // `sizeThatFits` recursively. The resulting watchdog hang is
        // recorded in `Minis-2026-05-13-084827.ips` (depth=9 recursion at
        // `LayoutEngineBox.sizeThatFits`). Measuring on a detached textView
        // keeps the live view's state stable until the subsequent
        // `updateUIView` runs.
        // (`useMeasureTextView` already declared above in the streaming
        // approximate-cache fast path.)
        let measuringTextView: SelectableMarkdownTextView
        // REPRO-FIX(2026-05-16): when storage doesn't have the latest content
        // yet, we used to write `pending` to an off-screen measureTextView
        // and call its sizeThatFits — but that triggers full _fillLayoutHole
        // + tcSize churn for every stream chunk. Replace with
        // NSAttributedString.boundingRect when pending is attachment-free
        // (boundingRect uses CoreText and never invalidates UIKit layout
        // state). When pending has attachments, TableAttachment /
        // CodeBlockAttachment / ImageAttachment custom `attachmentBounds`
        // is needed for correct heights, so we still fall back to mtv.
        if useMeasureTextView {
            // [TablePathFix] When the prebuilt attributed string contains a
            // TableAttachment we must NOT use it — the cached path comes
            // from `AIChatViewModel.cacheAttributedString(for:)` which uses
            // a fresh `MarkdownNSRenderer` and creates new TableAttachment
            // objects every flush. During streaming this detaches live
            // attachments from the coordinator's `tableAttachmentCache`
            // (which `update()` mutates with `contentGeneration` bumps
            // that the UAV dedup fingerprint relies on).
            let preHasTable: Bool = {
                guard let pre = cachedAttributedString, pre.length > 0 else { return false }
                var found = false
                pre.enumerateAttribute(.attachment, in: NSRange(location: 0, length: pre.length), options: []) { value, _, stop in
                    if value is TableAttachment { found = true; stop.pointee = true }
                }
                return found
            }()
            let pending: NSAttributedString
            if let pre = cachedAttributedString, !preHasTable {
                pending = pre
            } else {
                // REPRO-FIX(2026-05-16): split off any in-flight (`|`-row
                // not yet terminated by `\n`) table block at the buffer's
                // tail. cmark gets only the stable prefix; the in-flight
                // tail is appended as plain attributed text using the body
                // font. This avoids the per-chunk `TableAttachment` rebuild
                // + `_fillLayoutHole` storm that hangs iPhone 17 Pro Max.
                //
                // Skip the split once the message has finished streaming
                // (the presence of `cachedAttributedString` or
                // `cachedContent` is the finalised signal): a message
                // whose final row never gets a trailing `\n` must still
                // be rendered as a real table after stream-end.
                let _isFinalisedSTF = cachedAttributedString != nil || cachedContent != nil
                let split = _isFinalisedSTF
                    ? (prefix: markdown, plainSuffix: "")
                    : splitStreamingTableTail(markdown)
                let preparedPrefix = prepareMarkdownForRender(split.prefix)
                let blocks = MarkdownContent(preparedPrefix).blocks
                coord.renderer.messageId = messageId
                coord.renderer.blockId = blockId
                let rendered = autoreleasepool { coord.renderer.render(blocks: blocks) }
                if split.plainSuffix.isEmpty {
                    pending = rendered
                } else {
                    let mut = NSMutableAttributedString(attributedString: rendered)
                    let suffixAttrs: [NSAttributedString.Key: Any] = [
                        .font: UIFont.systemFont(ofSize: FontSettings.shared.scaledMessage(16.5)),
                        .foregroundColor: UIColor.label,
                    ]
                    mut.append(NSAttributedString(string: split.plainSuffix, attributes: suffixAttrs))
                    pending = mut
                }
            }
            // REPRO-FIX(2026-05-16): scan pending for ANY .attachment.
            // No-attachment case: take the CoreText boundingRect fast path
            // (verified across 14 streaming rounds in commit 01939f7:
            // MAIN HANG = 0, avg processMs = 0.5). Attachments require
            // the legacy mtv path because their custom `attachmentBounds`
            // depends on TextKit invoking it through the line fragment
            // typesetter.
            var hasAnyAttachment = false
            pending.enumerateAttribute(.attachment, in: NSRange(location: 0, length: pending.length), options: []) { v, _, stop in
                if v != nil { hasAnyAttachment = true; stop.pointee = true }
            }
            if !hasAnyAttachment {
                // [T-ios-decel-inv-estimate-calibration] FINALIZED content takes
                // the real-engine measure: CTFramesetter over-measures blocks
                // with inline-code/bold spans by +2..+36pt vs the actual TextKit
                // render (per-cell trajectory traces: first display grew the
                // cell mid-decel, then a later re-measure shrank it back — the
                // user-visible scroll jitter AND oscillation). An offscreen
                // SelectableMarkdownTextView measure matches the final render
                // by construction. Gated to finalized (non-streaming) content
                // and ≤8000 chars — streaming keeps the CT fast path (per-chunk
                // cost), and huge blocks avoid TextKit1's near-O(n²) wall
                // (T-ios-longreply-boundingRect-watchdog).
                let finalizedSTF = cachedAttributedString != nil || cachedContent != nil
                let h: CGFloat
                if finalizedSTF, pending.length <= 8000,
                   let mtv = coord.measureTextView as? SelectableMarkdownTextView {
                    mtv.attributedText = pending
                    h = ceil(mtv.sizeThatFits(CGSize(width: width, height: .greatestFiniteMagnitude)).height)
                } else {
                    // [T-ios-longreply-boundingRect-watchdog] CTFramesetter instead of
                    // NSAttributedString.boundingRect — same CoreText result (±1pt) but
                    // 70–700× faster on many-line text (boundingRect's TextKit1 wrapper
                    // is near-O(n²) in line count). Attachment-free is already asserted
                    // above, so it's safe here.
                    let textHeight = Self.ctFramesetterHeight(for: pending, width: width)
                    // [BoundingRectInset 2026-05-16] CoreText measurement
                    // omits UITextView.textContainerInset (configured top=4
                    // bottom=4 in init, line ~3597). Diagnostic confirmed
                    // UITextView.sizeThatFits returns text height +
                    // exactly inset.top + inset.bottom (=8) consistently
                    // across CJK + inline-code multi-paragraph blocks.
                    // Without this addition cell.frame is 7-8pt short and
                    // the last visual line of every multi-line markdown
                    // cell gets clipped at its descender.
                    let inset = uiView.textContainerInset.top + uiView.textContainerInset.bottom
                    h = textHeight + inset
                }
                coord.cachedSizes[widthKey] = h
                coord.cachedSizeMarkdownCount = bindingLen
                if bindingLen > 0 {
                    coord.lastFullMeasureBindingLen = bindingLen
                    coord.lastFullMeasureHeight[widthKey] = h
                    coord.lastFullMeasureAt = CFAbsoluteTimeGetCurrent()
                }
                let _renderW = uiView.bounds.width
                if _renderW <= 0 || abs(width - _renderW) < 0.5 {
                    uiView.lastComputedHeight = h
                }
                return CGSize(width: width, height: h)
            }
            // Fallback: pending has attachments — use mtv path so
            // attachmentBounds is invoked through TextKit.
            let mtv = coord.measureTextView as? SelectableMarkdownTextView ?? coord.measureTextView as! SelectableMarkdownTextView
            mtv.attributedText = pending
            #if DEBUG
            // [T-attachment-zero-origin] Snapshot the moment after attributedText
            // is assigned to the off-screen measureTextView. This is exactly when
            // TextKit runs setGlyphs:properties: — if textContainer.size.width is
            // still 0 here, attachment glyphs get classified as controlCharacter
            // (the bug we're hunting). The snapshot captures glyphProperty for
            // every attachment so we can see the bad classification directly.
            MarkdownSnapshotCollector.captureIfEnabled(
                textView: mtv,
                phase: "afterMtv.setAttributedText",
                messageId: context.coordinator.renderer.messageId?.uuidString,
                isMeasureView: true
            )
            #endif
            measuringTextView = mtv
        } else {
            measuringTextView = uiView

            // [T-ios-longreply-boundingRect-watchdog] Non-streaming fast path.
            // For a fully-committed (bindingLen == storageLen) attachment-free
            // text block, measure with CTFramesetter instead of falling through
            // to `uiView.sizeThatFits` below — that call runs TextKit1's
            // near-O(n²) layout and is the source of the 8.7–10.8s SLOW MEASURE /
            // WatchdogProbe 2000ms window / 0x8BADF00D watchdog kills on the
            // 29k-char / ~1500-line reply. CTFramesetter is 70–700× faster and
            // returns the same height (±1pt). Attachments (table/code/image) still
            // take the TextKit path so their custom attachmentBounds is honored.
            let liveStorage = uiView.textStorage
            if liveStorage.length > 0 {
                var hasAnyAttachment = false
                liveStorage.enumerateAttribute(.attachment, in: NSRange(location: 0, length: liveStorage.length), options: []) { v, _, stop in
                    if v != nil { hasAnyAttachment = true; stop.pointee = true }
                }
                if !hasAnyAttachment {
                    // [T-ios-decel-inv-estimate-calibration] Same real-engine
                    // routing as the pre-commit branch above: committed
                    // attachment-free content ≤8000 chars measures on the
                    // offscreen SelectableMarkdownTextView (matches the render
                    // exactly); CT stays for huge blocks (watchdog wall).
                    // FINALIZED-ONLY: during streaming, bindingLen catches up to
                    // storageLen between chunks, so without this gate every
                    // post-commit probe would pay the mtv measure (1.4-11ms vs
                    // CT's 0.3ms) per chunk — the exact per-chunk typesetter
                    // cost de4d3df6 / REPRO-FIX(2026-05-16) fought to remove.
                    let finalizedCommitted = cachedAttributedString != nil || cachedContent != nil
                    let h: CGFloat
                    if finalizedCommitted, liveStorage.length <= 8000,
                       let mtv = coord.measureTextView as? SelectableMarkdownTextView {
                        mtv.attributedText = liveStorage
                        h = ceil(mtv.sizeThatFits(CGSize(width: width, height: .greatestFiniteMagnitude)).height)
                    } else {
                        let textHeight = Self.ctFramesetterHeight(for: liveStorage, width: width)
                        // Match UITextView.sizeThatFits: add textContainerInset (top+bottom).
                        let inset = uiView.textContainerInset.top + uiView.textContainerInset.bottom
                        h = textHeight + inset
                    }
                    coord.cachedSizes[widthKey] = h
                    if coord.cachedSizes.count > 4, let firstKey = coord.cachedSizes.keys.first {
                        coord.cachedSizes.removeValue(forKey: firstKey)
                    }
                    coord.cachedSizeMarkdownCount = bindingLen
                    if bindingLen > 0 {
                        coord.lastFullMeasureBindingLen = bindingLen
                        coord.lastFullMeasureHeight[widthKey] = h
                        coord.lastFullMeasureAt = CFAbsoluteTimeGetCurrent()
                        if coord.lastFullMeasureHeight.count > 4, let firstKey = coord.lastFullMeasureHeight.keys.first {
                            coord.lastFullMeasureHeight.removeValue(forKey: firstKey)
                        }
                    }
                    let renderW = uiView.bounds.width
                    if renderW <= 0 || abs(width - renderW) < 0.5 {
                        uiView.lastComputedHeight = h
                    }
                    let totalMs = (CFAbsoluteTimeGetCurrent() - t0) * 1000
                    coord.sizeThatFitsTotalMs += totalMs
                    #if DEBUG
                    Self.recordSTF(elapsedMs: totalMs, msgId: messageId, attrLen: bindingLen)
                    #endif
                    return CGSize(width: width, height: h)
                }
            }
        }

        // CRITICAL FIX: Only touch textContainer.size when the width ACTUALLY
        // changed. On iOS 26 TextKit1, assigning the same CGSize still triggers
        // -[NSLayoutManager textContainerChangedGeometry:] which invalidates the
        // entire layout and forces a full _fillLayoutHole pass. Time Profiler
        // showed this single line causing 8+ second hangs during CollectionView
        // bounds-change re-measurement on large messages.
        //
        // [JitterFix] SwiftUI drives sizeThatFits at TWO widths per layout
        // pass: the inner content width (~370) and the cell's outer width
        // (~402). Committing both into the live textContainer corrupts
        // render state — the next render uses whichever width "won" most
        // recently, producing a 23pt height oscillation. Only commit when
        // the probe width matches the live bounds.width (the width the cell
        // will actually render at). Other-width probes still measure
        // correctly via UITextView.sizeThatFits, but don't mutate state.
        let tc = measuringTextView.textContainer
        let oldWidth = tc.size.width
        let renderW = measuringTextView.bounds.width
        let isRenderWidth = renderW > 0 && abs(width - renderW) < 0.5
        let widthChanged = abs(width - oldWidth) > 0.5
        // For the off-screen measureTextView (renderW == 0), always sync
        // the width so it measures at the requested fitting width.
        if widthChanged && (isRenderWidth || renderW <= 0 || useMeasureTextView) {
            tc.size = CGSize(width: width, height: .greatestFiniteMagnitude)
        }

        // Let UITextView.sizeThatFits drive layout lazily. Removing the
        // surrounding explicit lm.ensureLayout(for:) calls — they were
        // running a second and third full typesetting pass on top of the
        // one UITextView.sizeThatFits already does internally.
        let tSize = CFAbsoluteTimeGetCurrent()
        let size = measuringTextView.sizeThatFits(CGSize(width: width, height: .greatestFiniteMagnitude))
        let sizeMs = (CFAbsoluteTimeGetCurrent() - tSize) * 1000

        // Restore the unbounded height so the layout manager keeps all glyphs
        // laid out for drawing. UITextView.sizeThatFits clamps this internally.
        // Only when actually clamped — see layoutSubviews for the rationale.
        if tc.size.height < CGFloat.greatestFiniteMagnitude {
            tc.size.height = CGFloat.greatestFiniteMagnitude
        }

        // Keep lastComputedHeight in sync so invalidateCellSizeIfNeeded()
        // can detect real deltas. Without this, lastComputedHeight stays 0
        // after the initial sizeThatFits, causing the guard to skip layout
        // invalidation when images load asynchronously and change the height.
        //
        // [JitterFix] Only commit when probe width matches render width;
        // otherwise the outer-width probe (402) clobbers the correct
        // inner-width measurement (370 → ~611) with a 23pt-smaller value.
        // Per-width caching still works via coord.cachedSizes below.
        if isRenderWidth || renderW <= 0 {
            uiView.lastComputedHeight = size.height
        }

        // Cache the new result by width bucket. Cap at 4 buckets to bound
        // memory; evict the first inserted entry when overflowing.
        coord.cachedSizes[widthKey] = size.height
        if coord.cachedSizes.count > 4 {
            if let firstKey = coord.cachedSizes.keys.first {
                coord.cachedSizes.removeValue(forKey: firstKey)
            }
        }

        // HangFix(2026-05-14) — record this real measurement as the
        // anchor for subsequent streaming approximations. Only the live-
        // view path (storage == binding) produces a fully accurate
        // height; the off-screen measureTextView path also produces a
        // real measurement so we anchor on it too (storeLen tracks
        // binding inside useMeasureTextView).
        if bindingLen > 0 && size.height > 0 {
            coord.lastFullMeasureBindingLen = bindingLen
            coord.lastFullMeasureHeight[widthKey] = size.height
            coord.lastFullMeasureAt = CFAbsoluteTimeGetCurrent()
            // Bound the same-width-bucket count to 4 so a flapping width
            // sequence doesn't grow without bound; reuse the same cap as
            // `cachedSizes` above.
            if coord.lastFullMeasureHeight.count > 4 {
                if let firstKey = coord.lastFullMeasureHeight.keys.first {
                    coord.lastFullMeasureHeight.removeValue(forKey: firstKey)
                }
            }
        }

        let totalMs = (CFAbsoluteTimeGetCurrent() - t0) * 1000
        coord.sizeThatFitsTotalMs += totalMs

        // Only log MISS on slow paths or periodically — every-token MISS during
        // streaming was a primary noise source.
        if totalMs >= 50 || callIdx % 100 == 0 {
            let widthDelta = Int((width - oldWidth).rounded())
            let level: String
            if totalMs >= 200 { level = "🔥🔥" }
            else if totalMs >= 50 { level = "🔥" }
            else { level = "" }
            Self.stfLogger.info("[STF] #\(callIdx) MISS\(level) w=\(widthKey) (Δ\(widthDelta)) len=\(bindingLen) wChg=\(widthChanged ? 1 : 0) stf=\(String(format: "%.1f", sizeMs))ms total=\(String(format: "%.1f", totalMs))ms buckets=\(coord.cachedSizes.count) cumulative=\(String(format: "%.0f", coord.sizeThatFitsTotalMs))ms hits=\(coord.sizeThatFitsCacheHitCount)/\(callIdx)")
        }

        if bindingLen >= 10_000 && totalMs >= 100 {
            Self.stfLogger.warning("[STF] ⚠️ LONG-TEXT SLOW len=\(bindingLen) totalMs=\(String(format: "%.1f", totalMs)) — repeated calls of this size can trigger 0x8BADF00D")
        }

        #if DEBUG
        // [WatchdogProbe] STF window probe — watchdog kills at 10s wall clock.
        // Track cumulative STF time per main-runloop iteration; when the same
        // runloop hop has already burned >2s in TextKit measurement, emit a
        // critical warning. This is the strongest pre-watchdog signal — a
        // single runloop iteration is what FRONTBOARD measures.
        Self.recordSTF(elapsedMs: totalMs, msgId: messageId, attrLen: bindingLen)
        #endif

        #if DEBUG
        // [T-attachment-zero-origin] Snapshot the textView used for measurement.
        // For attachment-bearing markdown this is the off-screen measureTextView
        // (where the lineFrag.width=10M bug surfaces); for attachment-free
        // content it's the live uiView itself.
        let stfMid = context.coordinator.renderer.messageId?.uuidString
        let isMeasure = (measuringTextView !== uiView)
        MarkdownSnapshotCollector.captureIfEnabled(
            textView: measuringTextView,
            phase: isMeasure ? "afterSizeThatFits.mtv" : "afterSizeThatFits.live",
            messageId: stfMid,
            isMeasureView: isMeasure,
            sizeThatFitsResult: CGSize(width: width, height: size.height)
        )
        #endif

        return CGSize(width: width, height: size.height)
    }

    private static let stfLogger = AppLogger(category: "SelectableMarkdownSTF")
    #if DEBUG
    fileprivate static let watchdogProbe = AppLogger(category: "WatchdogProbe")
    #endif

    #if DEBUG
    // MARK: WatchdogProbe — runloop-window cumulative tracking

    /// Tracks how much wall-clock time TextKit measurement has consumed on
    /// the main thread within a *single runloop iteration*. FRONTBOARD's
    /// 0x8BADF00D watchdog measures elapsed real time per scene-update
    /// cycle; when a single iteration burns >2s of STF/updateUIView, we are
    /// already a quarter of the way to termination. Reset by an idle observer
    /// installed lazily on the main runloop.
    private static var stfWindowTotalMs: Double = 0
    private static var stfWindowCallCount: Int = 0
    private static var updWindowTotalMs: Double = 0
    private static var updWindowCallCount: Int = 0
    private static var distinctMsgIds: Set<UUID> = []
    private static var observerInstalled = false
    private static let windowAlarmThresholdMs: Double = 2000
    private static var alarmAlreadyFiredThisHop = false

    fileprivate static func recordSTF(elapsedMs: Double, msgId: UUID?, attrLen: Int) {
        installWindowObserverIfNeeded()
        stfWindowTotalMs += elapsedMs
        stfWindowCallCount += 1
        if let msgId { distinctMsgIds.insert(msgId) }
        checkWindowAlarm(trigger: "stf", lastLen: attrLen, lastMsgId: msgId)
    }

    fileprivate static func recordUpdateUIView(elapsedMs: Double, attrLen: Int, msgId: UUID?) {
        installWindowObserverIfNeeded()
        updWindowTotalMs += elapsedMs
        updWindowCallCount += 1
        if let msgId { distinctMsgIds.insert(msgId) }
        checkWindowAlarm(trigger: "upd", lastLen: attrLen, lastMsgId: msgId)
    }

    private static func checkWindowAlarm(trigger: String, lastLen: Int, lastMsgId: UUID?) {
        let total = stfWindowTotalMs + updWindowTotalMs
        guard total >= windowAlarmThresholdMs, !alarmAlreadyFiredThisHop else { return }
        alarmAlreadyFiredThisHop = true
        let msgIdShort = lastMsgId?.uuidString.prefix(8) ?? "—"
        watchdogProbe.warning("[WatchdogProbe][window] 🚨 cumulative=\(String(format: "%.0f", total))ms (stf=\(String(format: "%.0f", stfWindowTotalMs)) upd=\(String(format: "%.0f", updWindowTotalMs))) sttCalls=\(stfWindowCallCount) updCalls=\(updWindowCallCount) distinctMsgs=\(distinctMsgIds.count) trigger=\(trigger) lastMsgId=\(msgIdShort) lastLen=\(lastLen) — main runloop is heading toward 0x8BADF00D (10s watchdog)")
    }

    private static func installWindowObserverIfNeeded() {
        guard !observerInstalled else { return }
        observerInstalled = true
        // beforeWaiting fires once the runloop is about to sleep — natural
        // boundary for "this hop is done". We reset and, if the hop was
        // expensive, emit a summary so the log captures it even if no alarm
        // fired (cumulative under 2s but still notable).
        let observer = CFRunLoopObserverCreateWithHandler(
            kCFAllocatorDefault,
            CFRunLoopActivity.beforeWaiting.rawValue,
            true, 0
        ) { _, _ in
            let total = stfWindowTotalMs + updWindowTotalMs
            if total >= 500 {
                watchdogProbe.info("[WatchdogProbe][hop] cumulative=\(String(format: "%.0f", total))ms stf=\(String(format: "%.0f", stfWindowTotalMs)) upd=\(String(format: "%.0f", updWindowTotalMs)) stfCalls=\(stfWindowCallCount) updCalls=\(updWindowCallCount) distinctMsgs=\(distinctMsgIds.count)")
            }
            stfWindowTotalMs = 0
            stfWindowCallCount = 0
            updWindowTotalMs = 0
            updWindowCallCount = 0
            distinctMsgIds.removeAll(keepingCapacity: true)
            alarmAlreadyFiredThisHop = false
        }
        if let observer {
            CFRunLoopAddObserver(CFRunLoopGetMain(), observer, .commonModes)
        }
    }
    #endif

    // MARK: Coordinator

    final class Coordinator: NSObject, UITextViewDelegate {
        var lastMarkdown: String = ""
        var lastRenderedContentHash: Int? = nil
        /// [T-ios-reuse-cachewipe] Identity of the content this coordinator's
        /// text view is currently showing — `blockId` when the caller renders
        /// per-block (V3 cell-per-block), else `messageId`. Used to tell a
        /// genuine *identity change* (this view was recycled onto different
        /// content) apart from *the same content being rewritten* (streaming
        /// append, regenerate). See `updateUIView`'s wipe branch.
        var lastContentId: UUID? = nil
        /// [FGReload] Markdown whose render was skipped because the app was
        /// not `.active` (see the `!= .active` guard in `updateUIView`). The
        /// skip exists to avoid the expensive `setAttributedText` +
        /// `ensureLayout` pass blocking the main thread during a scene-update
        /// transition, which trips the 0x8BADF00D watchdog (commit e6efac23).
        /// We stash the markdown here instead of dropping it so the foreground
        /// observer can replay it once the app is safely `.active` again —
        /// otherwise the last streaming frame stays blank until SwiftUI
        /// happens to re-evaluate the view body.
        var pendingMarkdown: String? = nil
        /// Re-invokes the live `updateUIView` render path for the deferred
        /// markdown. Captured fresh on every skip so it always closes over the
        /// current textView + render inputs (cachedAttributedString etc.).
        private var replayDeferredRender: (() -> Void)?

        /// Arms the foreground-replay path. Called from the `updateUIView`
        /// skip branch with a closure that re-runs the render for the current
        /// inputs. Lifecycle observers are armed eagerly in `init` — this
        /// just stores the pending state.
        func deferRender(_ markdown: String, replay: @escaping () -> Void) {
            pendingMarkdown = markdown
            replayDeferredRender = replay
        }

        /// A dismantled/replaced view must never replay its captured update.
        func cancelDeferredRender() {
            pendingMarkdown = nil
            replayDeferredRender = nil
        }

        private var foregroundObserver: NSObjectProtocol?
        private var resignActiveObserver: NSObjectProtocol?
        /// Wall-clock timestamp of the most recent `willResignActive` we
        /// observed. Cleared on `didBecomeActive`. The `.inactive` skip path
        /// uses this to distinguish short interruptions (control center
        /// swipe, incoming call banner — safe to render through) from
        /// long-running `.inactive` windows where the watchdog risk that
        /// commit e6efac23 fixed becomes material again. Armed eagerly in
        /// `init` so the timestamp is correct on the very first `.inactive`
        /// skip check, not only after the first deferred render.
        var inactiveEnteredAt: Date?

        override init() {
            super.init()
            foregroundObserver = NotificationCenter.default.addObserver(
                forName: UIApplication.didBecomeActiveNotification,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                self?.inactiveEnteredAt = nil
                self?.applyDeferredRenderIfNeeded()
            }
            resignActiveObserver = NotificationCenter.default.addObserver(
                forName: UIApplication.willResignActiveNotification,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                self?.inactiveEnteredAt = Date()
                // Settle visible words before display-link delivery can pause.
                self?.fadeAnimator.cancelAll()
            }
        }

        private func applyDeferredRenderIfNeeded() {
            // Only render once the app is genuinely `.active`. didBecomeActive
            // fires after the watchdog-sensitive scene-update transition has
            // settled, so the expensive layout pass is safe here.
            guard UIApplication.shared.applicationState == .active else { return }
            guard let pending = pendingMarkdown, let replay = replayDeferredRender else { return }
            pendingMarkdown = nil
            replayDeferredRender = nil
            replay()
        }

        deinit {
            if let foregroundObserver {
                NotificationCenter.default.removeObserver(foregroundObserver)
            }
            if let resignActiveObserver {
                NotificationCenter.default.removeObserver(resignActiveObserver)
            }
        }
        var lastFontSize: CGFloat = FontSettings.shared.scaledMessage(16.5)
        var openURL: OpenURLAction?
        /// Cached sizeThatFits results keyed by integer width bucket.
        /// Multi-bucket cache is required because SwiftUI layout protocol
        /// may probe the same view at several nearby widths within one
        /// CollectionView self-sizing pass. A single-width cache was being
        /// bypassed on every probe, triggering full TextKit1 relayouts.
        var cachedSizes: [Int: CGFloat] = [:]
        var cachedSizeMarkdownCount: Int = 0
        /// Last textContainer width at which `updateUIView` ran. Used so that
        /// a rotation that arrives as `(markdown unchanged, width changed)`
        /// still invalidates TableAttachment cached layouts so the table
        /// frame re-bakes at the new width instead of sticking at the old
        /// portrait columns. Initialised to a sentinel so the very first
        /// update doesn't spuriously fire the invalidation path.
        var lastRenderedWidth: CGFloat = -1
        /// [WATCHDOG-DIAG] Counters for localizing 0x8BADF00D watchdog crash.
        var sizeThatFitsCallCount: Int = 0
        var sizeThatFitsCacheHitCount: Int = 0
        var sizeThatFitsTotalMs: Double = 0
        var streamRenderCount: Int = 0
        /// HangFix(2026-05-14) — streaming-aware approximate cache.
        /// Track per-character height (height ÷ bindingLen at last real
        /// measurement) so when `sizeThatFits` is called during streaming
        /// with a bindingLen that has only grown by a small amount, we can
        /// return `cachedHeight + (delta × pxPerChar)` without running a
        /// full off-screen render + UITextView.sizeThatFits pass.
        ///
        /// Why this matters: commit 0f58bb3 changed the STF cache key from
        /// textStorage.length to bindingLen, which fixed DeepSeek V4 char
        /// clipping but means every streamed token invalidates the cache.
        /// Each miss spawns a full prepareMarkdownForRender +
        /// renderer.render + off-screen UITextView measure, which on iPhone
        /// 17 Pro Max + 120Hz + CJK + emoji costs ~50-200ms per call.
        /// SwiftUI calls sizeThatFits at two widths per layout pass, so
        /// streaming a single message accumulates main-thread work
        /// faster than it drains -> background watchdog 0x8BADF00D.
        var lastFullMeasureBindingLen: Int = 0
        var lastFullMeasureHeight: [Int: CGFloat] = [:]
        var lastFullMeasureAt: CFAbsoluteTime = 0
        fileprivate var renderer = MarkdownNSRenderer(baseFontSize: FontSettings.shared.scaledMessage(16.5))

        /// [WordFade] The textView whose storage the fade animator mutates.
        /// Set on the append fast path so the animator's redraw closure can
        /// repaint it. Weak — the SwiftUI representable owns the view.
        weak var fadeTextView: SelectableMarkdownTextView?

        /// [WordFade] Drives word-by-word alpha fade-in for streamed tokens.
        /// Created lazily on first append so non-streaming / history cells
        /// (which never hit the fast path) never allocate a CADisplayLink.
        /// Its redraw closure repaints whatever `fadeTextView` currently points
        /// at, so a Coordinator reused across textViews stays correct.
        lazy var fadeAnimator: TextFadeAnimator = TextFadeAnimator { [weak self] in
            self?.fadeTextView?.setNeedsDisplay()
        }

        /// Off-screen textView used by `sizeThatFits` to measure pending
        /// attributedText that hasn't been committed to the on-screen
        /// textView yet. Writing pending text into the live `uiView` from
        /// inside `sizeThatFits` is what caused the watchdog hang seen in
        /// `Minis-2026-05-13-084827.ips`: it rebuilds attachment subviews
        /// and calls `addSubview` → `setNeedsLayout` on the textView
        /// during SwiftUI's measurement pass, which then triggers SwiftUI
        /// to re-invoke `sizeThatFits` indefinitely.
        ///
        /// Configured once and reused across measurement calls. Layout is
        /// driven by `sizeThatFits` — never attached to a window.
        fileprivate lazy var measureTextView: UITextView = {
            let tv = SelectableMarkdownTextView()
            tv.isScrollEnabled = false
            tv.isEditable = false
            tv.isSelectable = false
            // [ClipFix 2026-05-16] Match the live SelectableMarkdownTextView's
            // textContainerInset (init at line ~3597 sets top=4 bottom=4).
            // Previously this was `.zero`, so mtv.sizeThatFits returned 8pt
            // less than the on-screen UITextView actually rendered, and
            // every attachment-bearing cell (tables, code blocks, images)
            // got a cell.frame 8pt shorter than its content — clipping the
            // last visual line. Verified by the ClipDiag log: BR path
            // (uiView with inset=4/4) returned diff≈-0.5 while HIT path
            // (mtv-written cached value) returned diff=+8.0 for the same
            // text type.
            tv.textContainerInset = UIEdgeInsets(top: 4, left: 0, bottom: 4, right: 0)
            tv.textContainer.lineFragmentPadding = 0
            tv.backgroundColor = .clear
            return tv
        }()

        @available(iOS 17.0, *)
        func textView(_ textView: UITextView, primaryActionFor textItem: UITextItem, defaultAction: UIAction) -> UIAction? {
            if case .link(let url) = textItem.content {
                return UIAction { [weak self] _ in
                    if let openURL = self?.openURL {
                        openURL(url)
                    } else {
                        UIApplication.shared.open(url)
                    }
                }
            }
            // [D1 T-ios-table-attachment-tap-preview-ios18] A TableAttachment
            // carries a 1×1 transparent placeholder image (needed for
            // attachmentBounds), so on iOS 18 and below the host UITextView
            // treats a single tap on it as an IMAGE text-item and pops the
            // system "拷贝图像/存入相机胶卷" preview. Suppress that here by
            // returning a no-op action; the real table interaction lives on the
            // overlaid TableScrollView, which still scrolls/selects. iOS 19+
            // changed the system behavior, so leave its default untouched.
            if #available(iOS 19, *) {
                // iOS 19+: default behavior, no change.
            } else if case .textAttachment(let attachment) = textItem.content,
                      attachment is TableAttachment {
                return UIAction { _ in }
            }
            return defaultAction
        }

        @available(iOS 17.0, *)
        func textView(_ textView: UITextView, menuConfigurationFor textItem: UITextItem, defaultMenu: UIMenu) -> UITextItem.MenuConfiguration? {
            switch textItem.content {
            case .link(let url):
                let copyAction = UIAction(title: AppLocalized("Copy Link"), image: UIImage(systemName: "doc.on.doc")) { _ in
                    UIPasteboard.general.string = url.absoluteString
                }
                let openAction = UIAction(title: AppLocalized("Open in Safari"), image: UIImage(systemName: "safari")) { _ in
                    UIApplication.shared.open(url)
                }
                var actions = [copyAction, openAction]
                if let sid = textView.owningChatSearchLink?.sessionId, ChatFloatingStore.allowed(sid),
                   ChatFloatingStore.Source.web(url).valid {
                    actions.append(UIAction(title: "在浮窗打开", image: UIImage(systemName: "pip.enter")) { [weak textView] _ in
                        guard textView?.owningChatSearchLink?.sessionId == sid else { return }
                        ChatFloatingStore.shared.minimize(.web(url), session: sid)
                    })
                }
                let menu = UIMenu(children: actions)
                return UITextItem.MenuConfiguration(preview: nil, menu: menu)
            case .textAttachment(let attachment):
                // [D1 T-ios-table-attachment-tap-preview-ios18] On iOS 18 and
                // below, a tap on a table attachment must not present the image
                // preview. Offer a real "Copy Table" menu (tab-separated text,
                // same payload as the TableScrollView copyTable path) instead of
                // the empty menu, and a nil preview so no image sheet appears.
                // iOS 19+ behavior is unchanged (falls through to the logic
                // below).
                if #available(iOS 19, *) {
                    // iOS 19+: no special-casing, use the logic below.
                } else if let tableAttach = attachment as? TableAttachment {
                    let copyTableAction = UIAction(
                        title: AppLocalized("Copy Table"),
                        image: UIImage(systemName: "tablecells")
                    ) { _ in
                        UIPasteboard.general.string = tableAttach.plainText()
                    }
                    return UITextItem.MenuConfiguration(preview: nil, menu: UIMenu(children: [copyTableAction]))
                }
                guard let imageAttach = attachment as? ImageAttachment,
                      let image = imageAttach.loadedImage else {
                    // Suppress system default menu (which would copy/save the
                    // 1×1 transparent placeholder) when no real image is loaded.
                    return UITextItem.MenuConfiguration(preview: nil, menu: UIMenu(children: []))
                }
                let copyAction = UIAction(title: AppLocalized("Copy Image"), image: UIImage(systemName: "doc.on.doc")) { _ in
                    UIPasteboard.general.image = image
                }
                let saveAction = UIAction(title: AppLocalized("Save to Camera Roll"), image: UIImage(systemName: "square.and.arrow.down")) { _ in
                    PHPhotoLibrary.requestAuthorization(for: .addOnly) { status in
                        guard status == .authorized || status == .limited else { return }
                        PHPhotoLibrary.shared().performChanges {
                            PHAssetChangeRequest.creationRequestForAsset(from: image)
                        }
                    }
                }
                var actions = [copyAction, saveAction]
                if let sid = textView.owningChatSearchLink?.sessionId, ChatFloatingStore.allowed(sid) {
                    let item = GalleryItem(id: imageAttach.source, title: "图片", load: { image })
                    actions.append(UIAction(title: "在浮窗打开", image: UIImage(systemName: "pip.enter")) { [weak textView] _ in
                        guard textView?.owningChatSearchLink?.sessionId == sid else { return }
                        ChatFloatingStore.shared.minimize(.gallery(item), session: sid)
                    })
                }
                let menu = UIMenu(children: actions)
                return UITextItem.MenuConfiguration(preview: nil, menu: menu)
            @unknown default:
                return nil
            }
        }

        func textViewDidChangeSelection(_ textView: UITextView) {
            (textView as? SelectableMarkdownTextView)?.updateSelectionState()
        }

        func textView(_ textView: UITextView, shouldInteractWith URL: URL, in characterRange: NSRange, interaction: UITextItemInteraction) -> Bool {
            if interaction == .presentActions {
                let alert = UIAlertController(title: URL.absoluteString, message: nil, preferredStyle: .actionSheet)
                alert.addAction(UIAlertAction(title: AppLocalized("Copy Link"), style: .default) { _ in
                    UIPasteboard.general.string = URL.absoluteString
                })
                alert.addAction(UIAlertAction(title: AppLocalized("Open in Safari"), style: .default) { _ in
                    UIApplication.shared.open(URL)
                })
                alert.addAction(UIAlertAction(title: AppLocalized("Cancel"), style: .cancel))
                if let scene = UIApplication.shared.connectedScenes.first as? UIWindowScene,
                   let root = scene.windows.first?.rootViewController {
                    var presenter = root
                    while let presented = presenter.presentedViewController { presenter = presented }
                    if let popover = alert.popoverPresentationController {
                        popover.sourceView = textView
                        let glyphRange = textView.layoutManager.glyphRange(forCharacterRange: characterRange, actualCharacterRange: nil)
                        popover.sourceRect = textView.layoutManager.boundingRect(forGlyphRange: glyphRange, in: textView.textContainer)
                    }
                    presenter.present(alert, animated: true)
                }
                return false
            }
            if let openURL {
                openURL(URL)
            } else {
                UIApplication.shared.open(URL)
            }
            return false
        }
    }
}

// MARK: - Minis URL Resolution (bridged from AIChatView)

/// Resolves a `minis://` URL to a local file URL.
/// Keeps resolution behavior aligned with AIChatView's minis resolver.
private func resolveMinisFileURLForNativeText(url: URL) -> URL? {
    guard url.scheme == "minis" else { return nil }
    guard let host = url.host else {
        imgLogger.warning("[MinisImage][Resolve] no host in URL: \(url.absoluteString)")
        return nil
    }
    // Try the single-decoded subpath first; fall back to a double-decoded
    // variant when an inline-image link arrives double-encoded. This is the
    // same tolerant resolution the other 4 minis:// resolvers already use; this
    // one (the inline-markdown image resolver) was the remaining single-decode
    // holdout, so double-encoded non-ASCII inline image names still failed here.
    // [T-ios-file-preview-stale-cache, completing T-fix-double-encoding 2026-06-01]
    let subPaths = MinisURLPathDecoding.subPathCandidates(for: url)
    imgLogger.info("[MinisImage][Resolve] BEGIN url=\(url.absoluteString) host=\(host) subPaths=\(subPaths) activeSession=\(AIChatViewModel.activeSessionId ?? "nil")")
    let fm = FileManager.default

    // Primary: active session persistent storage
    if let sid = AIChatViewModel.activeSessionId {
        for subPath in subPaths {
            let persistURL = AIChatViewModel.minisPersistentBase
                .appendingPathComponent(sid, isDirectory: true)
                .appendingPathComponent(host, isDirectory: true)
                .appendingPathComponent(subPath)
            imgLogger.info("[MinisImage][Resolve] checking session path=\(persistURL.path)")
            if fm.fileExists(atPath: persistURL.path) {
                let size = (try? fm.attributesOfItem(atPath: persistURL.path)[.size] as? Int64) ?? -1
                imgLogger.info("[MinisImage][Resolve] FOUND in active session=\(sid) path=\(persistURL.path) size=\(size)")
                return persistURL
            }
        }
        imgLogger.info("[MinisImage][Resolve] NOT in active session=\(sid)")
    } else {
        imgLogger.info("[MinisImage][Resolve] no active session — skipping session lookup")
    }

    // Global namespaces (not session-scoped)
    if host == "skills" {
        for subPath in subPaths {
            let candidate = AIChatViewModel.minisSkillsPersistentDir.appendingPathComponent(subPath)
            imgLogger.info("[MinisImage][Resolve] checking global skills path=\(candidate.path)")
            if fm.fileExists(atPath: candidate.path) {
                let size = (try? fm.attributesOfItem(atPath: candidate.path)[.size] as? Int64) ?? -1
                imgLogger.info("[MinisImage][Resolve] FOUND global skills path=\(candidate.path) size=\(size)")
                return candidate
            }
        }
    } else if host == "memory" {
        for subPath in subPaths {
            let candidate = AIChatViewModel.minisMemoryPersistentDir.appendingPathComponent(subPath)
            imgLogger.info("[MinisImage][Resolve] checking global memory path=\(candidate.path)")
            if fm.fileExists(atPath: candidate.path) {
                let size = (try? fm.attributesOfItem(atPath: candidate.path)[.size] as? Int64) ?? -1
                imgLogger.info("[MinisImage][Resolve] FOUND global memory path=\(candidate.path) size=\(size)")
                return candidate
            }
        }
    }

    // [T-ios-minisurl-cross-session-isolation] DO NOT scan all session dirs.
    // This is the main image-render resolve path; the old "scan every session
    // and return the first same-named file" loop was the same P0 isolation
    // leak fixed in resolveMinisFileURL — session B rendering
    // model-use-zimage-0.jpg would resolve to session A's image. minis:// is
    // session-scoped; not-found is the correct result for a cross-session ref.
    //
    // The rootfs `/var/minis/<host>` fallback is kept ONLY for the global,
    // non-session-scoped namespaces (skills/memory/shared) — for those it just
    // points at the same global dir the iSH mount binds to. We explicitly
    // restrict it to those hosts so it can never reach another session's
    // attachments via whichever session happens to be mounted.
    let globalHosts: Set<String> = ["skills", "memory", "shared"]
    if globalHosts.contains(host) {
        for subPath in subPaths {
            let rootfsURL = RootfsManager.shared.dataPath
                .appendingPathComponent("var/minis", isDirectory: true)
                .appendingPathComponent(host, isDirectory: true)
                .appendingPathComponent(subPath)
            if fm.fileExists(atPath: rootfsURL.path) {
                let size = (try? fm.attributesOfItem(atPath: rootfsURL.path)[.size] as? Int64) ?? -1
                imgLogger.info("[MinisImage][Resolve] FOUND in global rootfs path=\(rootfsURL.path) size=\(size)")
                return rootfsURL
            }
        }
    }

    imgLogger.warning("[MinisImage][Resolve] NOT FOUND in active session / global dirs url=\(url.absoluteString) host=\(host) subPaths=\(subPaths) (cross-session scan disabled for isolation)")
    return nil
}
