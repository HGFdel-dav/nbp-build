// Inline 438 host. Use the 1.16 registry/layout verbatim, but re-enter this
// chat's existing iOS 15 previews instead of adding a second scene or browser.
import SwiftUI
import Combine
import AVFoundation
import WebKit

/// Stable across sheet ↔ full screen ↔ bubble. No disk state and no cross-chat
/// sharing, even if two independent pages have the same initial URL.
struct ChatFloatPage: Identifiable {
    let id = UUID()
    let owner: String?
    let url: URL
    let local: Bool
    let holder: WebViewHolder
    var fullScreen = false
    var windowID: UUID? = nil

    @MainActor init(owner: String?, url: URL, local: Bool) {
        self.owner = owner
        self.url = url
        self.local = local
        holder = WebViewHolder(url: url, localFile: local)
    }

    @MainActor func suspend() {
        holder.webView.pauseAllMediaPlayback(completionHandler: nil)
        holder.webView.setAllMediaPlaybackSuspended(true, completionHandler: nil)
    }

    @MainActor func resume() {
        holder.webView.setAllMediaPlaybackSuspended(false, completionHandler: nil)
    }

    @MainActor func release() {
        suspend()
        holder.stopLoading()
        BrowserWindowPlacement.preview(for: holder.webView).release()
    }
}


@MainActor final class ChatFloatingStore: ObservableObject {
    static let shared = ChatFloatingStore()
    static let enabledKey = "chat.floatingWindowsEnabled"
    static var enabled: Bool { UserDefaults.standard.object(forKey: enabledKey) as? Bool ?? true }
    enum Source: Equatable {
        case web(URL), html(URL), picture(URL), video(URL), audio(URL), text(URL), markdown(URL), gallery(GalleryItem), document(URL)
        var icon: String {
            switch self {
            case .web, .html: return "globe"
            case .picture, .gallery: return "photo"
            case .video: return "play.rectangle.fill"
            case .audio: return "waveform"
            case .text, .markdown, .document: return "doc.text"
            }
        }
        var caption: String {
            switch self {
            case .web: return "网页"
            case .html: return "HTML"
            case .picture, .gallery: return "图片"
            case .video: return "视频"
            case .audio: return "音频"
            case .text, .markdown, .document: return "文档"
            }
        }
        // Commands supply a URL, never an arbitrary local file path. Reuse
        // the same owner-scoped resolver and classification as a tapped link.
        static func preview(_ url: URL, session: String) -> Source? {
            if Source.web(url).valid { return .web(url) }
            guard url.scheme?.lowercased() == "minis", !url.hasDirectoryPath,
                  let file = resolveMinisFileURL(url: url, sessionId: session), file.isFileURL else { return nil }
            let ext = url.pathExtension.lowercased()
            if minisImageExtensions.contains(ext) { return .picture(file) }
            if minisVideoExtensions.contains(ext) { return .video(file) }
            if minisAudioExtensions.contains(ext) { return .audio(file) }
            if minisMarkdownExtensions.contains(ext) { return .markdown(file) }
            if minisTextExtensions.contains(ext) { return .text(file) }
            if minisHTMLExtensions.contains(ext) { return .html(file) }
            if minisDocumentExtensions.contains(ext) { return .document(file) }
            return nil
        }
        var valid: Bool {
            switch self {
            case .web(let url):
                return ["https", "http"].contains(url.scheme?.lowercased() ?? "") && url.host != nil &&
                    url.user == nil && url.password == nil
            case .gallery: return true
            case .html(let url), .picture(let url), .video(let url), .audio(let url), .text(let url), .markdown(let url), .document(let url):
                return url.isFileURL
            }
        }
    }
    struct Item: Identifiable {
        let id: UUID
        var source: Source
        var position: FloatingBubblePlacement
        var page: ChatFloatPage? = nil
        var player: AVPlayer? = nil
    }
    private var registry = FloatingWindowRegistry<UUID>()
    @Published private var items: [UUID: Item] = [:]
    private var settings: AnyCancellable?

    private init() {
        settings = NotificationCenter.default.publisher(for: UserDefaults.didChangeNotification)
            .receive(on: DispatchQueue.main).sink { [weak self] _ in
                if !Self.enabled { self?.reset() }
            }
    }
    static func allowed(_ session: String?) -> Bool {
        guard let session, !session.isEmpty, enabled, AppLifecycle.isActive,
              AIChatViewModel.activeSessionId == session else { return false }
        let lock = SessionLockStore.shared
        return !lock.appIsLocked && !lock.showPrivacyScreen && !lock.isLocked(session) && !lock.isVisuallyLocked(session)
    }
    private func release(_ id: UUID) {
        guard let item = items.removeValue(forKey: id) else { return }
        item.page?.release()
        item.player?.pause()
        if case .audio(let url) = item.source {
            GlobalAudioPlayer.shared.closeFloat(id, url: url)
        }
    }

    func owns(_ id: UUID, session: String, source: Source) -> Bool {
        registry.sessionKey(of: id) == session && items[id]?.source == source
    }

    func retainVideo(_ player: AVPlayer, id: UUID, session: String, url: URL) -> Bool {
        guard Self.allowed(session), owns(id, session: session, source: .video(url)) else { return false }
        if items[id]?.player !== player {
            items[id]?.player?.pause()
            items[id]?.player = player
        }
        return true
    }

    func pauseVideo(_ id: UUID) {
        // A command-created bubble acquires its player only on first display.
        items[id]?.player?.pause()
    }

    func reset() {
        MinisOpenURLBroker.shared.clearFloats()
        guard !registry.isEmpty || !items.isEmpty else { return }
        registry = FloatingWindowRegistry<UUID>()
        for id in Array(items.keys) { release(id) }
    }
    func discard(_ session: String) {
        MinisOpenURLBroker.shared.discard(session)
        for id in registry.removeSession(session) { release(id) }
    }
    func visible(_ session: String) -> [Item] {
        guard Self.allowed(session) else { return [] }
        return registry.visibleIDs(activeKey: session).compactMap { items[$0] }
    }
    @discardableResult func minimize(_ source: Source, session: String, page: ChatFloatPage? = nil,
                                     video: AVPlayer? = nil, existingID: UUID? = nil, fromPreview: Bool = false) -> Bool {
        guard Self.allowed(session), source.valid else { return false }
        if let page {
            guard page.owner == session, source == (page.local ? .html(page.url) : .web(page.url)) else { return false }
        }
        let current = visible(session)
        let match: Item?
        if let existingID {
            // A delayed dismissal cannot resurrect an evicted item or claim its replacement.
            guard owns(existingID, session: session, source: source), let existing = items[existingID] else { return false }
            match = existing
        } else {
            match = current.first { item in
                guard item.source == source else { return false }
                if let page { return item.page?.holder === page.holder }
                return true
            }
        }
        let id = match?.id ?? UUID()
        if match != nil { registry.touch(id) }
        else if let evicted = registry.add(id, to: session, seen: true) { release(evicted) }
        var item = match ?? Item(id: id, source: source,
                                 position: FloatingBubblePlacement(edge: .trailing, yFraction: 0.28 + CGFloat(current.count % 3) * 0.18))
        item.source = source
        if var page {
            page.windowID = id
            page.suspend()
            item.page = page
        }
        if let video {
            if item.player !== video { item.player?.pause() }
            video.pause()
            item.player = video
        }
        if fromPreview, case .audio(let url) = source { GlobalAudioPlayer.shared.claimFloat(id, url: url, session: session) }
        items[id] = item
        return true
    }

    func selected(_ id: UUID, session: String) -> Item? {
        guard Self.allowed(session), registry.sessionKey(of: id) == session, var item = items[id] else { return nil }
        registry.touch(id)
        if item.page == nil {
            switch item.source {
            case .web(let url): item.page = ChatFloatPage(owner: session, url: url, local: false)
            case .html(let url): item.page = ChatFloatPage(owner: session, url: url, local: true)
            default: break
            }
        }
        item.page?.windowID = id
        items[id] = item
        return item
    }
    func move(_ id: UUID, session: String, to position: FloatingBubblePlacement) {
        guard Self.allowed(session), registry.sessionKey(of: id) == session else { return }
        registry.touch(id)
        items[id]?.position = position
    }
    func close(_ id: UUID, session: String) {
        guard Self.allowed(session), registry.sessionKey(of: id) == session else { return }
        _ = registry.remove(id)
        release(id)
    }
}

@MainActor struct ChatFloatButton: View {
    let session: String?
    let source: ChatFloatingStore.Source
    let page: ChatFloatPage?
    let video: AVPlayer?
    let existingID: UUID?
    let didMinimize: () -> Void
    @AppStorage(ChatFloatingStore.enabledKey) private var enabled = true
    @ObservedObject private var lock = SessionLockStore.shared
    @State private var originalSession: String?
    @Environment(\.scenePhase) private var phase

    init(session: String?, source: ChatFloatingStore.Source, page: ChatFloatPage? = nil,
         video: AVPlayer? = nil, existingID: UUID? = nil, didMinimize: @escaping () -> Void) {
        self.page = page
        self.video = video
        self.existingID = existingID
        self.session = session
        self.source = source
        self.didMinimize = didMinimize
        _originalSession = State(initialValue: session)
    }

    var body: some View {
        if enabled, phase == .active, let session, session == originalSession, !lock.appIsLocked,
           ChatFloatingStore.allowed(session), source.valid {
            Button {
                if ChatFloatingStore.shared.minimize(source, session: session, page: page,
                                                      video: video, existingID: existingID, fromPreview: true) { didMinimize() }
            } label: {
                Image(systemName: "pip.enter")
                    .font(.body.weight(.medium)).foregroundColor(.primary)
                    .frame(width: 44, height: 44).background(.regularMaterial, in: Circle())
            }.buttonStyle(.plain).accessibilityLabel("收进浮窗")
        }
    }
}

@MainActor struct ChatFloatingHost: View {
    let session: String
    let composerHeight: CGFloat
    let open: (ChatFloatingStore.Item) -> Void
    @AppStorage(ChatFloatingStore.enabledKey) private var enabled = true
    @ObservedObject private var store = ChatFloatingStore.shared
    @ObservedObject private var lock = SessionLockStore.shared
    @Environment(\.scenePhase) private var phase
    var body: some View {
        if enabled, phase == .active, !lock.appIsLocked, !lock.showPrivacyScreen,
           !lock.isLocked(session), !lock.isVisuallyLocked(session) {
            let items = store.visible(session)
            if !items.isEmpty {
                GeometryReader { proxy in
                    let safe = proxy.safeAreaInsets
                    let avoid = FloatingAvoidance(safeArea: FloatingInsets(top: safe.top + 48, left: safe.leading,
                                                                          bottom: safe.bottom, right: safe.trailing),
                                                  composerHeight: max(64, composerHeight))
                    let frames = FloatingWindowLayout.bubbleFrames(items.map(\.position), bar: nil,
                                                                    bounds: proxy.size, avoid: avoid)
                    ForEach(Array(items.enumerated()), id: \.element.id) { index, item in
                        ChatFloatingIcon(item: item, session: session, rect: frames[index],
                                         size: proxy.size, avoid: avoid, open: open)
                    }
                }
            }
        }
    }
}

@MainActor private struct ChatFloatingIcon: View {
    let item: ChatFloatingStore.Item
    let session: String
    let rect: CGRect
    let size: CGSize
    let avoid: FloatingAvoidance
    let open: (ChatFloatingStore.Item) -> Void
    @GestureState private var delta: CGSize = .zero
    var body: some View {
        Button {
            if let selected = ChatFloatingStore.shared.selected(item.id, session: session) { open(selected) }
        } label: {
            Image(systemName: item.source.icon)
                .font(.system(size: 21, weight: .medium))
                .frame(width: rect.width, height: rect.height)
                .background(.regularMaterial, in: Circle())
                .overlay(Circle().stroke(Color.primary.opacity(0.16), lineWidth: 0.5))
                .shadow(color: .black.opacity(0.14), radius: 4, y: 2)
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(Text("打开\(item.source.caption)浮窗"))
        .contextMenu {
            Button(role: .destructive) { ChatFloatingStore.shared.close(item.id, session: session) } label: {
                Label("关闭浮窗", systemImage: "xmark.circle")
            }
        }
        .highPriorityGesture(DragGesture(minimumDistance: 8, coordinateSpace: .global)
            .updating($delta) { value, state, _ in state = value.translation }
            .onEnded { value in
                let edge = FloatingWindowLayout.dragEdge(centerX: rect.midX + value.translation.width,
                                                          bounds: size, avoid: avoid)
                let fraction = FloatingWindowLayout.bubbleYFraction(centerY: rect.midY + value.translation.height,
                                                                     bounds: size, avoid: avoid)
                ChatFloatingStore.shared.move(item.id, session: session, to: .init(edge: edge, yFraction: fraction))
            })
        .position(x: rect.midX + delta.width, y: rect.midY + delta.height)
    }
}
