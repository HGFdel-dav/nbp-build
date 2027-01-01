import SwiftUI
import UIKit
import Combine
import UniformTypeIdentifiers

extension Notification.Name {
    /// Posted by toggleUsage to tell the Coordinator to re-snapshot so the
    /// footer cell is inserted or removed on demand.
    static let messageListNeedsResnapshot = Notification.Name("messageListNeedsResnapshot")

    /// [T-ios-user-attach-mount-invalidate #182-followup] Posted by the send
    /// queue's drain when it mounts processed attachments onto an
    /// already-inserted user message (`chatMsg.attachments = attMetas`).
    /// `object` is the message's UUID.
    ///
    /// The mount is a +70pt-per-row in-place content change on a cell whose
    /// item identity does not move, so nothing on the normal invalidation path
    /// (reconfigure / prepareForReuse) runs. Device forensics (2026-08-08)
    /// showed the failure chain when the cell's
    /// FIRST real self-size lands inside the pre-mount window: the tile-less
    /// height (~68pt) enters `heightCache`, every later correct re-seed is
    /// rejected by `setPrecalcHeight`'s occupied-slot guard, and the
    /// width-matched cell cache + streaming-window short-circuit serve the
    /// stale height for the rest of the turn — the bubble truncates to one
    /// line with the tile seemingly detached above it. The Coordinator's
    /// handler breaks the chain with a TARGETED invalidation of that one cell.
    static let minisUserAttachmentsMounted = Notification.Name("minisUserAttachmentsMounted")
}

// MARK: - Thinking shape invalidation (independent of hosting render revisions)

/// Model shape changes are authoritative, unlike a transient small UIKit fit.
/// This debt belongs to the complete item, not a row number or host generation.
/// Kept Foundation-free so the actual state machine can run in a Swift CLI test.
private struct ThinkingHeightReleaseState<Item: Hashable> {
    private(set) var expandedByItem: [Item: Bool] = [:]
    private(set) var pendingItems = Set<Item>()

    mutating func register(_ item: Item, expanded: Bool) {
        if expandedByItem[item] == nil { expandedByItem[item] = expanded }
    }

    @discardableResult
    mutating func record(_ item: Item, expanded: Bool) -> Bool {
        let previous = expandedByItem.updateValue(expanded, forKey: item)
        guard let previous, previous != expanded else { return false }
        pendingItems.insert(item)
        return true
    }

    func pendingExpansion(for item: Item) -> Bool? {
        pendingItems.contains(item) ? expandedByItem[item] : nil
    }

    mutating func complete(_ items: Set<Item>) {
        pendingItems.subtract(items)
    }

    mutating func retain(_ items: Set<Item>) {
        expandedByItem = expandedByItem.filter { items.contains($0.key) }
        pendingItems.formIntersection(items)
    }

    mutating func reset() {
        expandedByItem.removeAll()
        pendingItems.removeAll()
    }
}

// MARK: - CollectionViewMessageListV3

/// V3 message list: builds on V2's cell-per-block model but simplifies
/// the scroll stability architecture:
///
/// - **Single height source**: UIKit self-sizing only (no GeometryReader)
/// - **3-tier height resolution**: measured cache → precalc (NSAttributedString) → estimate
/// - **2-state scroll model**: autoScrolling / userBrowsing (replaces V2's 6+ mechanisms)
/// - **O(1) message lookup**: UUID index rebuilt on each snapshot
struct CollectionViewMessageListV3: UIViewControllerRepresentable {
    @ObservedObject var vm: AIChatViewModel
    var inputFocused: Bool
    var onRetryMessage: ((UUID) -> Void)?
    var onRetryLast: (() -> Void)?
    /// [T-ios-assistant-header-open-soul] Tap on the assistant identity row.
    var onOpenSoulSettings: (() -> Void)?
    var onEdit: ((UUID) -> Void)?
    var onDeleteFrom: ((UUID) -> Void)?
    var onWithdraw: ((UUID) -> Void)?
    var onResume: (() -> Void)?
    var onStop: (() -> Void)?
    /// [T-p2-shared-workspace] Human takeover of a browser tab from a tool
    /// sheet opened in THIS list (parent or helper mirror). Pauses that vm's
    /// loop; `onTakeoverDone` resumes it.
    var onBrowserTakeover: (() -> Void)?
    var onTakeoverDone: (() -> Void)?
    var onCompact: ((UUID) -> Void)?
    var onRevertCompact: (() -> Void)?
    var onForceSync: (() -> Void)?
    var onScreenshotImage: ((UIImage) -> Void)?
    var maxContentWidth: CGFloat
    var floatingBarHeight: CGFloat
    var inputBarHeight: CGFloat
    /// [T-115-chat-search] Pending jump-to-message request. The coordinator
    /// consumes it (nonce-gated) in updateUIViewController.
    var searchJump: MessageSearchJump? = nil
    var searchLink: ChatSearchLink? = nil

    func makeUIViewController(context: Context) -> MessageListViewController {
        let vc = MessageListViewController()
        context.coordinator.attach(to: vc, vm: vm)
        context.coordinator.bindFileAttachmentSession(vm.sessionId)
        // Drops are handled exclusively by the SwiftUI `.onDrop` on the chat
        // root view. Previously a UIDropInteraction here intercepted drops on
        // top of the collection view, which (a) suppressed SwiftUI's
        // isTargeted highlight on the first drop and (b) on iPadOS 26.5 left
        // SwiftUI's drop session state half-tracked, sticking the highlight
        // on the second drag. See T-filedrop GH#12.
        return vc
    }

    func updateUIViewController(_ vc: MessageListViewController, context: Context) {
        let coord = context.coordinator
        coord.searchLink = searchLink
        searchLink?.sessionId = vm.sessionId
        searchLink?.displayed = { [weak coord] in
            coord?.displayedSearchItems() ?? []
        }
        // [T-ios-scrollbtn-vm-split] The coordinator captured `vm` once in
        // makeUIViewController → attach. SwiftUI reuses this representable's
        // platform VC (and coordinator) across AIChatView re-creations, so when
        // the ViewModelCache hands the re-created view a NEW AIChatViewModel
        // instance for the same session, the coordinator kept driving the OLD
        // one: every isNearBottom write landed on a VM nothing was observing,
        // while the overlay's VM stayed at its initial isNearBottom=true — the
        // floating ↑/↓ buttons never appeared again for the whole session
        // (device ring trace: coordinator vm read false at every sync while
        // the buttons stayed hidden at diff≈2700pt from the bottom).
        coord.rebindViewModelIfNeeded(vm)
        coord.bindFileAttachmentSession(vm.sessionId)
        coord.onRetryMessage = onRetryMessage
        coord.onOpenSoulSettings = onOpenSoulSettings
        coord.onRetryLast = onRetryLast
        coord.onEdit = onEdit
        coord.onDeleteFrom = onDeleteFrom
        coord.onWithdraw = onWithdraw
        coord.onResume = onResume
        coord.onStop = onStop
        coord.sheetPresenter.onBrowserTakeover = onBrowserTakeover
        coord.sheetPresenter.onTakeoverDone = onTakeoverDone
        coord.onCompact = onCompact
        coord.onRevertCompact = onRevertCompact
        coord.onForceSync = onForceSync
        coord.onScreenshotImage = onScreenshotImage
        coord.maxContentWidth = maxContentWidth

        // [T-115-chat-search] Consume search-jump requests. AIChatView sets
        // searchJump only after the sheet has fully dismissed, so the list is
        // visible and stable when the jump scrolls.
        if searchJump == nil && coord.lastHandledSearchJump != nil {
            coord.clearSearchMark()
            coord.lastHandledSearchJump = nil
        }
        if let jump = searchJump, jump != coord.lastHandledSearchJump {
            coord.lastHandledSearchJump = jump
            coord.handleSearchJump(jump)
        }

        // Bottom inset base = input bar + tool bar overlay height + breathing room.
        // applySubViewportCompensation is the only writer of cv.contentInset.bottom;
        // it reads coord.baseBottomInset and adds overflow on top when needed.
        //
        // [T-bottom-occluded 0a6d3c92] introduced +16 to fix a perceived
        // clip of the last bubble's bottom text. That report turned out
        // to be the cell-height bug fixed in [ClipFix 2026-05-16]
        // (boundingRect / mtv missing textContainerInset). With cell
        // heights now accurate the +16 breathing room becomes pure
        // dead space — observed as ~100pt gap between the last bubble
        // and the composer top. Restored to the historical +8.
        let bottomPad: CGFloat = inputBarHeight + floatingBarHeight + 8
        let baseChanged = abs(coord.baseBottomInset - bottomPad) > 0.5
        // [T-sheet-inset-hold] 面板打开期间不跟着改内边距，避免列表被推一下。
        if baseChanged && !coord.insetHold {
            let cv = vc.collectionView!
            let previousBase = coord.baseBottomInset
            let wasSmaller = previousBase < bottomPad
            // Capture follow-intent BEFORE mutating the inset: enlarging the
            // inset enlarges maxOffset, so a user pinned at the bottom would
            // measure as >20pt away from it and fail the isNearBottom() guard.
            let wasNearBottomBefore = coord.isNearBottom()
            coord.baseBottomInset = bottomPad
            // Apply the base immediately so contentInset.bottom reflects the
            // new base before applySubViewportCompensation runs (which may
            // further inflate it). Compensation will overwrite if needed.
            cv.contentInset.bottom = bottomPad
            // [T-inputbar-shrink-content-bump] Re-pin on BOTH directions, not just
            // growth.
            //
            // The old condition was `wasSmaller && …`, so only an ENLARGING inset
            // re-pinned. A shrink was left to UIKit — and UIKit's response to
            // `maxContentOffset` dropping below the current `contentOffset` is to
            // clamp it, which reads on screen as the whole conversation jerking
            // UPWARD by exactly the shrink amount, then settling back when the next
            // scroll/settle re-pins it.
            //
            // Field trace (first message + tool card): inputBarHeight went
            // 115.36 → 193.36 → 115.36 as the tool-execution card expanded and
            // collapsed. baseBottomInset therefore moved 123.36 → 201.36 → 123.36,
            // i.e. maxContentOffset fell by 78pt on the way back down. Pinned at the
            // bottom, the offset was 78pt past the new maximum and got clamped —
            // the reported "content bumps up a bit, then returns".
            //
            // Growth still needs the re-pin for the documented reason (a larger
            // inset enlarges maxOffset, so a pinned user would otherwise be left
            // 78pt short of the bottom). Shrink needs it to hide the clamp. The
            // follow-intent gate is unchanged, so a user who has scrolled away is
            // still never yanked to the bottom by a composer resize.
            if coord.scrollMode == .autoScrolling || wasNearBottomBefore {
                if !wasSmaller {
                    AppLogger(category: "ScrollDiag").info("[ScrollDiag][baseInsetShrink] \(String(format: "%.2f", previousBase))→\(String(format: "%.2f", bottomPad)) inputBar=\(String(format: "%.2f", inputBarHeight)) offset=\(String(format: "%.1f", cv.contentOffset.y)) — re-pinning to hide the UIKit clamp")
                }
                coord.scrollMode = .autoScrolling
                // [T-inset-change-smooth] 底部浮条出现/消失会让 bottomPad 一次
                // 跳 120pt 以上（今天日志 310.33→186.67），原来直接改
                // contentOffset，屏幕上就是"内容猛地一抖"。缩小时改成 0.18s
                // 的过渡：位置一样正确，但看起来是滑过去而不是跳过去。
                if !wasSmaller {
                    UIView.animate(withDuration: 0.18,
                                   delay: 0,
                                   options: [.beginFromCurrentState, .allowUserInteraction]) {
                        coord.scrollToBottomNow(animated: false)
                    }
                } else {
                    coord.scrollToBottomNow(animated: false)
                }
            }
        }

        // [T-first-msg-top-gap 2026-07-18] Apply the top inset. User report
        // (iOS 16 screenshot): the first user bubble sat flush against the
        // opaque navbar — common to ALL of iOS 16-18, because
        // `baseContentInsetTop` (designed as "8pt manual padding on older
        // iOS", see its doc) was defined but never written into
        // cv.contentInset.top anywhere; the legacy nav layout doesn't extend
        // content behind the bar, so the collection view's own top edge IS
        // the navbar bottom and the first row rendered with zero breathing
        // room. iOS 26 returns 0 here (liquid-glass + .automatic adjustment
        // already position content), so this is a no-op there.
        let cvTop = vc.collectionView!
        if abs(cvTop.contentInset.top - coord.baseContentInsetTop) > 0.5 {
            cvTop.contentInset.top = coord.baseContentInsetTop
        }

        coord.applySubViewportCompensation(caller: "updateUIVC")

        // [T-message-list-empty-on-foreground] Backstop: if a snapshot was
        // deferred during a load (bind1) but binding 3's true→false edge was
        // missed (removeDuplicates collapse, or $isLoadingSession settling in
        // the same runloop cycle the snapshot was deferred), the list would be
        // stranded empty while the VM has messages. updateUIViewController runs
        // on every SwiftUI re-render (e.g. the toolbar updating — exactly the
        // observed "toolbar updates, list blank" symptom), so flush here once
        // loading has finished. Gated on NOT being in a streaming-suspend window
        // so we never pre-empt the suspend-resume machinery (which intentionally
        // holds hasPendingSnapshot during scroll-settle / background streaming);
        // that path has its own flush on resume. flushPendingSnapshotIfNeeded
        // no-ops when nothing is pending, so this is free on the happy path.
        if !vm.isLoadingSession && !vm.streamingUIUpdatesSuspended {
            coord.flushPendingSnapshotIfNeeded(caller: "updateUIVC-backstop")
        }

        if inputFocused != coord.lastInputFocused {
            let wasNearBottom = coord.scrollMode == .autoScrolling && coord.isNearBottom()
            coord.lastInputFocused = inputFocused
            if wasNearBottom {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [weak coord] in
                    coord?.scrollToBottomNow(animated: true)
                }
            }
        }
    }

    static func dismantleUIViewController(_ uiViewController: MessageListViewController, coordinator: Coordinator) {
        // Cancel unfinished retained-copy work when the list leaves its owner.
        // A mounted cover still owns its immutable lease through teardown.
        coordinator.fileAttachmentPresenter.reset()
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    enum Section { case main }
}

// MARK: - V3 Bridged Cell Views (no GeometryReader)

/// Header: "✦ Minis" label at the top of each assistant turn.
/// Name comes from SOUL.md (user-editable in Soul Settings).
///
/// [T-ios-assistant-header-open-soul] Tapping the row opens Soul Settings.
/// The row shows the identity the user configured there, so it is the
/// obvious place to reach for when changing it.
private struct BridgedAssistantHeaderV3: View {
    @ObservedObject var message: ChatMessage
    var maxWidth: CGFloat = 0
    /// Persona assigned to this chat/folder, if any. The id is resolved by the
    /// coordinator (session override first, then folder); the cell only reads
    /// the library. Refreshed on .personaDidChange.
    var personaId: String? = nil
    @State private var soulMeta: SoulMetadata = SoulStore.cachedMetadata
    @State private var persona: AgentPersona? = nil
    /// [T-ios-assistant-header-open-soul] Injected, NOT read from the
    /// environment.
    ///
    /// `\.openMinisURL` is set on AIChatView, but each cell here is hosted in
    /// its own `UIHostingConfiguration`, which starts a fresh SwiftUI hierarchy
    /// rather than inheriting that one. Reading the environment inside a cell
    /// therefore silently yields the key's default — an action that returns
    /// `.systemAction` and does nothing. (Verified on device: the tap fired, no
    /// navigation happened, and no deep-link log line appeared.) So the handler
    /// is threaded down the same way every other cell callback already is.
    var onOpenSoulSettings: (() -> Void)?

    private var displayName: String {
        if let name = persona?.name.trimmingCharacters(in: .whitespacesAndNewlines), !name.isEmpty {
            return name
        }
        return soulMeta.name.isEmpty ? "Minis" : soulMeta.name
    }

    private var displayIcon: String {
        if let icon = persona?.icon, !icon.isEmpty { return icon }
        return soulMeta.icon
    }

    private func refreshPersona() {
        guard let pid = personaId, !pid.isEmpty else {
            persona = nil
            return
        }
        persona = PersonaStore.shared.persona(id: pid)
    }

    var body: some View {
        HStack(spacing: 6) {
            // [T-soul-custom-icon] Honours a user-chosen emoji or image;
            // falls back to the gradient sparkle when unset, so headers for
            // users who never customized are pixel-identical to before.
            // The icon is square by construction (SoulIconImage.encode
            // crops), so an image cannot make this row taller than a glyph
            // does. At 22pt it now exceeds the .body cap-height beside it,
            // so it — not the text — sets the row height; the estimated
            // height seed below was re-measured to match.
            SoulIconView(
                icon: displayIcon,
                size: 22,
                sparkleGradient: LinearGradient(
                    colors: [Color(red: 0.72, green: 0.69, blue: 0.59),
                             Color(red: 0.6, green: 0.6, blue: 0.55)],
                    startPoint: .topLeading,
                    endPoint: .bottomTrailing
                ),
                cornerRadius: 5
            )
            Text(displayName)
                .font(.body.weight(.semibold))
                .foregroundStyle(ChatColors.primaryText)
        }
        // [T-ios-assistant-header-open-soul] Hit area and tap, applied to the
        // icon+name HStack only — NOT to the full-width row below it.
        //
        // The `.frame(maxWidth: .infinity)` modifiers further down stretch this
        // header across the whole message column; making that tappable would
        // turn the empty space beside the name into a button and swallow taps
        // meant for the transcript.
        //
        // `contentShape` makes the whole icon+name box (including the 6pt gap)
        // hittable rather than only the glyph and text pixels.
        //
        // On the 44pt HIG target: the row is deliberately NOT grown to 44pt.
        // This header measures ~30pt (icon-driven since 22pt) and the cell
        // height is UIKit-self-sized, so enlarging the frame would
        // shift every assistant message in the transcript — the task explicitly
        // asks not to disturb layout. Instead the touch target is widened
        // horizontally (the tappable box spans icon + gap + full name, well
        // over 44pt across) and the 28pt height is left alone. That is the
        // trade the surrounding code forces; growing it would need the height
        // constant re-measured, which is out of scope here.
        .contentShape(Rectangle())
        .onTapGesture { onOpenSoulSettings?() }
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.isButton)
        .accessibilityLabel(AppLocalized("Open Soul settings"))
        .accessibilityHint(AppLocalized("Change the assistant's name, icon and personality"))
        .onReceive(NotificationCenter.default.publisher(for: .soulMdChanged)) { _ in
            soulMeta = SoulStore.cachedMetadata
        }
        .onAppear { refreshPersona() }
        .onReceive(NotificationCenter.default.publisher(for: .personaDidChange)) { _ in
            refreshPersona()
        }
        .padding(.top, 4)
        .padding(.bottom, 0)
        .frame(maxWidth: .infinity, alignment: .leading)
        .frame(maxWidth: maxWidth > 0 ? maxWidth : .infinity, alignment: .leading)
        .frame(maxWidth: .infinity)
        .padding(.horizontal, 16)
        .opacity(message.isCompactedHistory ? 0.5 : 1.0)
        .accessibilityIdentifier("assistantHeader")
    }
}

/// Single block within an assistant turn — text, tool capsule, or info.
/// V3: No GeometryReader — UIKit self-sizing is the sole height source.
private struct BridgedAssistantBlockV3: View {
    @ObservedObject var block: AssistantBlock
    @ObservedObject var message: ChatMessage
    @ObservedObject var bridge: CellStateBridgeV2
    var maxWidth: CGFloat

    private var blockAccessibilityId: String {
        switch block.kind {
        case .text: return "assistantTextBlock"
        case .thinking: return "assistantThinkingBlock"
        case .shellTool: return "assistantShellBlock"
        case .fileReadTool: return "assistantFileReadBlock"
        case .fileWriteTool: return "assistantFileWriteBlock"
        case .fileEditTool: return "assistantFileEditBlock"
        case .browserTool: return "assistantBrowserBlock"
        case .readImageTool: return "assistantReadImageBlock"
        case .memoryTool: return "assistantMemoryBlock"
        case .delegateTool: return "assistantDelegateBlock"
        case .info: return "assistantInfoBlock"
        case .questionCard: return "assistantQuestionBlock"
        }
    }

    var body: some View {
        AssistantBlockView(
            block: block,
            message: message,
            isActiveMessage: bridge.isActiveMessage,
            commandStartTime: bridge.isActiveMessage ? bridge.commandStartTime : nil,
            onStop: bridge.isActiveMessage ? bridge.onStop : nil,
            onTapBlank: { _ in
                toggleUsage()
            },
            onCopyScreenshot: { bridge.onCopyScreenshot?() },
            // [T-selection-menu-minis-tts] Selection-menu TTS: whole-reply
            // replay is suppressed while this reply is still streaming (same
            // rule as the overlay context menu); Read Selection stays available.
            onReadAloud: bridge.isStreaming ? nil : bridge.onReadAloud,
            onSpeakText: bridge.onSpeakText,
            browserPool: bridge.browserPool,
            toolSnapshots: bridge.toolSnapshots,
            highlightedBlockId: .constant(nil),
            detailBlock: $bridge.detailBlock
        )
        .frame(maxWidth: maxWidth > 0 ? maxWidth : nil, alignment: .leading)
        .frame(maxWidth: .infinity)
        .padding(.horizontal, 16)
        .opacity(message.isCompactedHistory ? 0.5 : 1.0)
        .accessibilityIdentifier(blockAccessibilityId)
        // Context menu on zero-size overlay so it doesn't inflate self-sizing
        // (same pattern as BridgedAssistantFooterV3).
        .overlay {
            Color.clear.frame(width: 0, height: 0)
                .contextMenu (menuItems: {
                    Button {
                        let text = message.blocks
                            .filter { if case .text = $0.kind { return true }; return false }
                            .map(\.content).joined(separator: "\n\n")
                        UIPasteboard.general.string = text
                    } label: {
                        Label(AppLocalized("Copy All"), systemImage: "doc.on.doc")
                    }
                    Button {
                        let text = message.blocks
                            .filter { if case .text = $0.kind { return true }; return false }
                            .map(\.content).joined(separator: "\n\n")
                        UIPasteboard.general.string = text
                    } label: {
                        Label(AppLocalized("Copy as Markdown"), systemImage: "text.quote")
                    }
                    if let onReadAloud = bridge.onReadAloud {
                        Button {
                            onReadAloud()
                        } label: {
                            Label(AppLocalized("Read from Start"), systemImage: "play.circle")
                        }
                        // Greyed out while streaming so it can't clash with the
                        // live streaming TTS of the same reply.
                        .disabled(bridge.isStreaming)
                    }
                    if let onCopyScreenshot = bridge.onCopyScreenshot {
                        Button {
                            onCopyScreenshot()
                        } label: {
                            Label(AppLocalized("Copy Screenshot"), systemImage: "camera.viewfinder")
                        }
                    }
                    if let onForceSync = bridge.onForceSync {
                        Divider()
                        Button {
                            onForceSync()
                        } label: {
                            Label(AppLocalized("Force Sync"), systemImage: "arrow.triangle.2.circlepath.icloud")
                        }
                    }
                    if let onCompact = bridge.onCompact {
                        Divider()
                        Button(role: .destructive) {
                            onCompact()
                        } label: {
                            Label(AppLocalized("Compact Above"), systemImage: "arrow.down.right.and.arrow.up.left")
                        }
                    }
                }) 
        }
    }

    private func toggleUsage() {
        guard message.usage != nil else { return }
        if bridge.showUsage {
            withAnimation(.easeInOut(duration: 0.15)) { bridge.usageContentVisible = false }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) {
                bridge.showUsage = false
                // The footer cell may have been omitted from the snapshot
                // (no content at build time). Notify the coordinator so it
                // re-snapshots and removes the now-empty footer.
                NotificationCenter.default.post(name: .messageListNeedsResnapshot, object: nil)
            }
        } else {
            bridge.showUsage = true
            // The footer cell may not exist yet — notify the coordinator to
            // re-snapshot and insert it.
            NotificationCenter.default.post(name: .messageListNeedsResnapshot, object: nil)
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) {
                withAnimation(.easeInOut(duration: 0.2)) { bridge.usageContentVisible = true }
            }
        }
    }
}

/// Small yellow marker shown only while the current model turn is retrying.
/// Keep it on the typing row so it does not create a second status line.
private struct RetryMarkerBadgeV3: View {
    var body: some View {
        Image(systemName: "arrow.triangle.2.circlepath")
            .font(.system(size: 11, weight: .bold))
            .foregroundStyle(Color.black.opacity(0.75))
            .padding(.horizontal, 7)
            .padding(.vertical, 2)
            .background(Color.yellow)
            .clipShape(Capsule())
            .accessibilityLabel(Text(AppLocalized("Retry details")))
    }
}

/// Footer: typing indicator, error, resume banner, token usage.
/// V3: No GeometryReader. Sheet moved to zero-size overlay to prevent
/// inflated self-sizing from sheet-capable view modifiers.
private struct BridgedAssistantFooterV3: View {
    @ObservedObject var message: ChatMessage
    @ObservedObject var bridge: CellStateBridgeV2
    @ObservedObject var errorCard: InlineErrorCardState
    var maxWidth: CGFloat

    // showUsage and usageContentVisible are on bridge, toggled by double-tap on block cells.

    /// [T-ios-typing-indicator-scope] Single source of truth on `ChatMessage`
    /// — see `shouldShowTypingIndicator` for the per-round semantics.
    private var showsTypingIndicator: Bool {
        bridge.isActiveMessage && message.shouldShowTypingIndicator
    }

    /// True when any of the footer's conditional sections will actually
    /// render. When false the footer should collapse to zero height so it
    /// doesn't insert a phantom 4pt gap between the last assistant block
    /// and the next user message.
    private var hasFooterContent: Bool {
        let showTyping = showsTypingIndicator
        let showError = message.error != nil
        let showResume = bridge.canResume && message.error == nil
        let showUsageRow = message.streamInterruptCount > 0 || bridge.showUsage
        return showTyping || showError || showResume || showUsageRow
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            // Typing indicator — "request out, nothing back yet", evaluated per
            // ROUND. See `ChatMessage.shouldShowTypingIndicator`.
            if showsTypingIndicator {
                HStack(spacing: 6) {
                    if bridge.retryMarkerVisible {
                        Button { bridge.openRetryDetails?() } label: {
                            RetryMarkerBadgeV3()
                                .contentShape(Rectangle().inset(by: -6))
                        }
                        .buttonStyle(.plain)
                        .accessibilityHint(Text(AppLocalized("Retry details")))
                    }
                    TypingIndicator()
                }
            }

            // Inline error
            if let error = message.error {
                inlineError(error)
            }

            // Resume banner
            if bridge.canResume && message.error == nil {
                resumeBanner
            }

            // Token usage
            if message.streamInterruptCount > 0 || bridge.showUsage {
                HStack(spacing: 6) {
                    if message.streamInterruptCount > 0 {
                        streamInterruptBadge(message.streamInterruptCount)
                    }
                    if bridge.showUsage, let usage = message.usage {
                        usageCapsule(usage)
                            .opacity(bridge.usageContentVisible ? 1 : 0)
                    }
                    Spacer()
                    // [T-usage-capsule-time] The completion clock sits at the
                    // far RIGHT of the row, on its own — not inside the usage
                    // capsule. It answers a different question ("when did this
                    // land") from the capsule's ("what did it cost"), and the
                    // capsule is a variable-width run of numbers, so a time
                    // tacked onto its end drifted horizontally from reply to
                    // reply. Anchored past the Spacer it lines up down the
                    // whole conversation and stays readable as a column.
                    //
                    // Gated on showUsage too, so it reveals and hides with the
                    // capsule rather than lingering on its own after a tap.
                    if bridge.showUsage, let completedAt = message.completedAt {
                        Text(Self.completedAtFormatter.string(from: completedAt))
                            .font(.system(size: 10, design: .monospaced))
                            .foregroundStyle(ChatColors.tertiaryText)
                            .opacity(bridge.usageContentVisible ? 1 : 0)
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .frame(maxWidth: maxWidth > 0 ? maxWidth : nil, alignment: .leading)
        .frame(maxWidth: .infinity)
        .padding(.horizontal, hasFooterContent ? 16 : 0)
        .padding(.vertical, hasFooterContent ? 2 : 0)
        .opacity(message.isCompactedHistory ? 0.5 : 1.0)
        .accessibilityIdentifier("assistantFooter")
        .onChange(of: message.error) { _ in reconcileErrorCard() }
        .onChange(of: bridge.autoRetryAttempt) { _ in reconcileErrorCard() }
        .onChange(of: bridge.isActiveMessage) { _ in reconcileErrorCard() }
        // Sheet + contextMenu on zero-size overlay so they don't inflate self-sizing.
        // Both .sheet and .contextMenu wrap the view in interaction containers that
        // report inflated heights to systemLayoutSizeFitting, causing height oscillation.
        .overlay {
            Color.clear.frame(width: 0, height: 0)
                .contextMenu (menuItems: {
                    Button {
                        let text = message.blocks
                            .filter { if case .text = $0.kind { return true }; return false }
                            .map(\.content).joined(separator: "\n\n")
                        UIPasteboard.general.string = text
                    } label: {
                        Label(AppLocalized("Copy All"), systemImage: "doc.on.doc")
                    }
                    Button {
                        let text = message.blocks
                            .filter { if case .text = $0.kind { return true }; return false }
                            .map(\.content).joined(separator: "\n\n")
                        UIPasteboard.general.string = text
                    } label: {
                        Label(AppLocalized("Copy as Markdown"), systemImage: "text.quote")
                    }
                    if let onReadAloud = bridge.onReadAloud {
                        Button {
                            onReadAloud()
                        } label: {
                            Label(AppLocalized("Read from Start"), systemImage: "play.circle")
                        }
                        // Greyed out while streaming so it can't clash with the
                        // live streaming TTS of the same reply.
                        .disabled(bridge.isStreaming)
                    }
                    if let onCopyScreenshot = bridge.onCopyScreenshot {
                        Button {
                            onCopyScreenshot()
                        } label: {
                            Label(AppLocalized("Copy Screenshot"), systemImage: "camera.viewfinder")
                        }
                    }
                    if let onForceSync = bridge.onForceSync {
                        Divider()
                        Button {
                            onForceSync()
                        } label: {
                            Label(AppLocalized("Force Sync"), systemImage: "arrow.triangle.2.circlepath.icloud")
                        }
                    }
                    if let onCompact = bridge.onCompact {
                        Divider()
                        Button(role: .destructive) {
                            onCompact()
                        } label: {
                            Label(AppLocalized("Compact Above"), systemImage: "arrow.down.right.and.arrow.up.left")
                        }
                    }
                }) 
        }
    }

    // MARK: - Footer sub-views

    private func reconcileErrorCard() {
        errorCard.reconcile(messageID: message.id, rawError: message.error,
                            retryAttempt: bridge.autoRetryAttempt, processing: bridge.isActiveMessage)
    }

    @ViewBuilder
    private func inlineError(_ error: String) -> some View {
        let expanded = errorCard.value.isExpanded(messageID: message.id, rawError: error)
        HStack(alignment: .center, spacing: 8) {
            HStack(spacing: 6) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(.caption).foregroundStyle(.red)
                Text(error).font(.caption).foregroundStyle(.red)
                    .lineLimit(expanded ? nil : 2)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .allowsHitTesting(false)
            Spacer()
            if bridge.autoRetryAttempt > 0 {
                Text(bridge.autoRetryIsNetwork && !bridge.autoRetryNetworkHint.isEmpty
                     ? bridge.autoRetryNetworkHint
                     : (bridge.autoRetryIsNetwork
                        ? AppLocalizedFormat("Network line failed — retrying in %llds (%lld/%lld). Switch Wi‑Fi/4G if it keeps failing", bridge.autoRetryCountdown, bridge.autoRetryAttempt, AIChatViewModel.retryDelays.count)
                        : AppLocalizedFormat("Retry in %llds (%lld/%lld)", bridge.autoRetryCountdown, bridge.autoRetryAttempt, AIChatViewModel.retryDelays.count)))
                    .font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                    .lineLimit(2)
                    .multilineTextAlignment(.trailing)
                    .padding(.horizontal, 12).padding(.vertical, 6)
                    .background(Color.secondary.opacity(0.12)).clipShape(Capsule())
            } else if let onRetry = bridge.onRetry {
                Button {
                    errorCard.collapse()
                    onRetry()
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "arrow.clockwise").font(.caption.weight(.semibold))
                        Text(AppLocalized("Retry")).font(.caption.weight(.semibold))
                    }
                    .foregroundStyle(ChatColors.primaryText)
                    .padding(.horizontal, 12).padding(.vertical, 6)
                    .background(ChatColors.primaryText.opacity(0.15)).clipShape(Capsule())
                }
            }
        }
        .modifier(InlineErrorCardSurface(copyText: error) {
            reconcileErrorCard()
            errorCard.toggle(messageID: message.id, rawError: error)
        })
    }

    private var resumeBanner: some View {
        HStack(alignment: .center, spacing: 8) {
            HStack(spacing: 6) {
                Image(systemName: "pause.circle.fill").font(.caption).foregroundStyle(.orange)
                Text(AppLocalized("Interrupted — tap Resume to continue")).font(.caption).foregroundStyle(.secondary)
            }
            Spacer()
            if let onResume = bridge.onResume {
                Button(action: onResume) {
                    HStack(spacing: 4) {
                        Image(systemName: "play.fill").font(.caption.weight(.semibold))
                        Text(AppLocalized("Resume")).font(.caption.weight(.semibold))
                    }
                    .foregroundStyle(.white)
                    .padding(.horizontal, 12).padding(.vertical, 6)
                    .background(Color.orange).clipShape(Capsule())
                }
            }
        }
        .padding(10).frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.orange.opacity(0.08)).clipShape(RoundedRectangle(cornerRadius: 10))
    }

    /// [T-usage-capsule-time] 24-hour HH:mm, locale-pinned.
    ///
    /// `en_US_POSIX` is not cosmetic: a bare `dateFormat = "HH:mm"` is still
    /// resolved against the device locale, and a region on a 12-hour clock
    /// renders it as 12-hour. Static so the DateFormatter alloc is not paid
    /// per message per render pass. Mirrors ChatMessageRow's formatter.
    private static let completedAtFormatter: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "HH:mm"
        return f
    }()

    @ViewBuilder
    private func usageCapsule(_ usage: TokenUsage) -> some View {
        HStack(spacing: 4) {
            Image(systemName: "speedometer").font(.system(size: 9))
            Text(usageSummary(usage)).font(.system(size: 10, design: .monospaced))
        }
        .foregroundStyle(ChatColors.tertiaryText)
        .padding(.horizontal, 8).padding(.vertical, 3)
        .background(ChatColors.userBubble.opacity(0.6)).clipShape(Capsule())
        .transition(.opacity.combined(with: .scale(scale: 0.8)))
    }

    @ViewBuilder
    private func streamInterruptBadge(_ count: Int) -> some View {
        HStack(spacing: 3) {
            Image(systemName: "arrow.clockwise").font(.system(size: 9, weight: .semibold))
            Text("\(count)").font(.system(size: 10, design: .monospaced))
        }
        .foregroundStyle(Color.orange.opacity(0.8))
        .padding(.horizontal, 7).padding(.vertical, 3)
        .background(Color.orange.opacity(0.12)).clipShape(Capsule())
    }

    private func usageSummary(_ u: TokenUsage) -> String {
        var parts: [String] = []
        if u.latestContextTokens > 0 { parts.append("ctx:\(fmtTok(u.latestContextTokens))") }
        parts.append("in:\(fmtTok(u.inputTokens))")
        parts.append("out:\(fmtTok(u.outputTokens))")
        if u.cacheReadTokens > 0 { parts.append("cache:\(fmtTok(u.cacheReadTokens))") }
        if u.cacheCreationTokens > 0 { parts.append("+cache:\(fmtTok(u.cacheCreationTokens))") }
        return parts.joined(separator: " ")
    }
    private func fmtTok(_ c: Int) -> String {
        c >= 1000 ? (c >= 10000 ? "\(c/1000)k" : String(format: "%.1fk", Double(c)/1000)) : "\(c)"
    }
}

/// Wraps the existing ChatMessageRow for user / compactDivider / systemInfo messages.
/// V3: No GeometryReader.
private struct BridgedWholeMessageV3: View {
    @ObservedObject var message: ChatMessage
    @ObservedObject var bridge: CellStateBridgeV2
    var maxWidth: CGFloat

    var body: some View {
        ChatMessageRow(
            message: message,
            isActiveMessage: false,
            commandStartTime: nil,
            onStop: nil,
            onRetry: bridge.onRetry,
            onEdit: bridge.onEdit,
            onDeleteFrom: bridge.onDeleteFrom,
            onWithdraw: bridge.onWithdraw,
            autoRetryAttempt: 0,
            autoRetryCountdown: 0,
            canResume: false,
            onResume: nil,
            onCompact: bridge.onCompact,
            onCopyScreenshot: bridge.onCopyScreenshot,
            onShowCompactSummary: bridge.onShowCompactSummary,
            browserPool: nil,
            toolSnapshots: []
        )
        // [T-ios-wholemessage-leading] `alignment: .leading`, like every other
        // bridged wrapper (header :291, block :344, footer :517). Without it the
        // frame defaults to `.center`, and in regular size class — where maxWidth
        // caps at 900 — the row's own 16pt horizontal padding is applied INSIDE
        // the cap, so the content measures 868 and gets centred in the 900 column.
        // That left the agent-callback card visibly narrower and inset by an extra
        // 16pt per side compared with the delegate-tool card next to it, which is
        // padded outside its cap. User bubbles keep their trailing look from the
        // `HStack { Spacer(minLength: 60) … }` inside `userRow`, so leading here
        // only removes the stray centring.
        .frame(maxWidth: maxWidth > 0 ? maxWidth : nil, alignment: .leading)
        .frame(maxWidth: .infinity)
        // [T-agent-callback-card-width] The callback card's inset is applied
        // HERE, after the cap, so the card fills the same 900pt column the
        // delegate-tool card beside it gets (that cell pads after its cap at
        // :346). Padding inside the cap made it 868 — the leftover half of the
        // problem [T-ios-wholemessage-leading] described but only half fixed:
        // that change removed the stray centring, not the lost 32pt.
        //
        // Scoped to the callback: `userRow` keeps its own padding, because its
        // trailing bubble look comes from `HStack { Spacer(minLength: 60) … }`
        // measured against the padded width, and the height precalc
        // (`measureUserBubbleHeight`, :3756) documents that same geometry.
        .padding(.horizontal, message.agentCallback != nil ? AgentCallbackCellView.horizontalInset : 0)
        .accessibilityIdentifier(message.role == .user ? "userMessage" : "wholeMessage")
    }
}

// MARK: - Per-type Cell Subclasses (enable correct reuse)


// MARK: - Height cache [T-ios-listsessions-perf]

/// Cache key for a measured text-block height.
///
/// Built from the MARKDOWN SOURCE (`block.content`), not the rendered
/// `NSAttributedString.string`. That distinction is load-bearing: the rendered
/// plain text has the markup stripped, so `**bold**` and `bold` produce the
/// same string of the same length while carrying different attribute runs and
/// therefore measuring to different heights at the same width. Keying on the
/// rendered string would hand back a height for the wrong content, which is
/// exactly the stale-height-gap failure this file has been burned by before
/// (see [ios_stale_height_gap_family], [ios_render_collapse_cell_undersized]).
/// The attributed string is a deterministic function of the source plus the
/// font size, so the source is both the safer key and the cheaper one.
///
/// `width` and `fontSize` are part of the key rather than reasons to clear:
/// the LRU deliberately survives session change, so it also survives rotation
/// and a Dynamic Type change, and both must MISS rather than serve a stale
/// height. Font size in particular is not optional — the identity-keyed cache
/// was only ever safe across a font change because `reconfigureAllCells()`
/// wiped it.
///
/// Length is kept alongside the hash for the same reason
/// `userBubbleHeightCache`'s key does: it makes an accidental hash collision
/// between two different bodies vanishingly unlikely without storing the text.
/// [T-115-chat-search] Jump-to-message request consumed by the message list.
/// `nonce` must differ on every tap so re-jumping to the SAME message still
/// fires after the search sheet dismisses.
struct MessageSearchJump: Equatable {
    let messageId: UUID
    let nonce: Int
    let sessionId: String
    let match: ChatSearchMatch
    let query: String
    let fraction: CGFloat

    var item: MessageListItem {
        if let block = match.key.blockId { return .assistantBlock(messageId, block) }
        return match.key.field == .footerError ? .assistantFooter(messageId) : .wholeMessage(messageId)
    }
}

extension UIView {
    var owningChatSearchLink: ChatSearchLink? {
        var parent = superview
        while let view = parent {
            if let cell = view as? AssistantBlockCellV3 { return cell.searchLink }
            parent = view.superview
        }
        return nil
    }
}

struct HeightCacheKey: Hashable {
    let contentLength: Int
    let contentHash: Int
    let width: Int
    let fontSize: Int

    init(content: String, width: CGFloat, fontSize: CGFloat) {
        self.contentLength = content.count
        self.contentHash = content.hashValue
        // 0.01 pt precision, NOT Int truncation. A wrap decision can turn on
        // a fraction of a point (@3x widths are thirds; the font-scale steps
        // land on .49/.51), and two widths that merely round to the same
        // integer must MISS rather than share a height. A distinct key only
        // costs one re-measure; a shared key can seed a wrong height, which is
        // the stale-height-gap failure again.
        self.width = Int((width * 100).rounded())
        self.fontSize = Int((fontSize * 100).rounded())
    }
}

/// Small insertion-ordered LRU for measured heights.
///
/// Capacity-bounded because it outlives session change: without a cap a
/// long-running app accumulates an entry per distinct (block, width, font)
/// ever measured. 300 entries covers several screens of several sessions,
/// which is the reuse window that matters (reopening a session you were just
/// in), while staying far too small to matter for memory — each entry is two
/// Ints, a Double and a key.
struct HeightLRU {
    private var storage: [HeightCacheKey: CGFloat] = [:]
    /// Keys oldest-first. Only touched on insert and eviction, not on read:
    /// making reads reorder would turn every cache hit into an O(n) array
    /// removal on the main thread, which is the opposite of the point.
    /// Insertion order is therefore the eviction order — a bounded FIFO. For
    /// this access pattern (a snapshot pass sweeping a page of blocks) that is
    /// equivalent to true LRU and costs nothing.
    private var order: [HeightCacheKey] = []
    private let capacity: Int

    init(capacity: Int) {
        self.capacity = max(1, capacity)
        storage.reserveCapacity(self.capacity)
        order.reserveCapacity(self.capacity)
    }

    var count: Int { storage.count }

    subscript(key: HeightCacheKey) -> CGFloat? {
        get { storage[key] }
        set {
            guard let newValue else {
                if storage.removeValue(forKey: key) != nil {
                    order.removeAll { $0 == key }
                }
                return
            }
            if storage.updateValue(newValue, forKey: key) == nil {
                order.append(key)
                // Evict oldest until back under the cap.
                while order.count > capacity {
                    let oldest = order.removeFirst()
                    storage.removeValue(forKey: oldest)
                }
            }
        }
    }

    mutating func removeAll() {
        storage.removeAll(keepingCapacity: true)
        order.removeAll(keepingCapacity: true)
    }
}

private final class WholeMessageCellV3: SelfSizingCell {
    override func prepareForReuse() {
        contentView.viewWithTag(0x5EAC)?.removeFromSuperview()
        super.prepareForReuse()
    }
}
private final class AssistantHeaderCellV3: SelfSizingCell {}
private final class AssistantBlockCellV3: SelfSizingCell {
    weak var searchLink: ChatSearchLink?
    override func prepareForReuse() {
        contentView.viewWithTag(0x5EAC)?.removeFromSuperview()
        super.prepareForReuse()
    }
}
private final class AssistantFooterCellV3: SelfSizingCell {
    override func prepareForReuse() {
        contentView.viewWithTag(0x5EAC)?.removeFromSuperview()
        super.prepareForReuse()
    }
}
/// [T-115-collapse-tools] Cell for a folded "Ran N tools" summary row.
private final class ToolCallGroupCellV3: SelfSizingCell {}

// MARK: - V3 Coordinator

extension CollectionViewMessageListV3 {

    /// Scroll mode: the only two states V3 needs.
    enum ScrollMode {
        /// Content growth pins offset to bottom. Self-sizing accepted normally.
        case autoScrolling
        /// User is reading above the bottom. Layout changes preserve offset.
        case userBrowsing
    }

    final class Coordinator: NSObject, UICollectionViewDelegate, UIScrollViewDelegate, UICollectionViewDataSourcePrefetching {
        // Callbacks
        var onRetryMessage: ((UUID) -> Void)?
        var onOpenSoulSettings: (() -> Void)?
        var onRetryLast: (() -> Void)?
        var onEdit: ((UUID) -> Void)?
        var onDeleteFrom: ((UUID) -> Void)?
        var onWithdraw: ((UUID) -> Void)?
        var onResume: (() -> Void)?
        var onStop: (() -> Void)?
        var onCompact: ((UUID) -> Void)?
        var onRevertCompact: (() -> Void)?
        var onForceSync: (() -> Void)?
        var onScreenshotImage: ((UIImage) -> Void)?
        var maxContentWidth: CGFloat = 0
        var lastInputFocused: Bool = false

        #if DEBUG
        deinit {
            // [DecelDisplayLink] CADisplayLink retains its target — must
            // invalidate on Coordinator teardown to break the cycle.
            decelDisplayLink?.invalidate()
        }
        #endif

        // === Scroll mode (replaces V2's 6+ mechanisms) ===
        /// [T-sheet-inset-hold] true 时忽略底部内边距变化（面板打开期间）。
        var insetHold = false
        /// [T-settle-no-jump] 松手后待校正的高度，等下次交互再处理。
        var pendingSettleFlush = false
        /// [T-scroll-resume-no-touch] 兜底：没人再碰屏幕时，兜底定时器自己把这次
        /// 欠下的重排补掉，避免"滚动一次之后永远欠着"（表现为内容不更新、
        /// 收起的思考卡留一块空白）。
        private var settleFallbackWork: DispatchWorkItem?

        var scrollMode: ScrollMode = .autoScrolling {
            didSet {
                // [T-fold-consecutive-tools] Back at the bottom: fold the runs
                // that were held back while the user was reading above them.
                if scrollMode == .autoScrolling, oldValue != .autoScrolling, toolFoldDeferred {
                    DispatchQueue.main.async { [weak self] in
                        self?.resnapshotIfToolFoldsChanged(caller: "toolFold-backToBottom")
                    }
                }
                // Mirror to the layout so its invalidationContext can glue the
                // streaming cell's bottom to the viewport while pinned (smooth
                // grow) and skip that adjustment while the user browses.
                // [T-ios-stream-natural-transitions]
                viewController?.messageListLayout?.isAutoScrollPinning = (scrollMode == .autoScrolling)
                // [T-ios-wheel-scroll-pin-fight] Re-seed the indirect-scroll
                // baseline whenever the mode changes. Entering `.autoScrolling`
                // is always followed by a jump to the bottom (button, first
                // load, new turn), and that jump's first `scrollViewDidScroll`
                // would otherwise be compared against a stale offset from
                // wherever the user had browsed to — a large apparent upward
                // move that would immediately bounce the mode back out.
                // Seeding at the single choke point covers every jump site.
                if let cv = viewController?.collectionView {
                    lastDidScrollOffsetY = cv.contentOffset.y
                }
            }
        }
        /// True during settleAfterInteraction flush — suppresses contentSize KVO offset changes.
        private var isFlushing = false
        /// True while an animated setContentOffset is in flight. KVO grow events must not
        /// directly mutate contentOffset during this window — UIKit animation interpolation
        /// can produce a corrupted final offset. Instead, defer via scheduleCoalescedScroll().
        private var isAnimatingScrollToBottom = false

        // === O(1) Lookup Indices ===
        private var messageIndex: [UUID: Int] = [:]
        private var itemToIndex: [MessageListItem: Int] = [:]

        // === Snapshot State ===
        private var previousSnapshotIds: [MessageListItem] = []

        /// [T-ios-first-block-footer-gap] Per-message block count as of the last
        /// applied snapshot, used to detect the 0 -> >=1 edge that collapses the
        /// footer. Tracked in the DATA layer on purpose: the first attempt hung
        /// this off `blockContentFilledSignal`, which only fires for TEXT blocks
        /// going empty -> non-empty. A tool block is created already populated
        /// and never takes that path, so the footer was not invalidated until
        /// some later text block happened to stream — long after the gap was on
        /// screen. Counting blocks covers every kind (tool, thinking, text).
        private var lastBlockCountByMessage: [UUID: Int] = [:]

        /// [T-ios-first-block-footer-gap] Footer shape as of the previous
        /// `updateBridge` call, per message. Needed because the shape now
        /// includes fields read from `ChatMessage`, which this function does not
        /// mutate — the transition to detect happens between calls, not within
        /// one. Pruned alongside `cellBridges`.
        private var lastFooterShapeByMessage: [UUID: FooterHeightShape] = [:]
        private var snapshotMessages: [ChatMessage] = []

        /// The runs folded in the last applied snapshot, per message.
        var toolFoldRunsByMessage: [UUID: [ToolFoldRun]] = [:]
        /// Same runs, by first block id — what a `.toolGroup` item carries.
        var toolFoldRunByFirstBlock: [UUID: ToolFoldRun] = [:]
        /// Keys of the runs the user opened. In memory only: reopening the
        /// session shows every run folded again.
        var expandedToolGroups: Set<String> = []
        /// Keys of runs that have been shown folded at least once. Once a run
        /// is folded it stays folded; only a run's FIRST fold may be held back.
        var presentedToolGroupKeys: Set<String> = []
        /// [T-fold-tool-notes] `.toolGroup` rows whose run changed in the latest
        /// plan while keeping their identity; reconfigured on the next apply.
        var changedToolGroupItems: [MessageListItem] = []
        /// True when the last plan held back a run (see `planToolFolds`), so
        /// the next return to the bottom / end of the turn re-plans.
        var toolFoldDeferred = false
        /// The session the two sets above belong to.
        var toolFoldSessionId: String?
        var toolGroupToggleSub: AnyCancellable?

        // === Tool call folding [T-fold-consecutive-tools] ===
        /// One folded run of tool calls in the current snapshot.
        struct ToolFoldRun: Equatable {
            let messageId: UUID
            /// Expanded-state key: the first member's provider `toolUseId`,
            /// which survives a session reload (block ids are regenerated on
            /// every load); the block id when there is none.
            let key: String
            let firstBlockId: UUID
            let memberIds: [UUID]
            let group: ToolFoldPlanner.Group
            /// [T-fold-tool-duration] Summed execution time of the folded
            /// tool calls; nil when none of them recorded one.
            let duration: TimeInterval?
        }
        // MARK: - Tool call folding [T-fold-consecutive-tools]

        /// The runs of tool calls to fold in `messages` right now (see
        /// `ToolFoldPlanner` for the rule). Empty while the setting is off.
        ///
        /// [T-fold-at-request-end] WHEN: the message the agent loop is writing
        /// into (`vm.toolFoldRunningMessageId`) is planned only up to its fold
        /// horizon — the last block of the latest request that ended with a
        /// reply of at least 2 lines (`vm.toolFoldSeparators`). So nothing
        /// folds while a reply streams or a tool runs, and a run already folded
        /// cannot grow mid-task (blocks past the horizon are not planned). Every
        /// other message — a finished task, history — is planned whole, without
        /// the line rule.
        ///
        /// Folding swaps several rows for one. At the bottom that reads as the
        /// capsules above the reply closing up. While the user is scrolled up
        /// reading, though, removing rows would shift what they are looking
        /// at, so a run that has never been folded is held back (`deferred`)
        /// when it belongs to the running message OR its blocks are on the
        /// list right now as separate rows; it folds on the next plan after
        /// they return to the bottom. [T-fold-browse-hold] The second half
        /// covers the end of a task: every run of the finished message folds
        /// then, and one above the viewport used to pull the reply the user
        /// was reading up by its height (the list does not compensate rows
        /// removed above the viewport). A session just opened has never shown
        /// those rows (fresh block ids), so it still folds at once.
        func planToolFolds(messages: [ChatMessage])
            -> (runs: [UUID: [ToolFoldRun]], deferred: Bool) {
            guard ToolFoldPlanner.isEnabled, let vm else { return ([:], false) }
            let browsing = scrollMode == .userBrowsing
            let runningId = vm.toolFoldRunningMessageId
            var runsByMessage: [UUID: [ToolFoldRun]] = [:]
            var deferred = false
            // [T-fold-browse-hold] The rows on the list before this plan, built
            // only when a not-yet-folded run is met while browsing (never on
            // the common paths: not browsing, or every run already folded).
            var shownRows: Set<MessageListItem>?
            // [FIX-261030-11 F4] Fold keys are numbered across the conversation.
            var keyOccurrences: [String: Int] = [:]
            func isShownUnfolded(_ messageId: UUID, _ blockId: UUID) -> Bool {
                if shownRows == nil { shownRows = Set(previousSnapshotIds) }
                return shownRows?.contains(.assistantBlock(messageId, blockId)) ?? false
            }
            for message in messages where message.role == .assistant {
                let isRunning = message.id == runningId
                let horizon = ToolFoldPlanner.foldHorizon(for: message, runningMessageId: runningId,
                                                          separators: vm.toolFoldSeparators,
                                                          resumedFloor: vm.toolFoldResumedFloor)
                guard horizon > 0 else { continue }
                // [T-share-fold-tools] The same runs the share export folds.
                // [FEAT-261105-06] A message other than the running one has
                // finished its turn: every run of finished tools folds.
                // The display-only continuation notice is a barrier, not a tool.
                let displayed = message.displayBlocks
                let prefixEnd = horizon + (message.turnContinuationBlock != nil && message.turnContinuationAfterBlockCount < horizon ? 1 : 0)
                let folded = ToolFoldPlanner.foldedRuns(in: Array(displayed.prefix(prefixEnd)),
                                                        turnEnded: !isRunning,
                                                        occurrences: &keyOccurrences)
                guard !folded.isEmpty else { continue }
                var runs: [ToolFoldRun] = []
                for run in folded {
                    if ToolFoldPlanner.holdsBack(browsing: browsing,
                                                 alreadyFolded: presentedToolGroupKeys.contains(run.key),
                                                 inRunningMessage: isRunning,
                                                 shownAsRows: { isShownUnfolded(message.id, run.firstBlockId) }) {
                        deferred = true
                        continue
                    }
                    runs.append(ToolFoldRun(messageId: message.id, key: run.key, firstBlockId: run.firstBlockId,
                                            memberIds: run.memberIds, group: run.group,
                                            duration: run.duration))
                }
                if !runs.isEmpty { runsByMessage[message.id] = runs }
            }
            return (runsByMessage, deferred)
        }

        func resnapshotIfToolFoldsChanged(caller: String) {
            guard let vm, !vm.isLoadingSession else { return }
            let messages = vm.messages.filter { !$0.isInternalBridge }
            let planned = planToolFolds(messages: messages)
            guard planned.runs != toolFoldRunsByMessage else {
                toolFoldDeferred = planned.deferred
                return
            }
            if vm.streamingUIUpdatesSuspended {
                hasPendingSnapshot = true
                return
            }
            AppLogger(category: "ToolFold").info("[ToolFold] re-plan caller=\(caller) runs=\(toolFoldRunByFirstBlock.count)→\(planned.runs.values.reduce(0) { $0 + $1.count })")
            applySnapshot(messages: vm.messages, caller: caller)
        }

        /// Open or close one folded run, keeping its row where it is on screen.
        ///
        /// Two changes happen at once. The run's blocks enter or leave the list
        /// (a structural apply), and the row itself re-renders — chevron, and a
        /// different content key — so it goes through the same full
        /// invalidation as a thinking block toggle ([T-thinking-collapse-blank]):
        /// clear the cell's own height cache, invalidate the layout's, then
        /// reconfigure, apply, and invalidate the layout.
        func toggleToolGroup(firstBlockId: UUID) {
            let log = AppLogger(category: "ToolFold")
            guard let vm, let run = toolFoldRunByFirstBlock[firstBlockId],
                  let cv = viewController?.collectionView,
                  let layout = viewController?.messageListLayout,
                  let ds = dataSource else {
                log.warning("[ToolFold] toggle MISS group=\(firstBlockId.uuidString.prefix(8))")
                return
            }
            let item = MessageListItem.toolCallGroup(run.messageId, firstBlockId)
            guard let oldIdx = ds.snapshot().indexOfItem(item) else {
                log.warning("[ToolFold] toggle MISS group=\(firstBlockId.uuidString.prefix(8)) not in snapshot")
                return
            }
            // Where the row sits in the viewport now, to put it back there.
            let oldIp = IndexPath(item: oldIdx, section: 0)
            let anchorY = (cv.layoutAttributesForItem(at: oldIp)?.frame.minY ?? cv.contentOffset.y) - cv.contentOffset.y

            let expanding = !expandedToolGroups.contains(run.key)
            if expanding {
                expandedToolGroups.insert(run.key)
            } else {
                expandedToolGroups.remove(run.key)
            }
            // Without this, a list pinned to the bottom keeps the bottom in
            // place and the newly opened calls push the row up and out of
            // sight — the tap would look like it did nothing.
            scrollMode = .userBrowsing

            applySnapshot(messages: vm.messages, caller: "toolGroupToggle")

            guard let idx = ds.snapshot().indexOfItem(item) else { return }
            let ip = IndexPath(item: idx, section: 0)
            (cv.cellForItem(at: ip) as? SelfSizingCell)?.clearCachedHeight()
            layout.invalidateHeight(at: idx)
            var snap = ds.snapshot()
            snap.reconfigureItems([item])
            ds.apply(snap, animatingDifferences: false)
            layout.invalidateLayout()
            cv.layoutIfNeeded()

            if let newMinY = cv.layoutAttributesForItem(at: ip)?.frame.minY {
                let minOff = -cv.adjustedContentInset.top
                let maxOff = max(minOff, cv.contentSize.height - cv.bounds.height + cv.adjustedContentInset.bottom)
                let target = min(max(newMinY - anchorY, minOff), maxOff)
                if abs(target - cv.contentOffset.y) > 0.5 {
                    cv.setContentOffset(CGPoint(x: cv.contentOffset.x, y: target), animated: false)
                }
            }
            if isNearBottom() { scrollMode = .autoScrolling }
            log.info("[ToolFold] toggle group=\(firstBlockId.uuidString.prefix(8)) expanded=\(expanding) members=\(run.memberIds.count) idx=\(oldIdx)→\(idx) anchorY=\(String(format: "%.1f", anchorY))")
        }

        // === Bridges ===
        private var cellBridges: [UUID: CellStateBridgeV2] = [:]
        // One bounded local state per message, separate from the shared V2 bridge.
        // Removed messages and VM replacement release raw error identities.
        private var errorCardStates: [UUID: InlineErrorCardState] = [:]
        private var pendingErrorCardHeights = Set<UUID>()
        private var errorCardHeightScheduled = false

        private func errorCardState(for message: ChatMessage, bridge: CellStateBridgeV2) -> InlineErrorCardState {
            if let state = errorCardStates[message.id] { return state }
            let state = InlineErrorCardState()
            state.reconcile(messageID: message.id, rawError: message.error,
                            retryAttempt: bridge.autoRetryAttempt, processing: bridge.isActiveMessage)
            errorCardStates[message.id] = state
            state.onHeightChange = { [weak self] in self?.scheduleErrorCardHeight(message.id) }
            return state
        }

        private func scheduleErrorCardHeight(_ messageID: UUID) {
            pendingErrorCardHeights.insert(messageID)
            guard !errorCardHeightScheduled else { return }
            errorCardHeightScheduled = true
            // Read the new shape AFTER @Published and SwiftUI's render pass.
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.errorCardHeightScheduled = false
                self.flushErrorCardHeights()
            }
        }

        private func flushErrorCardHeights() {
            guard vm?.isLoadingSession == false,
                  let cv = viewController?.collectionView, !cv.isTracking,
                  !cv.isDragging, !cv.isDecelerating,
                  let layout = viewController?.messageListLayout, !layout.deferSelfSizing,
                  let ds = dataSource else { return }
            for mid in pendingErrorCardHeights {
                guard let state = errorCardStates[mid],
                      let ip = ds.indexPath(for: .assistantFooter(mid)) else { continue }
                var hasHost = false
                if let cell = cv.cellForItem(at: ip) as? SelfSizingCell {
                    forEachIOS15Host(in: cell.contentView) { host in
                        hasHost = true
                        host.noteIOS15HostingContentShape(AnyHashable(state.revision))
                        host.consumeIOS15PendingStableShrink()
                    }
                }
                // The existing iOS15 host waits for CURRENT natural geometry,
                // then clears cell + layout + memo together through its owner.
                // Native hosts need the same targeted two-layer invalidation.
                if !hasHost {
                    performHostingHeightChange(preserveVisibleAnchor: true, animated: true) {
                        (cv.cellForItem(at: ip) as? SelfSizingCell)?.clearCachedHeight()
                        layout.invalidateHeight(at: ip.item, discardPrecalc: true)
                        layout.invalidateLayout()
                    }
                }
            }
            pendingErrorCardHeights.removeAll()
        }

        // === Height Measurement Cache ===
        /// [T-ios-listsessions-perf] Caches measureAttributedStringHeight
        /// results by CONTENT, in an LRU that survives session change.
        ///
        /// This used to be `[ObjectIdentifier: CGFloat]` keyed on the identity
        /// of the NSAttributedString. That made every re-render a guaranteed
        /// miss even when the text was byte-identical — a streaming block
        /// finalizing, a re-parse after compaction and a session reload all
        /// mint a new attributed string object — and the cache was cleared
        /// outright on session change. The result was the 0.42-0.73 s
        /// main-thread hangs the CPU Profiler trace recorded on applySnapshot
        /// (4 of them), where a page of long assistant blocks was measured
        /// from cold through the near-O(n^2) `sizeThatFits` path.
        ///
        /// Keyed and bounded per `HeightCacheKey` / `HeightLRU` below.
        private var attrStringHeightCache = HeightLRU(capacity: 300)

        /// [T-ios-listsessions-perf] Per-applySnapshot instrumentation for the
        /// height cache. Counted in every build (the arithmetic is three
        /// increments) but only LOGGED in DEBUG — the on-device pass reads
        /// these numbers to confirm or refute the hit-rate assumption that
        /// motivated the content-keyed cache.
        private var heightCacheHits = 0
        private var heightCacheMisses = 0
        private var heightMeasureSeconds: CFAbsoluteTime = 0
        private let heightCacheLogger = AppLogger(category: "HeightCache")
        /// [T-ios-user-msg-estimate-tail-jitter] Caches accurate user-bubble
        /// heights keyed by "content|width|fontsize" (user text has no
        /// cachedAttributedString identity to key on).
        ///
        /// Still cleared on session change / font change, unlike
        /// attrStringHeightCache: this one is a plain unbounded dictionary, so
        /// clearing is what bounds it. [T-ios-listsessions-perf] gave the
        /// assistant-side cache an LRU and a font-aware key so it could stop
        /// being cleared; the same could be done here if user bubbles ever show
        /// up in a profile, but they measure with a cheap UILabel rather than
        /// the near-O(n^2) sizeThatFits path, so there is no evidence it matters.
        private var userBubbleHeightCache: [String: CGFloat] = [:]

        /// [T-ios-earlier-stream-seed-freeze] Memo for
        /// `liveAssistantIds(in:isProcessing:)`. `configureCell` runs per cell
        /// and the underlying rule walks every message's blocks, so without
        /// this the seed path would go O(cells x messages x blocks) on exactly
        /// the busiest frames (mid-stream, many visible cells). Keyed by the
        /// cheap (identity of last message, message count, isProcessing) tuple
        /// — every transition that can change the answer moves at least one of
        /// them, because a message becoming/ceasing to be live is always
        /// accompanied by `isProcessing` flipping or the block set changing
        /// within the same streaming generation, which `streamGeneration`
        /// tracks.
        private var liveIdsMemo: (key: String, ids: Set<UUID>)?

        /// Ids of assistant messages whose content can still grow. Thin
        /// memoizing wrapper over the shared static rule.
        private func liveAssistantIds(in messages: [ChatMessage], isProcessing: Bool) -> Set<UUID> {
            guard isProcessing else { return [] }
            let key = "\(messages.last?.id.uuidString ?? "-")|\(messages.count)|\(streamGeneration)"
            if let memo = liveIdsMemo, memo.key == key { return memo.ids }
            let ids = Self.liveAssistantMessageIds(messages: messages, isProcessing: isProcessing)
            liveIdsMemo = (key, ids)
            return ids
        }

        /// Bumped whenever block content/status changes in a way that can flip
        /// which messages are live, so `liveIdsMemo` recomputes.
        private var streamGeneration: Int = 0

        // === Thinking Block Toggle ===
        private var thinkingToggleSub: AnyCancellable?

        // === Attachment mount invalidation ===
        // [T-ios-user-attach-mount-invalidate] Drain mounts attachments onto an
        // already-inserted user message; see .minisUserAttachmentsMounted.
        private var attachMountSub: AnyCancellable?

        // === Async attachment size invalidate ===
        // [T-attachment-size-invalidate 2026-05-21] Image / video / thumbnail
        // async loads cause cell SwiftUI body to grow from placeholder to fit
        // size, but SelfSizingCell's broad-width cache short-circuits
        // preferredLayoutAttributesFitting so the cell never re-measures —
        // bottom of content gets clipped until the chat is re-entered.
        private var attachmentSizeChangedSub: AnyCancellable?
        /// [T-ios-image-squish-probe §2] Same-runloop-tick coalescing for
        /// `.minisAttachmentSizeChanged` bursts (a six-image message fires up
        /// to 12: header probe + decode completion per image). The handler is
        /// a full-list invalidate + reconfigure, so one pass per tick is the
        /// budget.
        private var attachmentSizeRefreshScheduled = false
        private var pendingAttachmentSizeUrls: [String] = []

        /// The actual `.minisAttachmentSizeChanged` work, run at most once per
        /// runloop tick with every URL that arrived in that tick.
        private func handleAttachmentSizeChanged(coalescedUrls: [String]) {
            let alog = AppLogger(category: "AttachmentSize")
            guard let cv = self.viewController?.collectionView,
                  let layout = cv.collectionViewLayout as? MessageListLayout else {
                alog.warning("[AttachmentSize] infra missing")
                return
            }
            let visibleIPs = cv.indexPathsForVisibleItems.sorted()
            var cleared = 0
            for ip in visibleIPs {
                if let cell = cv.cellForItem(at: ip) as? SelfSizingCell {
                    let before = cell.frame.size.height
                    cell.clearCachedHeight()
                    layout.invalidateHeight(at: ip.item)
                    cleared += 1
                    alog.info("[AttachmentSize] clear idx=\(ip.item) frameH=\(String(format: "%.1f", before))")
                }
            }
            // [T-attachment-cell-offscreen 2026-05-24]
            // A markdown-inline video/image whose initial estimate
            // was too small (e.g. text-only block estimator
            // returning ~50pt) is pushed off-screen by the cold
            // scroll-to-bottom — the visible-cells-only invalidate
            // above then misses it, and the cell stays at the
            // 200pt placeholder until an unrelated reconfigure
            // runs many seconds later. Always invalidate the
            // layout's height cache for ALL items so the next
            // measurement pass picks up the new attachmentBounds.
            let totalItems = self.dataSource?.snapshot().itemIdentifiers.count ?? 0
            for idx in 0..<totalItems {
                layout.invalidateHeight(at: idx)
            }
            if let snapshot = self.dataSource?.snapshot() {
                // Reconfigure every item — cheap (no diff), forces
                // every cell that gets re-displayed to re-measure.
                // We still see a visible reflow only on cells in
                // viewport; off-screen cells just get a corrected
                // cached height for next display.
                var snap = snapshot
                snap.reconfigureItems(snapshot.itemIdentifiers)
                self.dataSource?.apply(snap, animatingDifferences: false)
            }
            // [T-attachment-defer-invalidate 2026-05-24]
            // Defer invalidateLayout to the next runloop. reconfigureItems
            // schedules a SwiftUI hosting-config update on the next
            // runloop tick; calling invalidateLayout synchronously
            // makes UIKit re-query PLAF while the cell's
            // UIHostingConfiguration still wraps the STALE
            // attributedString (with the 200pt video placeholder),
            // so systemLayoutSizeFitting returns the old 375pt
            // height, caches it as lastComputedHeight, and locks
            // the cell at the wrong size until something else
            // triggers another reconfigure (10+ seconds later
            // when the user navigates back). Letting the runloop
            // turn first ensures the new attributedString is
            // mounted in the hosting view before we re-measure.
            DispatchQueue.main.async {
                // Clear cell-side caches AGAIN after the
                // reconfigure has propagated, then ask UIKit to
                // re-measure.
                for ip in cv.indexPathsForVisibleItems {
                    (cv.cellForItem(at: ip) as? SelfSizingCell)?.clearCachedHeight()
                }
                layout.invalidateLayout()
                // While we're still in the session-load clamp
                // window, re-pin to bottom — the corrected
                // heights shift the content offset and otherwise
                // leave the user looking at the wrong region.
                if self.clampAfterSessionLoad {
                    self.scrollToLastItem()
                }
            }
            alog.info("[AttachmentSize] coalesced=\(coalescedUrls.count) urls=\(coalescedUrls.map { $0.suffix(40) }.joined(separator: ",")) cleared=\(cleared)/\(visibleIPs.count) totalInvalidated=\(totalItems) clamp=\(self.clampAfterSessionLoad)")
        }

        // === Foreground/Background Content Tracking ===
        /// Total character count of the last assistant message's blocks when the app entered background.
        /// Used to decide whether layout invalidation is needed on foreground return.
        private var contentLengthAtBackground: Int?

        // === Streaming ===
        private var lastMessageId: UUID?
        private var lastMessageSub: AnyCancellable?
        private var lastMessageBlockCountSub: AnyCancellable?

        /// [T-ios-ui-blocks-lost-suspend-resume] Last observed value of the vm's
        /// `streamingUIUpdatesSuspended`, tracked so the vm-state subscription can
        /// detect a true→false transition and flush a snapshot deferred during the
        /// suspend window (see `suspendResumeSub`).
        private var lastSuspendedValue: Bool = false
        /// [T-ios-ui-blocks-lost-suspend-resume] Watches the vm for the moment
        /// `streamingUIUpdatesSuspended` clears, then flushes the pending snapshot.
        private var suspendResumeSub: AnyCancellable?

        /// Adaptive streaming throttle: last time flushStreamingLayout actually ran.
        private var lastStreamingLayoutTime: Date = .distantPast
        /// Trailing-edge work item so the final streaming update isn't lost.
        private var pendingStreamingLayout: DispatchWorkItem?


        /// Scroll coalescing: batches rapid scroll signals into one 80ms action.
        private var pendingScrollWork: DispatchWorkItem?

        // === Session Load ===
        /// When true, contentSize KVO keeps pinning to bottom until layout stabilizes.
        private var clampAfterSessionLoad: Bool = false
        /// [T-coldstart-width-purge] 每次首次加载只补一次重量。
        private var coldStartRemeasureDone = false

        private func scheduleColdStartRemeasure() {
            coldStartRemeasureDone = false
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.45) { [weak self] in
                guard let self, !self.coldStartRemeasureDone,
                      let cv = self.viewController?.collectionView,
                      let layout = self.viewController?.messageListLayout,
                      cv.bounds.width > 0 else { return }
                self.coldStartRemeasureDone = true
                layout.forcePurgeHeightsAndRemeasure()
            }
        }

        /// Hard deadline to stop clamping (2s after session load).
        private var clampDeadline: Date = .distantPast

        // === Sheet Presenters ===
        fileprivate let sheetPresenter = ToolSheetPresenter()
        fileprivate let fileAttachmentPresenter = FileAttachmentPresenter()
        private let compactSummaryPresenter = CompactSummaryPresenter()
        private var sheetOverlayHost: UIHostingController<SheetOverlayView>?

        // === References ===
        private weak var viewController: MessageListViewController?
        private weak var vm: AIChatViewModel?
        private var dataSource: UICollectionViewDiffableDataSource<Section, MessageListItem>!
        /// [T-115-chat-search] Last consumed jump request (nonce-gated).
        weak var searchLink: ChatSearchLink?
        private weak var searchMark: UIView?
        var lastHandledSearchJump: MessageSearchJump? = nil
        private var subscriptions = Set<AnyCancellable>()
        private var contentSizeObservation: NSKeyValueObservation?

        // MARK: - Setup

        func attach(to vc: MessageListViewController, vm: AIChatViewModel) {
            self.viewController = vc
            self.vm = vm
            vc.loadViewIfNeeded()
            guard let collectionView = vc.collectionView else { return }
            collectionView.delegate = self
            collectionView.prefetchDataSource = self
            // Disable UIKit's main-thread cell prefetch. Profile (Time Profiler)
            // showed -[UICollectionView _prefetchItemsForPrefetchingContext:]
            // chains through _createPreparedCellForItemAtIndexPath → +UIView
            // performWithoutAnimation → _checkForPreferredAttributesInView →
            // SelfSizingCell.preferredLayoutAttributesFitting →
            // UIHostingContentView.systemLayoutSizeFitting, eating ~44ms (30%)
            // of one main-thread sample for a single off-screen BIG-CELL.
            // That's the 2-3 frame hitch users perceive as a sudden stutter
            // right before scrolling exposes a large text/table cell.
            // Disabling prefetch lets cells be sized only when they actually
            // come on-screen. Heights are still pre-estimated via setEstimatedHeight
            // in applySnapshot / configureCell, so layout positions don't shift.
            collectionView.isPrefetchingEnabled = false

            let wholeReg = UICollectionView.CellRegistration<WholeMessageCellV3, MessageListItem> {
                [weak self] cell, indexPath, item in
                self?.configureCell(cell, item: item, indexPath: indexPath)
            }
            let headerReg = UICollectionView.CellRegistration<AssistantHeaderCellV3, MessageListItem> {
                [weak self] cell, indexPath, item in
                self?.configureCell(cell, item: item, indexPath: indexPath)
            }
            let blockReg = UICollectionView.CellRegistration<AssistantBlockCellV3, MessageListItem> {
                [weak self] cell, indexPath, item in
                cell.searchLink = self?.searchLink
                self?.configureCell(cell, item: item, indexPath: indexPath)
            }
            let footerReg = UICollectionView.CellRegistration<AssistantFooterCellV3, MessageListItem> {
                [weak self] cell, indexPath, item in
                self?.configureCell(cell, item: item, indexPath: indexPath)
            }
            let groupReg = UICollectionView.CellRegistration<ToolCallGroupCellV3, MessageListItem> {
                [weak self] cell, indexPath, item in
                self?.configureCell(cell, item: item, indexPath: indexPath)
            }

            dataSource = UICollectionViewDiffableDataSource<Section, MessageListItem>(
                collectionView: collectionView
            ) { cv, indexPath, item in
                switch item {
                case .wholeMessage:
                    return cv.dequeueConfiguredReusableCell(using: wholeReg, for: indexPath, item: item)
                case .assistantHeader:
                    return cv.dequeueConfiguredReusableCell(using: headerReg, for: indexPath, item: item)
                case .assistantBlock:
                    return cv.dequeueConfiguredReusableCell(using: blockReg, for: indexPath, item: item)
                case .assistantFooter:
                    return cv.dequeueConfiguredReusableCell(using: footerReg, for: indexPath, item: item)
                case .toolCallGroup:
                    return cv.dequeueConfiguredReusableCell(using: groupReg, for: indexPath, item: item)
                }
            }

            // Install sheet overlay (outside UIHostingConfiguration cell tree)
            if sheetOverlayHost == nil {
                let overlay = SheetOverlayView(toolPresenter: sheetPresenter,
                                               filePresenter: fileAttachmentPresenter,
                                               compactPresenter: compactSummaryPresenter,
                                               currentNoticeSummary: { [weak self] in self?.vm?.latestTurnContinuationSummary() })
                let host = UIHostingController(rootView: overlay)
                host.view.backgroundColor = .clear
                host.view.isUserInteractionEnabled = true
                host.view.frame = .zero
                vc.addChild(host)
                vc.view.addSubview(host.view)
                host.didMove(toParent: vc)
                sheetOverlayHost = host

                sheetPresenter.onDismiss = { [weak self] in
                    self?.flushPendingSnapshotIfNeeded(caller: "sheetDismiss")
                }
            }

            // ContentSize KVO — pin to bottom during autoScrolling
            contentSizeObservation = collectionView.observe(\.contentSize, options: [.new, .old]) {
                [weak self] cv, change in
                guard let self, !self.isFlushing else { return }
                let newH = change.newValue?.height ?? 0
                let oldH = change.oldValue?.height ?? 0
                guard newH != oldH else { return }
                let delta = newH - oldH

                // Session load stability: keep pinning to bottom until layout settles.
                // Use time-based deadline only — fire-count was too fragile on iPad
                // where width changes (sidebar) and async image loads produce many
                // contentSize KVO fires before the layout truly stabilizes.
                if self.clampAfterSessionLoad {
                    // [T-scroll-user-gesture-wins] The 8 s first-load clamp used
                    // to force the offset to the bottom no matter what, so a user
                    // who opened a long session and immediately scrolled up was
                    // yanked back on every height settle. A finger on the screen
                    // (or its deceleration) ends the clamp immediately and falls
                    // through to the normal branches below.
                    if cv.isTracking || cv.isDecelerating {
                        self.clampAfterSessionLoad = false
                    } else {
                        let maxOff = max(0, newH - cv.bounds.height + cv.adjustedContentInset.bottom)
                        if maxOff > 0 { cv.contentOffset.y = maxOff }
                        if Date() >= self.clampDeadline {
                            self.clampAfterSessionLoad = false
                        }
                        self.vm?.contentSizeDeltaSignal.send(delta)
                        return
                    }
                }

                if delta > 0 && self.scrollMode == .autoScrolling {
                    // [T-scroll-user-gesture-wins] 手指在屏幕上（或它还在惯性
                    // 减速）时，自动跟随必须让位：以前这里只打一行
                    // "MODE SHOULD BE userBrowsing" 的日志，然后照样把 offset
                    // 改到底部 —— 设备日志里 8 次 tracking=true 的
                    // PIN-WHILE-SCROLLING 就是这么来的。
                    if cv.isTracking || cv.isDecelerating {
                        self.scrollMode = .userBrowsing
                        self.clampAfterSessionLoad = false
                        self.viewController?.messageListLayout?.deferSelfSizing = true
                        AppLogger(category: "ScrollDiag").info("[ScrollDiag][userGestureWins] contentSize +\(String(format: "%.0f", delta)) while tracking=\(cv.isTracking) decel=\(cv.isDecelerating) — auto→browse, offset kept at \(String(format: "%.0f", cv.contentOffset.y))")
                    } else if self.isAnimatingScrollToBottom {
                        // An animated scroll is in flight: mutating contentOffset
                        // now would corrupt UIKit's interpolation.
                        self.scheduleCoalescedScroll()
                    } else {
                        let maxOff = newH - cv.bounds.height + cv.adjustedContentInset.bottom
                        if maxOff > 0 {
                            cv.contentOffset.y = max(cv.contentOffset.y, maxOff)
                        }
                    }
                } else if delta > 0 && self.scrollMode == .userBrowsing {
                    // [DIAG-3b] Content grew while user is browsing — no pin.
                    // If a cell ABOVE viewport grew, all cells below shift down.
                    AppLogger(category: "StreamDiag").info("[KVO] contentSize grew +\(String(format: "%.0f", delta)) IN BROWSE MODE — no pin. offset=\(String(format: "%.0f", cv.contentOffset.y)) tracking=\(cv.isTracking) decel=\(cv.isDecelerating)")
                } else if delta < 0 && self.scrollMode == .autoScrolling {
                    // Content shrank while auto-scrolling — clamp to prevent overscroll.
                    // Skip during deceleration: settleAfterInteraction will handle it.
                    let maxOff = max(0, newH - cv.bounds.height + cv.adjustedContentInset.bottom)
                    if cv.contentOffset.y > maxOff && !cv.isDecelerating {
                        cv.contentOffset.y = maxOff
                    }
                } else if delta < 0 && self.scrollMode != .autoScrolling {
                    // Content shrank while user is browsing — clamp to prevent overscroll.
                    let maxOff = max(0, newH - cv.bounds.height + cv.adjustedContentInset.bottom)
                    if cv.contentOffset.y > maxOff && !cv.isTracking && !cv.isDecelerating {
                        cv.contentOffset.y = maxOff
                    }
                }
                // After settle, deferred heights are flushed and UIKit re-layouts
                // with real heights. If contentSize shrinks, the current offset may
                // exceed the new max — UIKit will hard-clamp it, causing a visible jump.
                // Pre-emptively clamp with performWithoutAnimation to avoid the jitter.
                if self.settleJustFinished && delta < -1 && !cv.isTracking && !cv.isDecelerating {
                    let maxOff = max(0, newH - cv.bounds.height + cv.adjustedContentInset.bottom)
                    if cv.contentOffset.y > maxOff {
                        AppLogger(category: "Settle").debug("[Settle] POST-SETTLE SHRINK clamp offset \(String(format: "%.1f→%.1f", cv.contentOffset.y, maxOff)) contentSize \(String(format: "%.1f→%.1f", oldH, newH))")
                        UIView.performWithoutAnimation {
                            cv.contentOffset.y = maxOff
                        }
                    }
                }
                // Forward contentSize changes to downstream observers.
                self.vm?.contentSizeDeltaSignal.send(delta)

                // Re-evaluate sub-viewport overflow compensation. When content
                // overflows the visible area but UIKit thinks no scroll is
                // needed, this inflates inset.top so we can pin past UIKit's
                // default clamp.
                self.applySubViewportCompensation(caller: "contentSizeKVO")

                // Sync vm.isNearBottom on every contentSize change. UIKit only
                // dispatches scrollViewDidScroll when contentOffset moves; in
                // sub-viewport streaming (offset clamped at -insetTop while
                // contentSize grows past the visible area), the published value
                // would otherwise stay stuck at its prior reading and the
                // scroll-to-bottom button never appears.
                if let vm = self.vm {
                    let nb = self.isNearBottom()
                    if vm.isNearBottom != nb {
                        vm.isNearBottom = nb
                    }
                }
                self.syncScrollFlags()
            }

            bindViewModel(vm)
        }

        // MARK: - Cell Configuration

        private func currentIndex(for item: MessageListItem) -> Int? {
            return itemToIndex[item]
        }

        private static let cellLogger = AppLogger(category: "CellPerf")
        /// [T-entry-precalc-window] 进入会话时只对尾部这么多条做精确预计算，
        /// 其余粗估。300+ 条全部精算会卡住首帧（黑屏）；进入时总滚到底部，
        /// 尾部才是可见区。
        /// 进入会话只精算尾部这么多条。挂载只要 3.6ms，真正耗时是逐条文本
        /// 排版，60 条就一两秒（也就是黑屏）。收到 12：首屏仍精确，往上翻时
        /// 由逐条实测兜底，最多看到一次轻微高度校正。
        private static let entryPrecalcTailWindow = 12
        private let screenshotLogger = AppLogger(category: "TurnScreenshot")
        /// [T-ios-copy-screenshot-diag-logs] Verbose stage-by-stage trace of
        /// captureScrollingTurnScreenshot used to chase the "top blank when
        /// long-press from middle/bottom" symptom that the first repair
        /// (5e3c6160) didn't fully eliminate. Separate category from
        /// TurnScreenshot so users can `grep ChatScreenshot` cleanly to
        /// pull just the diagnostic frames without the noisier turn-level
        /// summary lines.
        private let chatScreenshotLogger = AppLogger(category: "ChatScreenshot")
        /// Counts cells configured since last applySnapshot to detect first-cell timing.
        private var cellConfigCount: Int = 0
        private var firstCellConfigTime: CFAbsoluteTime = 0

        private func headerPersonaId() -> String? {
            if let sid = vm?.sessionId,
               let pid = UserDefaults.standard.string(forKey: "session.persona.id.\(sid)") {
                return pid.isEmpty ? nil : pid
            }
            if let pid = vm?.folderRuntimeContext?.configuration.personaId,
               !pid.isEmpty {
                return pid
            }
            return nil
        }

        private func configureCell(_ cell: SelfSizingCell, item: MessageListItem, indexPath: IndexPath) {
            guard let vm else { return }
            cell.scrollDiagnosticID = item.scrollDiagnosticID
            let configStart = CACurrentMediaTime()
            cellConfigCount += 1
            if cellConfigCount == 1 {
                firstCellConfigTime = CFAbsoluteTimeGetCurrent()
            }
            let messages = snapshotMessages.isEmpty ? vm.messages : snapshotMessages
            let width = maxContentWidth

            // [T-viewgraph-race-lifetime 2026-05-20] All 4 cell config sites
            // route through `cell.applyContentConfiguration(_:)` (not raw
            // `cell.contentConfiguration =`) so the SelfSizingCell bumps its
            // configGeneration and clears the height cache when the hosting
            // configuration is swapped. Without it, the preferredLayoutAttributesFitting
            // generation guard never trips (gen never changes) and the
            // broad cache may return a stale height for the swapped content.
            // Both reduce the window for the ViewGraphGeometryObservers race.
            switch item {
            case .wholeMessage(let msgId):
                guard let msgIdx = messageIndex[msgId], msgIdx < messages.count else { return }
                let message = messages[msgIdx]
                let bridge = getOrCreateBridge(for: message, in: messages)
                cell.backgroundColor = .clear
                let paint = searchPaint
                let config = UIHostingConfiguration {
                    BridgedWholeMessageV3(
                        message: message,
                        bridge: bridge,
                        maxWidth: width
                    )
                    .environment(\.chatSearchPaint, paint)
                    // Suppress SwiftUI async display-link geometry observation
                    // to prevent use-after-free in ViewGraphGeometryObservers
                    // when UICollectionView recycles the cell.
                    .transaction { $0.disablesAnimations = true }
                    // UIHostingConfiguration creates an independent SwiftUI
                    // environment — it does NOT inherit EnvironmentObjects
                    // from the outer AIChatView. Descendant views inside the
                    // cell (notably ToolCapsuleView, which reads
                    // `@EnvironmentObject vm: AIChatViewModel` for its long-
                    // press menu's `vm.isProcessing` check) would trigger
                    // SwiftUI's "No ObservableObject of type AIChatViewModel
                    // found" fatal (EXC_BREAKPOINT) the moment the body
                    // evaluates — symptom: app crashes when waking from
                    // lock + tapping a session-complete notification, since
                    // the deep-link forces an immediate cell rebuild before
                    // any other view layer can re-inject the vm. Re-inject
                    // explicitly on every hosting config.
                    // [T-ios-tool-capsule-vm-envobject-crash]
                    .environmentObject(vm)
                    // [T-file-group-preview-fix] UIHostingConfiguration also
                    // does not inherit \.openMinisURL / \.openFileAttachments.
                    // Inject both explicitly: the file action lets the stable
                    // overlay present, while openMinisURL keeps pasted cards
                    // and any dependent cell link working.
                    .environment(\.openFileAttachments, OpenFileAttachmentsAction { [weak self] attachments, tappedId in
                        self?.openFileAttachments(attachments, startingAt: tappedId) ?? false
                    })
                    // Queue video needs its own LOCAL intent, explicitly
                    // injected into this isolated host. Capture the owning
                    // session so a stale cell cannot open in a different one.
                    .environment(\.openQueuedVideo, OpenQueuedVideoAction { [weak self, sessionId = vm.sessionId] attachment, messageID in
                        self?.openQueuedVideo(attachment, messageID: messageID, sessionId: sessionId) ?? false
                    })
                    .environment(\.openMinisURL, OpenMinisURLAction { [weak self] url in
                        self?.openMinisURLInOwningSession(url) ?? .systemAction
                    })
                }.minSize(width: 0, height: 0).margins(.all, 0)
                cell.applyContentConfiguration(config.ios15ContentIdentity(item))

            case .assistantHeader(let msgId):
                guard let msgIdx = messageIndex[msgId], msgIdx < messages.count else { return }
                let message = messages[msgIdx]
                cell.backgroundColor = .clear
                let config = UIHostingConfiguration {
                    BridgedAssistantHeaderV3(message: message, maxWidth: width,
                                            personaId: headerPersonaId(),
                                            onOpenSoulSettings: onOpenSoulSettings)
                        .transaction { $0.disablesAnimations = true }
                        .environmentObject(vm)
                }.minSize(width: 0, height: 0).margins(.all, 0)
                cell.applyContentConfiguration(config.ios15ContentIdentity(item))

            case .assistantBlock(let msgId, let blockId):
                guard let msgIdx = messageIndex[msgId], msgIdx < messages.count else {
                    AppLogger(category: "SnapshotDiag").warning("[SnapshotDiag] configureCell MISS msgId=\(msgId.uuidString.prefix(8)) — messageIndex miss or OOB")
                    return
                }
                let message = messages[msgIdx]
                guard let block = message.displayBlocks.first(where: { $0.id == blockId }) else {
                    AppLogger(category: "SnapshotDiag").warning("[SnapshotDiag] configureCell MISS blockId=\(blockId.uuidString.prefix(8)) in msg blocks=\(message.blocks.count) — block ID mismatch (vm.messages mutated since snapshot?)")
                    return
                }
                let bridge = getOrCreateBridge(for: message, in: messages)
                cell.backgroundColor = .clear
                let config = UIHostingConfiguration {
                    BridgedAssistantBlockV3(
                        block: block,
                        message: message,
                        bridge: bridge,
                        maxWidth: width
                    )
                    .transaction { $0.disablesAnimations = true }
                    .environmentObject(vm)
                }.minSize(width: 0, height: 0).margins(.all, 0)
                cell.applyContentConfiguration(config.ios15ContentIdentity(item))
                if block.kind == .thinking {
                    forEachIOS15Host(in: cell.contentView) { host in
                        host.noteIOS15HostingContentShape(AnyHashable(block.isThinkingExpanded))
                        host.ios15PerformHeightChange = { [weak self] updates in
                            guard let self else { updates(); return }
                            self.performHostingHeightChange(updates)
                        }
                    }
                }

            case .assistantFooter(let msgId):
                guard let msgIdx = messageIndex[msgId], msgIdx < messages.count else { return }
                let message = messages[msgIdx]
                let bridge = getOrCreateBridge(for: message, in: messages)
                let errorCard = errorCardState(for: message, bridge: bridge)
                errorCard.reconcile(messageID: message.id, rawError: message.error,
                                    retryAttempt: bridge.autoRetryAttempt, processing: bridge.isActiveMessage)
                cell.backgroundColor = .clear
                let config = UIHostingConfiguration {
                    BridgedAssistantFooterV3(
                        message: message,
                        bridge: bridge,
                        errorCard: errorCard,
                        maxWidth: width
                    )
                    .transaction { $0.disablesAnimations = true }
                    .environmentObject(vm)
                }.minSize(width: 0, height: 0).margins(.all, 0)
                cell.applyContentConfiguration(config.ios15ContentIdentity(item))
                forEachIOS15Host(in: cell.contentView) { host in
                    host.noteIOS15HostingContentShape(AnyHashable(errorCard.revision))
                    host.ios15PerformHeightChange = { [weak self] updates in
                        guard let self else { updates(); return }
                        self.performHostingHeightChange(preserveVisibleAnchor: true, animated: true, updates)
                    }
                }

            case .toolCallGroup(let msgId, let firstBlockId):
                guard let msgIdx = messageIndex[msgId], msgIdx < messages.count,
                      let run = toolFoldRunByFirstBlock[firstBlockId] else {
                    AppLogger(category: "ToolFold").warning("[ToolFold] configureCell MISS group=\(firstBlockId.uuidString.prefix(8))")
                    return
                }
                let message = messages[msgIdx]
                let expanded = expandedToolGroups.contains(run.key)
                cell.backgroundColor = .clear
                let config = UIHostingConfiguration {
                    BridgedToolGroupV3(
                        message: message,
                        firstBlockId: firstBlockId,
                        group: run.group,
                        duration: run.duration,
                        isExpanded: expanded,
                        maxWidth: width
                    )
                    .transaction { $0.disablesAnimations = true }
                }.minSize(width: 0, height: 0).margins(.all, 0)
                cell.applyContentConfiguration(config.ios15ContentIdentity(item))
            }

            // [T-ios-scroll-decel-height-drift] Seed this cell with the real
            // height the SAME content measured on a prior appearance (if any),
            // so its first self-size after reuse skips the 2.5–3.8ms
            // systemLayoutSizeFitting that produced the decel "settle jitter".
            // Must run AFTER applyContentConfiguration (which clears the seed).
            // Width-matched inside the memo so a stale portrait height isn't
            // reused after rotation. No measurement is performed here.
            if let layout = viewController?.messageListLayout {
                let cvW = viewController?.collectionView.bounds.width ?? 390
                let key = Self.contentKey(for: item, messages: messages, messageIndex: messageIndex)

                // [T-ios-scroll-decel-height-drift] Register the index→key map
                // on EVERY cell config, not just snapshot apply. The memo write
                // in invalidationContext keys off contentKeyByIndex[index]; if
                // it's only set during updateMessages (snapshot change), then
                // pure scrolling — where snapshot is unchanged and the jitter
                // actually happens — leaves the map stale/empty, so the measured
                // height is never memoized (observed: memoForKey=none on every
                // re-entry). Setting it here, where index↔item is authoritative
                // for the cell about to be measured, makes the memo actually
                // capture the self-size that follows.
                layout.setContentKey(key, at: indexPath.item)

                #if DEBUG
                // [T-ios-scroll-metrics-ring] Stamp the stable cell tag on the
                // cell and the layout's index map (only while recording — the
                // hash costs a string scan per configure).
                if ScrollMetricsRecorder.shared.isEnabled {
                    let tag = Self.stableCellTag(for: item, messages: messages, messageIndex: messageIndex)
                    cell.metricsTag = tag
                    layout.setMetricsTag(tag, at: indexPath.item)
                }
                #endif

                // [T-ios-scroll-decel-height-drift] STREAMING EXCLUSION. A cell
                // belonging to the actively-streaming (last assistant) message
                // changes height every token (tool capsule + code block grow as
                // output arrives). It must NEVER be seeded or memoized: a seed
                // would short-circuit self-size and freeze the cell at a stale
                // mid-stream height, leaving the tool cell / code block overlapping
                // adjacent content until the NEXT turn reconfigures it (observed
                // regression). The content-length key already differs per token,
                // but seeding ANY prior length is wrong while it's still growing —
                // so gate it out entirely. Non-streaming history cells keep the
                // seed benefit. Clearing contentKey also disables the memo write
                // on this cell's self-size path.
                // [T-ios-earlier-stream-seed-freeze] The exclusion must cover
                // EVERY message that can still grow, not just `messages.last`.
                // A tool block on an earlier assistant turn keeps producing
                // output (status .running/.streaming) while a newer turn
                // streams; that message's cells were therefore treated as
                // settled history here and seeded/memoized at a mid-stream
                // height. The seed short-circuit in
                // `SelfSizingCell.preferredLayoutAttributesFitting` then RETURNS
                // that height and skips the real measure, so the block froze
                // too short and the following blocks were stacked on top of it
                // — the reported "文字与工具卡片重叠交叉". Same rule (and now
                // the same code) as the layout's `streamingCellRanges`.
                let itemMsgId = Self.messageId(of: item)
                // [T-ios-compacting-row-vanishes-on-scroll] Same rule as the
                // streaming-range builder in applySnapshot: the live compact
                // status row grows its text on every delta, so it must not be
                // seeded or memoized either. These two exclusions are required
                // to agree — the last time they drifted apart, a still-growing
                // cell got seeded at a stale height and froze
                // ([T-ios-earlier-stream-seed-freeze]).
                let isLiveCompactRow: Bool = itemMsgId.flatMap { id in
                    messageIndex[id].map { messages[$0] }
                }.map { $0.role == .systemInfo && $0.isCompactLoading } ?? false
                let isStreamingCell = isLiveCompactRow
                    || (itemMsgId.map { liveAssistantIds(in: messages, isProcessing: vm.isProcessing).contains($0) } ?? false)
                if isStreamingCell {
                    cell.contentKey = nil
                    layout.invalidateMemo(forKey: key)
                }

                // [T-ios-memo-key-ignores-render-state] Look the memo up under
                // the SAME render-qualified key the measure path writes. Without
                // this the read would use the bare content key and the write the
                // qualified one, so the memo would never hit at all — the seed
                // optimisation would silently die rather than be corrected.
                //
                // Qualifying by render state is what makes the lookup honest: a
                // height measured while this block's formulas were still blank
                // placeholders lives under a DIFFERENT key than the finished
                // layout, so it can no longer be seeded onto a fully rendered
                // cell. That was the 989pt deficit measured on device (cell
                // 6166pt vs canvas 7154.7pt) — the cell was seeded with a
                // pre-render height and the seed short-circuit then skipped the
                // real measure forever.
                let memoKey = SelfSizingCell.renderQualifiedKey(key, for: cell)
                let memo = isStreamingCell ? nil : layout.measuredHeight(forKey: memoKey, width: cvW)
                if !isStreamingCell {
                    cell.contentKey = key
                }
                if let memo {
                    cell.seedMeasuredHeight(memo, width: cvW)
                }
                // [T-ios-user-msg-truncate-seed-starve] DO NOT seed from precalc.
                //
                // The seed short-circuit in SelfSizingCell.preferredLayoutAttributes-
                // Fitting RETURNS the seeded height and SKIPS the real
                // systemLayoutSizeFitting — so the seed value becomes the cell's
                // hard height. That is only safe for a height we ACTUALLY MEASURED
                // before (the `memo` above, from a prior real self-size at this
                // width). `precalcHeight` is an ESTIMATE (boundingRect /
                // char-count) that runs ~4-7pt SHORT of the real height for user
                // bubbles (TextKit line height is tighter than SwiftUI Text's
                // rendered line box). Seeding it locked
                // the cell at the short value, so the SwiftUI Text inside was
                // clipped to "…" while processing, and only expanded once a later
                // reconfigure forced a real measure — exactly the user-reported
                // truncate-then-expand. precalc still serves as prepare()'s
                // layout height (set via setPrecalcHeight in applySnapshot) so the
                // cell's initial POSITION is approximately right, but the cell's
                // real height is always decided by an actual measure, never frozen
                // at an estimate. (The first-mount-measure-storm option D was trading
                // correctness for fewer measures here; correctness wins — a too-
                // short estimate that truncates content is worse than a measure.)
            }

            // Height estimation for items not yet measured — skip if we already
            // have a measured height OR a precalculated height from applySnapshot.
            if let layout = viewController?.messageListLayout,
               layout.cachedHeight(at: indexPath.item) == nil,
               !layout.hasPrecalcHeight(at: indexPath.item) {
                let est = Self.estimateItemHeight(item, messages: messages,
                                                  width: viewController?.collectionView.bounds.width ?? 390)
                layout.setEstimatedHeight(est, at: indexPath.item)
            }
        }

        /// Subscriptions for bridge detailBlock → sheet presenter forwarding.
        private var bridgeSheetSubs: [UUID: AnyCancellable] = [:]
        private var toolDetailsDisplayEnabled = ToolDetailsDisplayPolicy.isEnabled

        private func getOrCreateBridge(for message: ChatMessage, in messages: [ChatMessage]) -> CellStateBridgeV2 {
            if let existing = cellBridges[message.id] { return existing }
            let bridge = CellStateBridgeV2()
            cellBridges[message.id] = bridge
            updateBridge(bridge, message: message, in: messages, isInitialBridgeSetup: true)
            // Forward detailBlock changes to the VC-level sheet presenter
            bridgeSheetSubs[message.id] = bridge.$detailBlock
                .dropFirst()
                .receive(on: DispatchQueue.main)
                .sink { [weak self] block in
                    guard let self else { return }
                    if let block {
                        let toolBlocks = message.blocks.filter { $0.toolStatus != nil }
                        self.sheetPresenter.sheetData = ToolSheetPresenter.SheetData(
                            id: block.id,
                            block: block,
                            toolBlocks: toolBlocks,
                            toolSnapshots: bridge.toolSnapshots,
                            browserPool: bridge.browserPool
                        )
                    }
                    // Dismiss is handled by sheetPresenter.onDismiss (set in attach)
                }
            return bridge
        }

        // MARK: - Bridge Updates

        private func updateBridge(_ bridge: CellStateBridgeV2, message: ChatMessage, in messages: [ChatMessage],
                                  isInitialBridgeSetup: Bool = false) {
            guard let vm else { return }
            let isLast = message.id == messages.last?.id
            // Queued user turns can follow the assistant that is still working.
            let isLatestAssistant = message.role == .assistant
                && message.id == Self.latestAssistantMessage(in: messages)?.id
            let isActive = vm.isProcessing && isLatestAssistant

            // [T-ios-plaf-cache-footer-staleness] Snapshot the height-BEARING
            // subset before writing. These four decide whether the footer shows
            // a typing indicator / resume banner / retry row at all — i.e. the
            // difference between a ~4pt quiet footer and a ~48pt prominent one —
            // yet they are written here with no snapshot apply, no reconfigure
            // and no cache invalidation, so `SelfSizingCell`'s unbounded height
            // cache would keep reporting the pre-flip height forever.
            //
            // Compared as a BOOLEAN SHAPE, not by raw value: `autoRetryCountdown`
            // ticks once a second while only its zero/non-zero transition changes
            // the rendered height, and invalidating on every tick would re-enter
            // the hosting graph 30× per retry — exactly what the FB13213926
            // series exists to avoid.
            // [T-ios-first-block-footer-gap] Compare against the shape recorded
            // on the PREVIOUS call, not one taken from `message` at the top of
            // this one.
            //
            // The original code snapshotted `bridge` here and re-read it below,
            // which works because the lines in between mutate `bridge`. The two
            // new fields come from `message`, which this function never mutates
            // — comparing it with itself could never see a change. The edge we
            // need (`hasVisibleContent` false -> true) happens BETWEEN calls, as
            // the first block lands, so the previous call's shape is the only
            // valid baseline.
            let beforeShape = lastFooterShapeByMessage[message.id]
                ?? FooterHeightShape(bridge: bridge, message: message)

            bridge.isActiveMessage = isActive
            bridge.commandStartTime = vm.commandStartTime
            bridge.onStop = isActive ? { [weak self] in self?.onStop?() } : nil
            bridge.browserPool = vm.browserTabPool
            bridge.toolSnapshots = vm.toolSnapshots
            bridge.autoRetryAttempt = isLatestAssistant ? vm.autoRetryAttempt : 0
            bridge.openRetryDetails = nil
            if isLatestAssistant, let trace = vm.retryTrace {
                bridge.openRetryDetails = { [weak vm, weak trace] in
                    guard let vm, let trace, vm.retryTrace === trace, vm.retryMarkerVisible else { return }
                    vm.retryDetailsRequested.send(trace)
                }
            }
            bridge.retryMarkerVisible = isLatestAssistant && vm.retryMarkerVisible
            bridge.autoRetryCountdown = isLatestAssistant ? vm.autoRetryCountdown : 0
            bridge.autoRetryIsNetwork = isLatestAssistant && vm.autoRetryIsNetwork
            bridge.autoRetryNetworkHint = isLatestAssistant ? vm.autoRetryNetworkHint : ""
            // [T-ios-session-status-mismatch] Defense-in-depth: even if vm.canResume
            // is somehow stale-true and vm.isProcessing hasn't flipped yet, do NOT
            // show the "Interrupted — tap Resume" banner while SessionActivityTracker
            // still lists this session as active (same signal the home list spinner
            // reads). This closes the residual gap where a new/reloaded VM sees a
            // toolResult-tail during a live loop's tool_result → next-model-call gap.
            let trackerActive: Bool = {
                guard isLast, let sid = vm.sessionId else { return false }
                return SessionActivityTracker.shared.isActive(sid)
            }()
            bridge.canResume = isLast ? (vm.canResume && !vm.isProcessing && !trackerActive) : false
            // [T-p1-delegate-task] Only offer Resume when the host actually
            // wired one — the read-only helper sheet passes nil, and a dead
            // "Resume" button in a mirror that forbids input is a lie.
            bridge.onResume = (isLast && self.onResume != nil) ? { [weak self] in self?.onResume?() } : nil
            bridge.onWithdraw = message.isQueued ? { [weak self] in self?.onWithdraw?(message.id) } : nil
            // "Read from Start": replay this whole reply via TTS. Only for assistant
            // messages; disabled while it's the actively-streaming reply.
            bridge.isStreaming = isActive
            bridge.onReadAloud = (message.role == .assistant)
                ? { [weak vm] in vm?.readReplyFromStart(message) }
                : nil
            // [T-selection-menu-minis-tts] "Read Selection" from the text
            // selection menu — speaks the selected snippet via the Minis TTS
            // stack (sanitizer + provider voices + fail-over).
            bridge.onSpeakText = { [weak vm] text in vm?.speakText(text) }
            bridge.onCopyScreenshot = { [weak self, weak vm] in
                guard let self, let vm else { return }
                let msgs = vm.messages
                guard let anchorIdx = msgs.firstIndex(where: { $0.id == message.id }) else { return }
                let anchor = msgs[anchorIdx]
                let userId: UUID?
                let assistantId: UUID?
                switch anchor.role {
                case .user:
                    userId = anchor.id
                    assistantId = msgs[(anchorIdx + 1)...].first(where: { $0.role == .assistant })?.id
                case .assistant:
                    userId = msgs[..<anchorIdx].reversed().first(where: { $0.role == .user })?.id
                    assistantId = anchor.id
                default:
                    return
                }
                guard let userId else { return }
                // [T-ios-copy-screenshot-diag-logs] Entry-trace from the
                // menu callback so the user's grep of "ChatScreenshot"
                // catches the FULL chain, including which message they
                // long-pressed and the resolved user→assistant pair.
                self.chatScreenshotLogger.info("[Entry-MenuCallback] anchor=\(message.id.uuidString.prefix(8)) role=\(anchor.role) anchorIdx=\(anchorIdx)/\(msgs.count) → userId=\(userId.uuidString.prefix(8)) assistantId=\(assistantId?.uuidString.prefix(8) ?? "nil")")
                if let image = self.captureScrollingTurnScreenshot(userMessageId: userId, assistantMessageId: assistantId) {
                    self.onScreenshotImage?(image)
                }
            }

            let retryMsg = onRetryMessage
            let retryLast = onRetryLast
            let edit = onEdit
            let deleteFrom = onDeleteFrom
            let compact = onCompact
            let forceSync = onForceSync
            bridge.onForceSync = forceSync

            bridge.onShowCompactSummary = { [weak self] summary in
                guard let self else { return }
                // Update the presenter's revert callback every time the sheet
                // opens so it always points at the current vm. Captured weakly
                // so a closed-over coordinator that's been discarded can't
                // pin the view-model's lifetime.
                self.compactSummaryPresenter.onRevert = { [weak self] in
                    self?.onRevertCompact?()
                }
                self.compactSummaryPresenter.summary = summary
            }

            if message.isCompactedHistory || message.role == .compactDivider || message.role == .systemInfo {
                bridge.onRetry = nil; bridge.onEdit = nil; bridge.onCompact = nil
                bridge.onDeleteFrom = nil
            } else if !vm.isProcessing && !vm.isCompacting {
                if message.role == .user {
                    bridge.onRetry = { retryMsg?(message.id) }
                } else if isLast {
                    bridge.onRetry = { retryLast?() }
                } else {
                    bridge.onRetry = nil
                }
                bridge.onEdit = message.role == .user ? { edit?(message.id) } : nil
                // [T-ios-delete-from-message] Same gate as Edit/Retry: user
                // bubbles only, never while streaming or compacting, never on
                // already-compacted history (its agentHistory anchor is gone).
                // A QUEUED bubble isn't in agentHistory/DB yet — Withdraw is
                // its removal path, so this stays off for it.
                bridge.onDeleteFrom = (message.role == .user && !message.isQueued)
                    ? { deleteFrom?(message.id) } : nil
                bridge.onCompact = { compact?(message.id) }
            } else {
                bridge.onRetry = nil; bridge.onEdit = nil; bridge.onCompact = nil
                bridge.onDeleteFrom = nil
            }

            // [T-ios-plaf-cache-footer-staleness] If the footer's rendered SHAPE
            // changed, the cached height belongs to the old shape — drop it.
            // No-op on the overwhelmingly common path where nothing flipped.
            //
            // Skipped for a freshly-created bridge: that call comes from inside
            // the cell provider during `dataSource.apply`, and reaching back
            // into `cellForItem` mid-apply is a re-entrancy hazard for no gain —
            // a new bridge's cell is being configured from scratch anyway, so
            // `applyContentConfiguration` has already cleared its cache.
            errorCardStates[message.id]?.reconcile(messageID: message.id, rawError: message.error,
                                                  retryAttempt: bridge.autoRetryAttempt,
                                                  processing: bridge.isActiveMessage)
            let afterShape = FooterHeightShape(bridge: bridge, message: message)
            lastFooterShapeByMessage[message.id] = afterShape
            if !isInitialBridgeSetup, afterShape != beforeShape {
                invalidateFooterHeightCaches(messageId: message.id)
                AppLogger(category: "BottomGapDiag").info(
                    "[BottomGapDiag][footer-shape] msg=\(message.id.uuidString.prefix(8)) changed "
                    + "active=\(beforeShape.isActiveMessage)→\(afterShape.isActiveMessage) "
                    + "typing=\(beforeShape.showsTypingIndicator)→\(afterShape.showsTypingIndicator) "
                    + "— footer height caches dropped")
            }
        }

        /// [T-ios-plaf-cache-footer-staleness] The bridge fields that decide
        /// whether a footer row is rendered at all, reduced to the booleans the
        /// footer body actually branches on (see `hasFooterContent`).
        private struct FooterHeightShape: Equatable {
            let isActiveMessage: Bool
            let canResume: Bool
            let showUsage: Bool
            let hasRetryRow: Bool
            let hasRetryMarker: Bool
            // [T-ios-first-block-footer-gap] The typing indicator's OTHER
            // input. This shape once tracked only `isActiveMessage`, so when
            // the indicator stopped being drawn the shape still compared EQUAL,
            // the cache was not dropped, and the footer kept the ~48pt height
            // it had measured while the indicator was on screen — a footer
            // occupying indicator-sized space with nothing in it, i.e. the
            // blank strip users reported.
            //
            // [T-ios-typing-indicator-scope] Now tracks the rendered predicate
            // itself rather than its ingredients. It toggles both ways within a
            // turn (each tool round: waiting -> producing -> waiting), and the
            // footer's height must follow every one of those edges.
            let showsTypingIndicator: Bool

            init(bridge: CellStateBridgeV2, message: ChatMessage) {
                isActiveMessage = bridge.isActiveMessage
                canResume = bridge.canResume
                showUsage = bridge.showUsage
                // Zero/non-zero only — see the note in updateBridge about the
                // per-second countdown tick.
                hasRetryRow = bridge.autoRetryAttempt != 0
                hasRetryMarker = bridge.retryMarkerVisible
                showsTypingIndicator = bridge.isActiveMessage
                    && message.shouldShowTypingIndicator
            }
        }


        private func updateLastCellBridge() {
            guard let vm else { return }
            let messages = vm.messages
            guard let lastMsg = messages.last else { return }
            if let bridge = cellBridges[lastMsg.id] {
                updateBridge(bridge, message: lastMsg, in: messages)
            }
            if messages.count >= 2 {
                let prev = messages[messages.count - 2]
                if let prevBridge = cellBridges[prev.id], prevBridge.canResume {
                    prevBridge.canResume = false
                    prevBridge.onResume = nil
                }
            }
            // Refresh the working assistant even when queued user rows follow it.
            let workingAssistant = Self.latestAssistantMessage(in: messages)
            for msg in messages where msg.role == .assistant && msg.id != lastMsg.id {
                if let b = cellBridges[msg.id],
                   b.isActiveMessage || msg.id == workingAssistant?.id {
                    updateBridge(b, message: msg, in: messages)
                }
            }
            for msg in messages where msg.role == .user {
                if let b = cellBridges[msg.id] {
                    updateBridge(b, message: msg, in: messages)
                }
            }
        }

        // MARK: - Bindings

        /// [T-ios-scrollbtn-vm-split] Re-point the coordinator at a NEW view
        /// model instance when SwiftUI hands the (reused) representable a
        /// different AIChatViewModel for the same mounted chat view. All
        /// Combine subscriptions live in bindViewModel and are keyed to the
        /// old instance — cancel them wholesale and re-subscribe, then push
        /// the current snapshot + scroll flags into the new VM so its
        /// isNearBottom/messages state reflects reality instead of the
        /// initial defaults nobody would otherwise ever update.
        func bindFileAttachmentSession(_ sessionId: String?) {
            fileAttachmentPresenter.bind(to: sessionId)
        }

        @discardableResult
        func openFileAttachments(_ attachments: [AttachmentMeta], startingAt id: UUID) -> Bool {
            guard let sessionId = vm?.sessionId else { return false }
            fileAttachmentPresenter.open(attachments, startingAt: id, sessionId: sessionId)
            return true
        }

        /// [T-queued-video-preview] Verify the live queue identity, not the
        /// recycled cell's snapshot. This is an intent bridge, not queue logic.
        @discardableResult
        func openQueuedVideo(_ attachment: InputAttachment, messageID: UUID, sessionId: String?) -> Bool {
            guard let vm, let sessionId, !sessionId.isEmpty, sessionId == vm.sessionId,
                  let message = vm.messages.first(where: { $0.id == messageID }), message.isQueued,
                  let current = message.inputAttachments.first(where: { $0.id == attachment.id }),
                  current.kind == .video, current.loadState == .ready,
                  current.cacheURL == attachment.cacheURL else {
                AppLogger(category: "QueuedVideoPreview").info("[QueuedVideoPreview] stage=stale-cell")
                return false
            }
            return fileAttachmentPresenter.openQueuedVideo(current, sessionId: sessionId)
        }

        /// Used by fallback links inside the whole-message tree. Resolve against
        /// THIS list's VM session, never a transient frontmost session.
        func openMinisURLInOwningSession(_ url: URL) -> OpenURLAction.Result {
            guard url.scheme?.lowercased() == "minis" else { return .systemAction }
            guard let sessionId = vm?.sessionId,
                  let file = resolveMinisFileURL(url: url, sessionId: sessionId) else {
                return .handled
            }
            let ext = file.pathExtension.lowercased()
            // Video is media, not a document. Without this branch the kind
            // below resolved to `.share` and iOS presented the share sheet
            // for every sent .mp4/.mov (user report 2026-10-30).
            if minisVideoExtensions.contains(ext) {
                fileAttachmentPresenter.openVideo(file)
                return .handled
            }
            let item = FileAttachmentPreviewItem(id: UUID(), title: file.lastPathComponent, localURL: file, kind: {
                if minisMarkdownExtensions.contains(ext) { return .markdown }
                if minisTextExtensions.contains(ext) { return .text }
                if minisHTMLExtensions.contains(ext) { return .html }
                if minisAudioExtensions.contains(ext) { return .audio }
                if minisDocumentExtensions.contains(ext) { return .document }
                return .share
            }())
            if item.kind == .share {
                fileAttachmentPresenter.sheet = .share(id: UUID(), url: file)
            } else if let group = FileAttachmentPreviewGroup(ownerSessionId: sessionId,
                                                              items: [item], selectedID: item.id,
                                                              excludedCount: 0) {
                fileAttachmentPresenter.sheet = .preview(group)
            }
            return .handled
        }

        func rebindViewModelIfNeeded(_ newVM: AIChatViewModel) {
            if let current = vm, current === newVM { return }
            let hadOld = vm != nil
            #if DEBUG
            ScrollMetricsRecorder.shared.record(
                kind: "rebind", a: hadOld ? 1 : 0,
                note: Self.nbDump(viewController?.collectionView))
            #endif
            AppLogger(category: "ScrollDiag").info("[ScrollDiag][rebind] coordinator vm \(hadOld ? "changed" : "was nil") → rebinding subscriptions + resyncing flags")
            subscriptions.removeAll()
            for state in errorCardStates.values { state.onHeightChange = nil }
            errorCardStates.removeAll()
            pendingErrorCardHeights.removeAll()
            errorCardHeightScheduled = false
            pendingTextLayoutItems.removeAll()
            thinkingHeightState.reset()
            thinkingShapeFlushScheduled = false
            thinkingLayoutSubs.removeAll()
            pendingStreamingLayout?.cancel()
            pendingStreamingLayout = nil
            lastMessageSub?.cancel(); lastMessageSub = nil
            lastMessageBlockCountSub?.cancel(); lastMessageBlockCountSub = nil
            lastMessageId = nil
            // A replacement VM is a new owner even when its session ID agrees.
            fileAttachmentPresenter.reset()
            toolFoldRunsByMessage.removeAll()
            toolFoldRunByFirstBlock.removeAll()
            expandedToolGroups.removeAll()
            presentedToolGroupKeys.removeAll()
            changedToolGroupItems.removeAll()
            toolFoldDeferred = false
            toolFoldSessionId = nil
            vm = newVM
            bindViewModel(newVM)
            // Re-apply from the new VM's authoritative messages (identity may
            // be equal content-wise; applySnapshot no-ops on identical ids)
            // and push the CURRENT geometry into the new VM's published flags.
            if !newVM.isLoadingSession {
                applySnapshot(messages: newVM.messages, caller: "rebind")
            }
            syncScrollFlags()
        }

        private func bindViewModel(_ vm: AIChatViewModel) {
            // 1. Messages → snapshot
            //    Skip while isLoadingSession — binding 3 handles the post-load apply.
            //    This prevents a redundant apply when $messages and $isLoadingSession
            //    dispatch to main queue in the same runloop cycle.
            vm.$messages
                .receive(on: DispatchQueue.main)
                .sink { [weak self] msgs in
                    guard let self else { return }
                    // [T-message-list-empty-on-foreground] If a load is in flight,
                    // DON'T silently drop this update — applySnapshot would no-op
                    // (it early-returns while isLoadingSession). Record it as
                    // pending so binding 3's true→false edge flushes it. Dropping
                    // it was the empty-list bug: when $messages changed during a
                    // foreground-recovery reload but binding 3's edge was collapsed
                    // by removeDuplicates (or $messages landed just after loading
                    // flipped false in the same cycle), nothing ever re-applied —
                    // the list stayed on its stale/empty snapshot while the VM
                    // (and toolbar) had the full messages.
                    if self.vm?.isLoadingSession == true {
                        self.hasPendingSnapshot = true
                        return
                    }
                    self.flushPendingSnapshotIfNeeded(caller: "bind1-messages")
                    self.applySnapshot(messages: msgs, caller: "bind1-messages")
                }
                .store(in: &subscriptions)

            // 1c. [T-ios-ui-blocks-lost-suspend-resume] Suspend-resume flush.
            //     `streamingUIUpdatesSuspended` is a plain (private(set)) var on
            //     the vm — not @Published — but every state change that clears it
            //     (scroll-settle resume, session-transition resume, the SSE final
            //     flush) runs through the vm's @Published/objectWillChange surface.
            //     We piggy-back on `vm.objectWillChange` and edge-detect the
            //     true→false transition ourselves via `lastSuspendedValue`.
            //
            //     Why this is the missing path: during a long multi-tool agent
            //     loop, blocks appended while suspended only set
            //     `hasPendingSnapshot = true` (bind4b); the stream then ends and
            //     cancels the per-message subs, and the terminal rescue at
            //     stream-end skips the flush because suspend is still true (see
            //     the "STREAM-END left pending (still suspended)" log). After that
            //     nothing re-applies — `$messages` won't fire (blocks grew, the
            //     array didn't) and the block-count sub is gone. This hook fires
            //     the instant suspend lifts. Gated on `!isProcessing` so a
            //     mid-stream resume is left to the live subscriptions / settle
            //     path; only the stranded post-stream case is rescued here.
            lastSuspendedValue = vm.streamingUIUpdatesSuspended
            suspendResumeSub = vm.objectWillChange
                .receive(on: DispatchQueue.main)
                .sink { [weak self] _ in
                    guard let self, let vm = self.vm else { return }
                    let now = vm.streamingUIUpdatesSuspended
                    let was = self.lastSuspendedValue
                    self.lastSuspendedValue = now
                    // Only act on a genuine true→false transition.
                    guard was, !now else { return }
                    // [T-ios-ui-frozen-on-tool-while-loop-runs] Flush REGARDLESS
                    // of isProcessing. The old `isProcessing == false` guard left
                    // a mid-loop foreground-resume unflushed: when the app returns
                    // to foreground (resumeAllStreamingUI clears the flag) while
                    // the agent loop is STILL running, the deferred snapshot was
                    // skipped and — because the loop never hits stream-end — the
                    // UI stayed frozen on the last-rendered tool for minutes while
                    // many loop turns ran un-rendered, until an unrelated
                    // sheetDismiss/settle happened to flush. Resume always runs
                    // foreground, so applying the snapshot here is safe.
                    guard self.hasPendingSnapshot || !self.pendingTextLayoutItems.isEmpty else { return }
                    AppLogger(category: "PendingSnap").info("[PendingSnap] suspend-resume flush applied (hasPendingSnapshot=true, isProcessing=\(vm.isProcessing))")
                    self.flushStreamingLayout()
                }
            suspendResumeSub?.store(in: &subscriptions)

            // 1c. [T-ios-ui-blocks-lost-suspend-resume] Resume hook. When the vm
            //     clears `streamingUIUpdatesSuspended` (true→false) from ANY path,
            //     rebuild a snapshot that was deferred during the suspend window.
            //     Failure chain this fixes: during a multi-tool agent loop, new
            //     blocks append while suspended → blockCountSub only sets
            //     hasPendingSnapshot=true; the stream then ends and cancels the
            //     per-message subs; the terminal rescue sees still-suspended and
            //     skips the flush; nothing else can fire it. This hook is the
            //     missing trigger when suspend finally lifts. Only flush when the
            //     loop is no longer processing (a mid-stream resume is handled by
            //     the live subscriptions / settle path).
            vm.onStreamingUIUpdatesResumed = { [weak self] in
                guard let self else { return }
                // Always main-thread: the chokepoint runs on the main actor, but
                // hop defensively so flush never races a background caller.
                let work = {
                    // [T-ios-ui-frozen-on-tool-while-loop-runs] Flush regardless
                    // of isProcessing — see the objectWillChange sub above. A
                    // foreground-resume while the loop is still running must
                    // re-apply the deferred snapshot, or the UI freezes on the
                    // last-rendered tool until an unrelated sheetDismiss/settle.
                    guard self.hasPendingSnapshot || !self.pendingTextLayoutItems.isEmpty else { return }
                    AppLogger(category: "PendingSnap").info("[PendingSnap] suspend-resume flush (hasPendingSnapshot=true, isProcessing=\(self.vm?.isProcessing == true))")
                    self.flushStreamingLayout()
                }
                if Thread.isMainThread { work() } else { DispatchQueue.main.async(execute: work) }
            }

            // 1b. Retry truncation signal — `retryFromToolBlock`'s sub-message
            //     path mutates `messages[i].blocks` in place without changing
            //     the messages array count, so `$messages` won't fire and the
            //     diffable snapshot keeps its pre-cut block identifiers.
            //     This signal forces a re-apply so stale blocks are removed.
            vm.retrySnapshotReloadSignal
                .receive(on: DispatchQueue.main)
                .sink { [weak self] in
                    guard let self, let msgs = self.vm?.messages else { return }
                    let oldCount = self.dataSource?.snapshot().itemIdentifiers.count ?? 0
                    self.applySnapshot(messages: msgs, caller: "retrySnapshotReload")
                    let newCount = self.dataSource?.snapshot().itemIdentifiers.count ?? 0
                    if newCount != oldCount {
                        let totalBlocks = msgs.reduce(0) { $0 + $1.blocks.count }
                        AppLogger(category: "BlocksLost").info("[BlocksLost] SNAPSHOT REBUILT snapshotItems \(oldCount)→\(newCount) memoryBlocks=\(totalBlocks)")
                    }
                }
                .store(in: &subscriptions)

            // 1d. [T-sheet-inset-hold]
            vm.insetHoldSignal
                .receive(on: DispatchQueue.main)
                .sink { [weak self] hold in
                    guard let self else { return }
                    // [T-sheet-close-no-jump] 面板关闭要把内边距还回去，UIKit 会
                    // 顺带调 contentOffset —— 就是"关掉后闪跳一下"。顺序很关键：
                    // 必须在放开前先记住位置，放开后立刻、下一轮、再下一轮各校一次，
                    // 把中间那一两帧的空档压掉（原来推迟 0.12s 才按，肉眼已经看见）。
                    if hold {
                        self.insetHold = true
                    } else {
                        let target = self.viewController?.collectionView?.contentOffset.y
                        self.insetHold = false
                        if let target { self.pinContentOffset(target) }
                    }
                    // [T-sheet-inset-hold-offset] 冻结内边距挡不住 UIKit 自己
                    // 因面板出现而改的 contentOffset（实测被推 ~20pt 再弹回，
                    // 150ms 内，看起来就是"点灯泡后面抖一下"）。这里在弹出前
                    // 记住位置，弹出后不久的某一刻把它按回去，只做一次。
                    // 解除冻结后不在这里重算：下一次 updateUIViewController
                    // （面板关闭触发的重绘）会用真实高度自然补上。
                    if !hold {
                        self.viewController?.collectionView?.setNeedsLayout()
                    }
                }
                .store(in: &subscriptions)

            // 2. Scroll signals
            vm.scrollToBottomSignal
                .receive(on: DispatchQueue.main)
                .sink { [weak self] in
                    guard let self, self.scrollMode == .autoScrolling else { return }
                    self.scrollToBottomNow()
                }
                .store(in: &subscriptions)

            // 2b. Force scroll
            vm.forceScrollToBottom
                .receive(on: DispatchQueue.main)
                .sink { [weak self] in
                    guard let self else { return }
                    // [T-sheet-inset-hold-offset] 面板打开期间不要执行"滚到底"。
                    // 实测点灯泡时这条指令又跑了一次：列表本来贴着底部，这一滚
                    // 就产生约 20pt 位移，看起来就是卡片后面抖一下。
                    if self.insetHold {
                        AppLogger(category: "ScrollDiag").info("[ScrollDiag][forceScrollToBottom] skipped — sheet hold active")
                        return
                    }
                    let cv = self.viewController?.collectionView
                    let layout = self.viewController?.messageListLayout
                    let cachedCount = layout?.debugCachedHeightCount ?? 0
                    let precalcCount = layout?.debugPrecalcHeightCount ?? 0
                    AppLogger(category: "ScrollDiag").info("[ScrollDiag][forceScrollToBottom] window=\(cv?.window != nil) contentSize=\(String(format: "%.0f", cv?.contentSize.height ?? 0)) bounds=\(String(format: "%.0f", cv?.bounds.height ?? 0)) adjInsetBot=\(String(format: "%.0f", cv?.adjustedContentInset.bottom ?? 0)) heightCache=\(cachedCount) precalc=\(precalcCount) visibleCells=\(cv?.visibleCells.count ?? 0)")
                    self.vm?.setStreamingUIUpdatesSuspended(false)
                    self.scrollMode = .autoScrolling
                    // Jumping to the bottom resets the up-button's turn-walk.
                    self.lastJumpedUserId = nil
                    self.scrollToBottomNow(animated: true)
                }
                .store(in: &subscriptions)

            // 2c. Up-button: walk back one user turn at a time. Browse action —
            // do NOT re-enable auto-scroll (leave scrollMode as-is so streaming
            // doesn't yank the user back down after they jump up).
            vm.forceScrollToTop
                .receive(on: DispatchQueue.main)
                .sink { [weak self] in
                    self?.scrollToPreviousUserTurn(animated: true)
                }
                .store(in: &subscriptions)

            // 3. Session load
            vm.$isLoadingSession
                .removeDuplicates()
                .dropFirst()   // skip initial false — only react to true→false after actual load
                .receive(on: DispatchQueue.main)
                .sink { [weak self] isLoading in
                    guard let self, !isLoading else { return }
                    // Switching into a session resets the up-button turn-walk.
                    self.lastJumpedUserId = nil
                    let isFirstLoad = self.previousSnapshotIds.isEmpty
                    // Only clear caches when items will actually change — prevents
                    // a duplicate dispatch from clearing caches that won't be rebuilt.
                    if let msgs = self.vm?.messages {
                        self.viewController?.messageListLayout?.clearHeightCache()
                        // [T-ios-listsessions-perf] attrStringHeightCache is
                        // deliberately NOT cleared here any more. Its key is
                        // (content, width, fontSize), so an entry from another
                        // session can only be returned for text that is
                        // byte-identical at the same width and font — in which
                        // case the height is correct by construction. Keeping
                        // it across the switch is what makes reopening a
                        // session you were just in avoid re-measuring the whole
                        // page, which is where the applySnapshot hangs were.
                        self.userBubbleHeightCache.removeAll()
                        // This is the authoritative post-load apply; it carries the
                        // latest messages, so any snapshot deferred during the load
                        // window (bind1 set hasPendingSnapshot) is now satisfied.
                        // [T-message-list-empty-on-foreground]
                        self.hasPendingSnapshot = false
                        self.applySnapshot(messages: msgs, caller: "bind3-sessionLoad")
                        if !self.pendingTextLayoutItems.isEmpty { self.flushStreamingLayout() }
                    }
                    if isFirstLoad {
                        // First load: scroll to bottom and clamp.
                        // 8s window (was 2s) so async video thumbnail
                        // generation can complete and the cell-height
                        // correction reaches the user before we release
                        // the bottom pin.
                        self.scrollMode = .autoScrolling
                        self.clampAfterSessionLoad = true
                        self.clampDeadline = Date().addingTimeInterval(8.0)
                        self.scrollToLastItem()
                        // [T-coldstart-width-purge] 首屏可能在 App 还没 active、
                        // 宽度还没定的时候就量过高度；那次自动清理会被跳过，
                        // 偏矮的高度被复用 → 消息压扁叠在一起。加载完成后
                        // 补一次强制重量，不需要用户退出重进。
                        self.scheduleColdStartRemeasure()
                    }
                    // Sync reload: keep current scroll position, just update data
                }
                .store(in: &subscriptions)

            // 4. Streaming: subscribe to last assistant message + block count changes.
            // Use the last assistant message (not msgs.last) because queued user
            // messages can be appended while an assistant is still streaming.
            vm.$messages
                .receive(on: DispatchQueue.main)
                .sink { [weak self] msgs in
                    let lastAssistant = msgs.last(where: { $0.role == .assistant })
                    self?.subscribeToLastMessage(lastAssistant)
                }
                .store(in: &subscriptions)

            // 4b. Re-subscribe when isProcessing transitions to true (retry/resume).
            // Retry reuses the existing assistant message without mutating the messages
            // array, so $messages won't fire. The block-count subscription was torn down
            // when processing stopped; re-establish it here.
            vm.$isProcessing
                .removeDuplicates()
                .filter { $0 }   // only on false → true transition
                .receive(on: DispatchQueue.main)
                .sink { [weak self] _ in
                    guard let self else { return }
                    self.lastMessageId = nil  // force re-subscribe
                    let lastAssistant = self.vm?.messages.last(where: { $0.role == .assistant })
                    self.subscribeToLastMessage(lastAssistant)
                }
                .store(in: &subscriptions)

            vm.$isProcessing
                .removeDuplicates()
                .dropFirst()
                .filter { !$0 }
                .receive(on: DispatchQueue.main)
                .sink { [weak self] _ in
                    DispatchQueue.main.async { [weak self] in
                        self?.resnapshotIfToolFoldsChanged(caller: "toolFold-turnEnd")
                    }
                }
                .store(in: &subscriptions)

            // 4d. [T-fold-at-request-end] A request of the running task ended
            //     with a reply of at least 2 lines: fold the runs before it.
            //     The only mid-task fold trigger; `receive(on:)` already moves
            //     it out of whatever apply is in progress.
            vm.toolFoldSeparatorSignal
                .receive(on: DispatchQueue.main)
                .sink { [weak self] _ in
                    self?.resnapshotIfToolFoldsChanged(caller: "toolFold-requestEnd")
                }
                .store(in: &subscriptions)

            vm.toolFoldCleanupSignal
                .receive(on: DispatchQueue.main)
                .sink { [weak self, weak vm] stopped in
                    guard let self, let vm, self.vm === vm, vm.sessionId == stopped.0,
                          vm.messages.contains(where: { $0.id == stopped.1 }) else { return }
                    self.resnapshotIfToolFoldsChanged(caller: "toolFold-cancelCleanup")
                }
                .store(in: &subscriptions)

            // 5. State changes → bridge updates
            let processingState = Publishers.CombineLatest4(
                vm.$isProcessing, vm.$autoRetryAttempt,
                vm.$autoRetryCountdown, vm.$canResume
            )
            let bridgeState = processingState.combineLatest(vm.$retryMarkerVisible)
            bridgeState
                .removeDuplicates { a, b in a.0 == b.0 && a.1 == b.1 }
                .receive(on: DispatchQueue.main)
                .sink { [weak self] _ in self?.updateLastCellBridge() }
                .store(in: &subscriptions)


            // 6. Compact finished → reconfigure all cells to update opacity/divider
            vm.$isCompacting
                .removeDuplicates()
                .dropFirst()   // skip initial value — only react to actual true→false transitions
                .receive(on: DispatchQueue.main)
                .sink { [weak self] isCompacting in
                    guard let self, !isCompacting else { return }
                    // Compact just ended — apply snapshot for new divider/removed messages,
                    // then reconfigure visible cells so opacity updates. Do NOT clear height
                    // cache — compacted messages retain their measured heights to prevent
                    // scroll jitter when scrolling back into the compacted zone.
                    if let msgs = self.vm?.messages { self.applySnapshot(messages: msgs, caller: "bind6-compact") }
                    self.reconfigureVisibleCells()
                }
                .store(in: &subscriptions)

            // 7. Font size changes
            NotificationCenter.default.publisher(for: .fontSettingsMessageBaseChanged)
                .receive(on: DispatchQueue.main)
                .sink { [weak self] _ in
                    guard let self else { return }
                    self.vm?.invalidateAttributedStringCaches()
                    self.reconfigureAllCells()
                }
                .store(in: &subscriptions)

            // 7a. Only a USER avatar change affects user-row render state.
            NotificationCenter.default.publisher(for: .soulMdChanged)
                .receive(on: DispatchQueue.main)
                .map { _ in SoulStore.cachedMetadata.userIcon }
                .prepend(SoulStore.cachedMetadata.userIcon)
                .removeDuplicates()
                .dropFirst()
                .sink { [weak self] _ in self?.refreshUserAvatarRows() }
                .store(in: &subscriptions)

            // 7b. Memory pressure — drop the measured-height LRU.
            // [T-ios-listsessions-perf] This cache now outlives session change,
            // so it needs an explicit pressure release. Dropping it is always
            // safe: every entry is a pure function of its key, so the worst
            // case is re-measuring on the next snapshot.
            NotificationCenter.default.publisher(
                for: UIApplication.didReceiveMemoryWarningNotification)
                .receive(on: DispatchQueue.main)
                .sink { [weak self] _ in
                    guard let self else { return }
                    let dropped = self.attrStringHeightCache.count
                    self.attrStringHeightCache.removeAll()
                    self.userBubbleHeightCache.removeAll()
                    if dropped > 0 {
                        self.heightCacheLogger.info("memory warning — dropped \(dropped) cached height(s)")
                    }
                }
                .store(in: &subscriptions)

            // 8a. Background entry — snapshot content length so we can detect
            //     whether significant content accumulated while backgrounded.
            NotificationCenter.default.publisher(for: UIApplication.didEnterBackgroundNotification)
                .receive(on: DispatchQueue.main)
                .sink { [weak self] _ in
                    guard let self else { return }
                    // [T-ios-bg-resume-collapse] Must be the SAME metric the
                    // foreground handler compares against (`liveContentLength`),
                    // or the delta subtracts two different quantities and the
                    // gate fires on noise / misses real growth.
                    let len = self.liveContentLength()
                    self.contentLengthAtBackground = len
                    AppLogger(category: "FGLayout").info("[FGLayout] → background, snapshotLen=\(len)")
                }
                .store(in: &subscriptions)

            // 8b. Foreground return — re-measure the visible cells whose content
            //     grew while the app was backgrounded.
            //
            // [T-ios-bg-resume-collapse] Field report 2026-08-10: "it was
            // running, I switched to another app, came back, and got this" —
            // a screenshot with the collapsed "深度思考" chip printed on top of
            // the prose. Three defects in the original handler, all of which
            // let a stale mid-stream height survive the round-trip:
            //
            //  1. It cleared only the LAYOUT's height cache and relied on
            //     `reconfigureVisibleCells` for the rest. But the CELL's own
            //     `lastComputedHeight` is checked FIRST in PLAF and is only
            //     nil'd when the provider actually re-runs — see
            //     `remeasureVisibleCells`. This is the same gap 232e4194 /
            //     9dedf0db closed for `blockContentFilledSignal`; it was never
            //     applied here.
            //  2. The `accumulated >= 200` gate. Overlap needs about ONE line
            //     of growth (~20 chars at this width) — and a tool block
            //     finishing or a thinking block collapsing changes the
            //     rendered height while adding little or no content at all.
            //     A 200-char threshold skips exactly the small deltas that
            //     still shift layout. Any change now re-measures; unchanged
            //     content still short-circuits, so a plain
            //     background/foreground with no streaming stays free.
            //  3. `lastAssistantContentLength()` measured only `messages.last`,
            //     so growth on an EARLIER still-live message (6cf9f58c's
            //     running-tool case, i.e. any multi-turn agent loop) was
            //     invisible to the delta. Now `liveContentLength()`.
            //
            // Deliberately on `willEnterForeground` rather than
            // `didBecomeActive`: this must land before the first post-resume
            // layout pass, and it touches no VM state that the
            // didBecomeActive replay owns.
            NotificationCenter.default.publisher(for: UIApplication.willEnterForegroundNotification)
                .receive(on: DispatchQueue.main)
                .sink { [weak self] _ in
                    guard let self else { return }
                    let currentLen = self.liveContentLength()
                    let bgLen = self.contentLengthAtBackground ?? currentLen
                    self.contentLengthAtBackground = nil
                    let accumulated = currentLen - bgLen
                    AppLogger(category: "FGLayout").info("[FGLayout] → foreground, bgLen=\(bgLen) currentLen=\(currentLen) accumulated=\(accumulated)")
                    // Any change at all — including a SHRINK, which a collapsed
                    // thinking block or a replaced tool placeholder produces.
                    guard accumulated != 0 else {
                        AppLogger(category: "FGLayout").info("[FGLayout] skip layout (content unchanged)")
                        return
                    }
                    // [T-ios-scenephase-active-sigkill / issue #355] Defer the
                    // re-measure by one yield instead of running it inside the
                    // notification delivery.
                    //
                    // `remeasureVisibleCells` invalidates every visible cell and
                    // re-measures it synchronously. With the text caches cold —
                    // which is the normal state after a memory warning is
                    // delivered to the suspended app, and is exactly why a
                    // healthy 18MB footprint accompanies this hang — each cell is
                    // a miss and lands on `measureAttributedStringHeight`'s
                    // near-O(n²) branch. On a CJK-heavy transcript a few such
                    // cells sum to seconds: the measured table in
                    // ChatMessageViews.swift puts 24k chars at 6.48s, and #355
                    // reported 6.3s in one uninterrupted block, then a watchdog
                    // SIGKILL.
                    //
                    // Same treatment the rest of the app's foreground-resume work
                    // already gets (MinisApp.swift scenePhase→.active,
                    // BackgroundKeepAliveManager.willEnterForeground): yielding
                    // first lets the view-graph transition settle and gives this
                    // pass its own runloop turn with a full frame budget. The
                    // `:2199` intent is preserved — it still lands before the
                    // first user-visible layout, just not inside the transition
                    // tick.
                    //
                    // The delta above is captured SYNCHRONOUSLY on purpose:
                    // `contentLengthAtBackground` is consumed here, so reading it
                    // after the yield would race a bg→fg→bg cycle that re-armed
                    // it. Only the expensive work moves.
                    Task { @MainActor in
                        await Task.yield()
                        // Re-check after the yield: a rapid fg→bg flip may have
                        // re-backgrounded us, and re-measuring while not active is
                        // both wasted and the case UIKit can apply incompletely.
                        guard UIApplication.shared.applicationState != .background else {
                            AppLogger(category: "FGLayout").info("[FGLayout] skip layout (re-backgrounded before yield)")
                            return
                        }
                        self.remeasureVisibleCells(reason: "foreground(delta=\(accumulated))")
                    }
                }
                .store(in: &subscriptions)

            vm.textBlockLayoutSignal
                .receive(on: DispatchQueue.main)
                .sink { [weak self] update in
                    guard let self else { return }
                    self.pendingTextLayoutItems.insert(.assistantBlock(update.messageId, update.blockId))
                    // Empty text -> first committed pixels changes waiting footer
                    // visibility without changing blocks.count or message identity.
                    if let vm = self.vm,
                       let message = vm.messages.first(where: { $0.id == update.messageId }),
                       let bridge = self.cellBridges[message.id] {
                        let shape = FooterHeightShape(bridge: bridge, message: message)
                        if self.lastFooterShapeByMessage[message.id] != shape {
                            self.pendingTextLayoutItems.insert(.assistantFooter(message.id))
                            self.updateBridge(bridge, message: message, in: vm.messages)
                        }
                    }
                    self.flushStreamingLayout()
                }
                .store(in: &subscriptions)

            // 9. Text block filled — reconfigure the cell so UIHostingConfiguration
            //    re-measures height after transitioning from empty to non-empty.
            vm.blockContentFilledSignal
                .receive(on: DispatchQueue.main)
                .sink { [weak self] (messageId, blockId) in
                    guard let self,
                          let ds = self.dataSource else { return }
                    let item = MessageListItem.assistantBlock(messageId, blockId)
                    var snapshot = ds.snapshot()
                    let items = snapshot.itemIdentifiers
                    guard let idx = items.firstIndex(of: item) else { return }

                    // Invalidate the height cache BEFORE reconfiguring so the
                    // layout doesn't reuse the stale empty-content height.
                    // Without this, the cell briefly keeps its ~0pt height from
                    // the empty block, causing overlap with the tool block above.
                    self.viewController?.messageListLayout?.invalidateHeight(at: idx)

                    // [T-ios-empty-block-fill-cell-cache] Clear on BOTH sides of
                    // the apply — same shape as the `.thinkingBlockToggled`
                    // handler below (see the `DispatchQueue.main.async` re-clear
                    // there). Before, so no layout pass between the
                    // `invalidateHeight` above and the provider re-run can answer
                    // from the stale cache; after, for the cases where the
                    // provider never ran (below).
                    if let cv = self.viewController?.collectionView {
                        let ip = IndexPath(item: idx, section: 0)
                        (cv.cellForItem(at: ip) as? SelfSizingCell)?.clearCachedHeight()
                    }

                    snapshot.reconfigureItems([item])
                    ds.apply(snapshot, animatingDifferences: false)

                    // Why the cell-side clear is needed at all: `SelfSizingCell`
                    // keeps its OWN `lastComputedHeight`, and since b4268586
                    // dropped that cache's 50ms bound it is reused forever while
                    // the width matches — its dedup short-circuit is the FIRST
                    // thing `preferredLayoutAttributesFitting` checks, ahead of
                    // the interaction (e9d167c2) and streaming (81e43b58) guards.
                    // A cell still holding the height it measured while this
                    // block was empty therefore keeps answering with it, and
                    // `contentView.clipsToBounds` crops the arriving text while
                    // the following blocks stack from the too-short frame — the
                    // reported tool-capsule / prose overlap.
                    //
                    // Scope honestly: the reconfigure usually fixes this by
                    // itself, since the cell provider calls
                    // `applyContentConfiguration`, which nils that cache. This
                    // second clear covers the case where the provider never ran —
                    // `configureCell`'s `.assistantBlock` branch returns early on
                    // a messageIndex / blockId miss (the SnapshotDiag MISS logs),
                    // leaving the old configuration and its height in place.
                    //
                    // Cost is a `cellForItem` lookup plus three nil writes, at
                    // most once per text block per turn: both senders gate on a
                    // `wasEmpty` edge and `block.content` is a monotonic
                    // full-text replacement, so this is one-shot per block, never
                    // per token. It cannot loop — a re-measure writes only
                    // cell-private fields and two unobserved layout dictionaries,
                    // and nothing on that path can re-emit this signal.
                    if let cv = self.viewController?.collectionView {
                        let ip = IndexPath(item: idx, section: 0)
                        (cv.cellForItem(at: ip) as? SelfSizingCell)?.clearCachedHeight()
                    }

                }
                .store(in: &subscriptions)

            // Re-snapshot when toggleUsage inserts/removes a footer cell.
            //
            // [T-ios-plaf-cache-footer-staleness] `applySnapshot` alone is only
            // enough when the toggle INSERTS or REMOVES the footer — diffable
            // re-runs the cell provider (and so `applyContentConfiguration`,
            // which nils the height cache) for inserted/moved items only. When
            // the footer cell ALREADY exists — the common case, since
            // `needsFooter` is true for every last assistant message — the item
            // identifier is unchanged, the diff is empty, and UIKit never
            // touches the cell: no prepareForReuse, no applyContentConfiguration,
            // no clearCachedHeight. The SwiftUI body still re-renders (showUsage
            // is @Published) so the content grows, but
            // `preferredLayoutAttributesFitting` keeps returning the cached
            // height and `contentView.clipsToBounds` crops the usage row.
            //
            // Before b4268586 the 50ms bound on that cache healed this within a
            // frame or two; with the bound gone it is permanent. So invalidate
            // the footer cells explicitly here, mirroring the
            // `.thinkingBlockToggled` handler below.
            NotificationCenter.default.publisher(for: .messageListNeedsResnapshot)
                .receive(on: DispatchQueue.main)
                .sink { [weak self] _ in
                    guard let self, let vm = self.vm else { return }
                    let detailsEnabled = ToolDetailsDisplayPolicy.isEnabled
                    if self.toolDetailsDisplayEnabled != detailsEnabled {
                        self.toolDetailsDisplayEnabled = detailsEnabled
                        self.invalidateToolDetailHeightCaches()
                    }
                    self.invalidateFooterHeightCaches()
                    self.applySnapshot(messages: vm.messages)
                }
                .store(in: &subscriptions)
        }

        // MARK: - Footer height invalidation

        /// [T-ios-plaf-cache-footer-staleness] Drop the cached height of every
        /// VISIBLE assistant-footer cell, both cell-side and layout-side.
        ///
        /// Needed because the footer's height is driven by `@Published` state on
        /// `CellStateBridgeV2` (`showUsage`, `isActiveMessage`, `canResume`,
        /// the auto-retry fields) rather than by the message content that forms
        /// the diffable item identity. Those flips re-render the SwiftUI body
        /// in place without changing the snapshot, so nothing on the normal
        /// invalidation path (applyContentConfiguration / prepareForReuse) ever
        /// runs and `SelfSizingCell`'s now-unbounded height cache goes stale.
        ///
        /// Deliberately scoped to `visibleCells`: an off-screen footer will be
        /// configured from scratch when it scrolls back in (cell provider →
        /// applyContentConfiguration), so it needs nothing here.
        ///
        /// `messageId == nil` invalidates every visible footer; passing an id
        /// narrows it to that message's footer.
        private func invalidateFooterHeightCaches(messageId: UUID? = nil) {
            guard let cv = viewController?.collectionView,
                  let layout = viewController?.messageListLayout,
                  let ds = dataSource else { return }
            let items = ds.snapshot().itemIdentifiers
            for (i, item) in items.enumerated() {
                guard case .assistantFooter(let mid) = item else { continue }
                if let messageId, mid != messageId { continue }
                let ip = IndexPath(item: i, section: 0)
                let cellForFooter = cv.cellForItem(at: ip) as? SelfSizingCell

                // [T-ios-footer-extra-gap] DEFENSIVE, not a root-cause fix.
                //
                // `invalidateHeight` needs no cell, so it should not sit behind
                // the cell lookup — the old `guard let cell … else { continue }`
                // skipped the layout-side invalidate whenever the footer was not
                // currently realised. Field logs (2026-08-10 09:30:06, idx=179)
                // confirm that branch does fire, though in that instance nothing
                // was cached and the skip was harmless.
                //
                // Kept separate deliberately: the cell clear still requires a
                // cell, the layout invalidate no longer does. This closes the
                // asymmetry without claiming it explains the reported gap.
                cellForFooter?.clearCachedHeight()
                layout.invalidateHeight(at: i)
            }
        }

        /// A preference flip changes the tool's real geometry. Drop BOTH the
        /// realised cell cache and layout cache before the new snapshot, not
        /// just the footer caches. Off-screen tools are invalidated as well.
        private func invalidateToolDetailHeightCaches() {
            guard let vm, let cv = viewController?.collectionView,
                  let layout = viewController?.messageListLayout,
                  let ds = dataSource else { return }
            var messagesByID: [UUID: ChatMessage] = [:]
            for message in vm.messages { messagesByID[message.id] = message }
            for (i, item) in ds.snapshot().itemIdentifiers.enumerated() {
                switch item {
                case .assistantBlock(let mid, let bid):
                    guard let block = messagesByID[mid]?.blocks.first(where: { $0.id == bid }),
                          block.kind.isToolKind else { continue }
                case .toolCallGroup: continue
                default: continue
                }
                let cell = cv.cellForItem(at: IndexPath(item: i, section: 0)) as? SelfSizingCell
                cell?.clearCachedHeight()
                layout.invalidateHeight(at: i)
            }
        }

        // MARK: - Content Length Helper

        /// Total character count across all blocks of the last assistant message.
        private func lastAssistantContentLength() -> Int {
            guard let msg = vm?.messages.last(where: { $0.role == .assistant }) else { return 0 }
            return msg.blocks.reduce(0) { $0 + $1.content.count }
        }

        /// [T-ios-bg-resume-collapse] Total content length across EVERY message
        /// that can still be growing, not just `messages.last`.
        ///
        /// The background/foreground gate used to measure only the last
        /// assistant message. But `liveAssistantMessageIds` (6cf9f58c)
        /// established that an EARLIER assistant turn keeps receiving output
        /// through a running/streaming tool block while a newer turn streams —
        /// growth on such a message contributed 0 to the delta, so the gate
        /// concluded "nothing changed" and skipped the re-measure for exactly
        /// the multi-turn agent loop this bug is reported against.
        private func liveContentLength() -> Int {
            guard let vm else { return 0 }
            let msgs = vm.messages
            let liveIds = Self.liveAssistantMessageIds(messages: msgs,
                                                       isProcessing: vm.isProcessing)
            // When the loop is not processing, `liveIds` is empty by design;
            // fall back to the last assistant message so a turn that ENDED
            // while backgrounded (the SIGKILL / detached-loop case) is still
            // compared against something meaningful.
            let considered = liveIds.isEmpty
                ? msgs.last(where: { $0.role == .assistant }).map { [$0] } ?? []
                : msgs.filter { liveIds.contains($0.id) }
            return considered.reduce(0) { acc, m in
                acc + m.displayBlocks.reduce(0) { $0 + $1.content.count }
            }
        }

        /// [T-ios-bg-resume-collapse] Re-measure every visible cell from
        /// scratch: drop BOTH height layers, then reconfigure.
        ///
        /// Clearing the layout's index cache alone is not enough, and this is
        /// the defect the field report ("run a loop, switch away, come back →
        /// blocks printed on top of each other") lands on. `SelfSizingCell`
        /// keeps its OWN `lastComputedHeight`, and since b4268586 dropped that
        /// cache's 50ms bound it is reused forever while the width matches —
        /// its dedup short-circuit is the FIRST thing
        /// `preferredLayoutAttributesFitting` checks, ahead of the layout's
        /// caches and of the interaction/streaming guards. A cell that
        /// measured mid-stream before the app was backgrounded therefore keeps
        /// answering with that too-short height after the content grew, so
        /// `prepare()` stacks every following cell from it (the overlap) and
        /// `contentView.clipsToBounds` crops the cell's own text (the
        /// "cut off at the bottom").
        ///
        /// `reconfigureItems` does NOT reliably fix this by itself: it only
        /// nils the cell cache when the provider actually re-runs, and
        /// `configureCell`'s `.assistantBlock` branch returns early on a
        /// messageIndex / blockId miss — the same escape hatch documented on
        /// the `blockContentFilledSignal` handler. Clearing explicitly on both
        /// sides of the apply covers the provider-never-ran case.
        ///
        /// Scope: VISIBLE cells only (FB13213926 discipline — every entry into
        /// the hosting graph is a crash surface, so no whole-list sweep), and
        /// only on an actual foreground/resume edge, i.e. at most once per
        /// background round-trip. Off-screen cells are re-measured when they
        /// scroll in, because their layout entry was invalidated too.
        private func remeasureVisibleCells(reason: String) {
            guard let cv = viewController?.collectionView,
                  let layout = viewController?.messageListLayout else { return }
            let visible = cv.indexPathsForVisibleItems
            for ip in visible {
                layout.invalidateHeight(at: ip.item)
                (cv.cellForItem(at: ip) as? SelfSizingCell)?.clearCachedHeight()
            }
            layout.invalidateLayout()
            reconfigureVisibleCells()
            // Second clear, after the reconfigure has propagated — the mirror
            // of the `blockContentFilledSignal` handler's both-sides clear.
            for ip in cv.indexPathsForVisibleItems {
                (cv.cellForItem(at: ip) as? SelfSizingCell)?.clearCachedHeight()
            }
            AppLogger(category: "FGLayout").info(
                "[FGLayout] remeasure reason=\(reason) visibleCells=\(visible.count)")
        }

        // MARK: - Streaming Subscription

        private func subscribeToLastMessage(_ message: ChatMessage?) {
            guard let message, message.id != lastMessageId else { return }
            lastMessageId = message.id
            lastMessageSub?.cancel()
            lastMessageBlockCountSub?.cancel()

            guard vm?.isProcessing == true else { return }

            // Watch objectWillChange for content updates (text streaming)
            lastMessageSub = message.objectWillChange
                .receive(on: DispatchQueue.main)
                .sink { [weak self, weak message] _ in
                    guard let self else { return }
                    guard self.vm?.isProcessing == true else {
                        // [DIAG-SUB-END] Streaming ended — this is the last
                        // objectWillChange notification. Cancel subs and do final flush.
                        // If flushStreamingLayout() is throttled here, the pending
                        // work item fires later but no more objectWillChange comes,
                        // so it's the very last chance to invalidate layout.
                        AppLogger(category: "StreamDiag").info("[StreamSub] END — isProcessing=false, cancelling subs, final flush. pendingLayout=\(self.pendingStreamingLayout != nil) tracking=\(self.viewController?.collectionView?.isTracking ?? false) decel=\(self.viewController?.collectionView?.isDecelerating ?? false)")
                        self.lastMessageSub?.cancel()
                        self.lastMessageSub = nil
                        self.lastMessageBlockCountSub?.cancel()
                        self.lastMessageBlockCountSub = nil
                        self.flushStreamingLayout()
                        // [T-ios-tooluibatch-stuck-pending-snapshot] Terminal
                        // rescue for a snapshot deferred during a streaming-UI
                        // suspend window. While `streamingUIUpdatesSuspended` was
                        // true, the blocks.count sub (bind4b) only set
                        // `hasPendingSnapshot = true` without rebuilding the
                        // diffable snapshot, so blocks added during the suspend
                        // (e.g. tools 63–80 of a long agent loop) had no cells.
                        // flushStreamingLayout() above tries to flush it, but if
                        // it is still throttled (its trailing work item) OR the
                        // suspend overlapped this terminal tick, the pending
                        // snapshot could be stranded forever once these subs are
                        // cancelled (no further objectWillChange will arrive).
                        // Force one direct flush here — this fires exactly once
                        // at stream end, so there is no per-tick / large-data
                        // cost, and applySnapshot rebuilds from the authoritative
                        // current `messages`, so no row mix-up. No-op unless a
                        // snapshot is actually pending. Gated on NOT-suspended:
                        // applying a snapshot during an active session-transition
                        // suspend is exactly what the suspend guards against, so
                        // if we're still suspended we leave `hasPendingSnapshot`
                        // set for the resume path / next $messages apply to clear.
                        AppLogger(category: "PendingSnap").info("[PendingSnap] STREAM-END terminal rescue check — hasPendingSnapshot=\(self.hasPendingSnapshot) suspended=\(self.vm?.streamingUIUpdatesSuspended == true)")
                        if self.hasPendingSnapshot, self.vm?.streamingUIUpdatesSuspended != true {
                            self.flushPendingSnapshotIfNeeded(caller: "stream-end")
                        } else if self.hasPendingSnapshot {
                            // Still suspended at stream-end: cannot safely apply here.
                            // Left for the resume path; flag it so the freeze is traceable.
                            // [T-ios-scroll-suspend-leak] This is the key symptom line:
                            // content is written to DB but the UI is waiting on a
                            // suspend that must be released (scroll settle / foreground
                            // return / the new openSession clear) before it flushes.
                            AppLogger(category: "PendingSnap").warning("[PendingSnap] ⚠️ STREAM-END left pending (still suspended) — content in DB, UI frozen until suspend-resume (or next openSession clears it)")
                        }
                        return
                    }
                    self.flushStreamingLayout()
                }

            // Watch blocks.count → rebuild snapshot when new blocks appear
            lastMessageBlockCountSub = message.$blocks
                .map(\.count)
                .removeDuplicates()
                .receive(on: DispatchQueue.main)
                .dropFirst()
                .sink { [weak self] count in
                    guard let self, let msgs = self.vm?.messages else { return }
                    if self.vm?.streamingUIUpdatesSuspended == true {
                        // [PendingSnap] Deferring snapshot rebuild while suspended;
                        // blocks added now (count) won't get cells until a flush.
                        AppLogger(category: "PendingSnap").info("[PendingSnap] DEFER blockCount=\(count) — suspended, set hasPendingSnapshot=true (was \(self.hasPendingSnapshot))")
                        self.hasPendingSnapshot = true
                        return
                    }
                    self.applySnapshot(messages: msgs, caller: "bind4b-blockCount")
                }
        }

        /// Flush any snapshot that was deferred while streaming UI updates were suspended.
        // fileprivate so updateUIViewController (struct, same file) can use it as
        // a backstop flush. [T-message-list-empty-on-foreground]
        fileprivate func flushPendingSnapshotIfNeeded(caller: String = "?") {
            guard hasPendingSnapshot else { return }
            guard vm?.isLoadingSession == false, vm?.streamingUIUpdatesSuspended == false else { return }
            hasPendingSnapshot = false
            let blocks = vm?.messages.last(where: { $0.role == .assistant })?.blocks.count ?? -1
            // [T-ios-scroll-suspend-leak] Include blockCount + isProcessing so a
            // FLUSH can be matched against the DEFER that queued it — a DEFER with
            // no corresponding FLUSH (see the [SessionLoad] stale-suspend clear) is
            // the leak signature.
            AppLogger(category: "PendingSnap").info("[PendingSnap] FLUSH caller=\(caller) blockCount=\(blocks) isProcessing=\(vm?.isProcessing == true) — applying deferred snapshot")
            if let msgs = vm?.messages { applySnapshot(messages: msgs, caller: "flushPending(\(caller))") }
        }

        // Identity-based: queued rows and snapshot inserts must not redirect a
        // pending text update to whichever cell later occupies the old index.
        private var pendingTextLayoutItems = Set<MessageListItem>()
        private var thinkingLayoutSubs: [MessageListItem: AnyCancellable] = [:]
        private var thinkingHeightState = ThinkingHeightReleaseState<MessageListItem>()
        private var thinkingShapeFlushScheduled = false

        /// [T-ask-card-answer-height] 问答卡答完之后内容会缩成一小块，但列表里那一行
        /// 的高度是"答题前"量出来的大值，没人通知它重算 —— 卡片周围就留出上下空白，
        /// 而且没有下文时一直留着。这里在卡片内容（含 status/answers）变化时，直接把
        /// 那一行的高度作废重量，并且不走流式文本的节流/挂起路径。
        private var questionCardLayoutSubs: [MessageListItem: AnyCancellable] = [:]

        private func syncQuestionCardLayoutSubscriptions(_ messages: [ChatMessage]) {
            let blocks = messages.flatMap { message in
                message.blocks.filter { $0.kind == .questionCard }.map { (message.id, $0) }
            }
            let items = Set(blocks.map { MessageListItem.assistantBlock($0.0, $0.1.id) })
            questionCardLayoutSubs = questionCardLayoutSubs.filter { items.contains($0.key) }
            for (mid, block) in blocks {
                let item = MessageListItem.assistantBlock(mid, block.id)
                guard questionCardLayoutSubs[item] == nil else { continue }
                questionCardLayoutSubs[item] = block.$content
                    .removeDuplicates()
                    .receive(on: DispatchQueue.main)
                    .sink { [weak self] _ in
                        self?.invalidateQuestionCardRow(item)
                    }
            }
        }

        private func invalidateQuestionCardRow(_ item: MessageListItem) {
            // [T-ask-card-answer-height-2] 只作废一次不够。
            //
            // block.content 是在同一拍里改的，而 SwiftUI 把新的卡片内容排进
            // 宿主视图是**下一拍**的事。于是这次 invalidateLayout 立刻重新测量
            // 到的还是「答题前」那张大卡片，量出来的高度带着旧内容键（内容已经
            // 变了，键也变了）被记进 memo —— 从此再也纠正不过来：上下各留一大块
            // 空白，没有下文就永远留着（用户 2026-10-27 截图）。
            //
            // 所以连着作废三拍：这一拍、下一拍、再下一拍。等 SwiftUI 真正把
            // 缩小的内容排上去之后，那一次测量才是对的。
            invalidateQuestionCardRowNow(item)
            DispatchQueue.main.async { [weak self] in
                self?.invalidateQuestionCardRowNow(item)
                DispatchQueue.main.async { [weak self] in
                    self?.invalidateQuestionCardRowNow(item)
                }
            }
        }

        /// 作废某条消息的全部行（表头 / 每个块 / 表尾），用于"某一块内容收缩后
        /// 兄弟行高度也跟着失真"的场景。
        private func invalidateAllRows(ofMessage mid: UUID, excluding skip: IndexPath) {
            guard let cv = viewController?.collectionView,
                  let layout = viewController?.messageListLayout,
                  let ds = dataSource else { return }
            let total = cv.numberOfItems(inSection: 0)
            guard total > 0 else { return }
            for i in 0..<total {
                let ip = IndexPath(item: i, section: 0)
                if ip == skip { continue }
                guard let item = ds.itemIdentifier(for: ip),
                      Self.messageId(of: item) == mid else { continue }
                (cv.cellForItem(at: ip) as? SelfSizingCell)?.clearCachedHeight()
                layout.invalidateHeight(at: i, discardPrecalc: true)
                if case .assistantBlock(let m, let b) = item {
                    layout.invalidateBlockMemos(messageId: m, blockId: b)
                }
            }
        }

        private func invalidateQuestionCardRowNow(_ item: MessageListItem) {
            guard let cv = viewController?.collectionView,
                  let layout = viewController?.messageListLayout,
                  let ds = dataSource,
                  let ip = ds.indexPath(for: item) else { return }
            // [T-ask-card-blank-neighbour] 真机日志（2026-10-27 14:17）显示：
            // 卡片自己那一行在答题后是 84pt（正确），可卡片上下仍然各空一大块。
            // 说明留白不在卡片这一行，而在**同一条助手消息里的兄弟行**——思考块
            // 或空文本块在被卡片“接管”后缩了，但没人告诉它们重量。所以答题后
            // 把整条消息的所有行一起作废重算，而不是只作废卡片那一行。
            if let mid = Self.messageId(of: item) {
                invalidateAllRows(ofMessage: mid, excluding: ip)
            }
            // [T-ask-card-answer-height] 只"通知高度作废"不够：cell 自己缓存了
            // 上一版高度，UIKit 会继续按它排版，于是答完的卡片上下留着空白，
            // 只有退出会话（整表重新测量）才恢复。这里直接让该行失效并重建。
            performHostingHeightChange {
                (cv.cellForItem(at: ip) as? SelfSizingCell)?.clearCachedHeight()
                layout.invalidateHeight(at: ip.item, discardPrecalc: true)
                if case .assistantBlock(let mid, let bid) = item {
                    layout.invalidateBlockMemos(messageId: mid, blockId: bid)
                }
                layout.invalidateLayout()
                let h = layout.cachedHeight(at: ip.item).map { String(format: "%.0f", $0) } ?? "nil"
                AppLogger(category: "AskCard").info("[AskCard] row height invalidated idx=\(ip.item) cached=\(h) now=\(String(format: "%.0f", cv.layoutAttributesForItem(at: ip)?.frame.height ?? -1))")
            }
        }

        private func syncThinkingLayoutSubscriptions(_ messages: [ChatMessage]) {
            let blocks = messages.flatMap { message in
                message.blocks.filter { $0.kind == .thinking }.map { (message.id, $0) }
            }
            let items = Set(blocks.map { MessageListItem.assistantBlock($0.0, $0.1.id) })
            thinkingLayoutSubs = thinkingLayoutSubs.filter { items.contains($0.key) }
            thinkingHeightState.retain(items)
            for (mid, block) in blocks {
                let item = MessageListItem.assistantBlock(mid, block.id)
                thinkingHeightState.register(item, expanded: block.isThinkingExpanded)
                guard thinkingLayoutSubs[item] == nil else { continue }
                // Keep content batching, but separate DISCRETE shape changes from
                // the 3s reading-history throttle. Read after @Published willSet.
                thinkingLayoutSubs[item] = Publishers.Merge(
                    block.$content.dropFirst().map { _ in false },
                    block.$isThinkingExpanded.removeDuplicates().dropFirst().map { _ in true }
                )
                    .receive(on: DispatchQueue.main)
                    .sink { [weak self, weak block] shape in
                        guard let self, let block else { return }
                        if shape {
                            self.recordThinkingShape(item, expanded: block.isThinkingExpanded)
                        } else {
                            self.pendingTextLayoutItems.insert(item)
                            self.flushStreamingLayout()
                        }
                    }
            }
        }

        private func recordThinkingShape(_ item: MessageListItem, expanded: Bool) {
            guard thinkingHeightState.record(item, expanded: expanded) else { return }
            // One runloop coalescer for model and legacy notification callers.
            // It does NOT reinstall roots or enter the streaming text throttle.
            guard !thinkingShapeFlushScheduled else { return }
            thinkingShapeFlushScheduled = true
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.thinkingShapeFlushScheduled = false
                self.flushThinkingShapeChanges()
            }
        }

        private func forEachIOS15Host(in view: UIView, _ action: (IOS15HostingHeightResettable) -> Void) {
            if let host = view as? IOS15HostingHeightResettable { action(host); return }
            for child in view.subviews { forEachIOS15Host(in: child, action) }
        }

        /// Only one offset owner: suppress layout/KVO adjustments while measuring,
        /// then restore one stable item's screen Y (or the pinned bottom).
        private func performHostingHeightChange(preserveVisibleAnchor: Bool = false, animated: Bool = false,
                                                _ updates: () -> Void) {
            guard let cv = viewController?.collectionView,
                  let layout = viewController?.messageListLayout, !isFlushing else { updates(); return }
            let savedOffset = cv.contentOffset.y
            let anchorIP = cv.indexPathsForVisibleItems.sorted().first
            let anchorItem = anchorIP.flatMap { dataSource?.itemIdentifier(for: $0) }
            let beforeY = anchorIP.flatMap { cv.layoutAttributesForItem(at: $0)?.frame.minY }
            let wasSuppressed = layout.suppressContentOffsetAdjustment
            isFlushing = true
            layout.suppressContentOffsetAdjustment = true
            defer { layout.suppressContentOffsetAdjustment = wasSuppressed; isFlushing = false }
            // Preserve the existing transaction for all other callers. Error-card
            // taps animate only the affected layout, never force a bottom jump.
            let finishLayout = { [self] in
                cv.layoutIfNeeded()
                let postIP = anchorItem.flatMap { dataSource?.indexPath(for: $0) }
                let afterY = postIP.flatMap { cv.layoutAttributesForItem(at: $0)?.frame.minY }
                let maxY = max(-cv.adjustedContentInset.top,
                    cv.contentSize.height - cv.bounds.height + cv.adjustedContentInset.bottom)
                let target: CGFloat
                if !preserveVisibleAnchor && scrollMode == .autoScrolling { target = maxY }
                else { target = savedOffset + ((afterY ?? beforeY ?? 0) - (beforeY ?? 0)) }
                cv.setContentOffset(CGPoint(x: cv.contentOffset.x,
                    y: min(maxY, max(-cv.adjustedContentInset.top, target))), animated: false)
            }
            if animated && !UIAccessibility.isReduceMotionEnabled {
                updates()
                UIView.animate(withDuration: 0.2, delay: 0,
                               options: [.beginFromCurrentState, .allowUserInteraction], animations: finishLayout)
            } else {
                UIView.performWithoutAnimation { updates(); finishLayout() }
            }
        }

        private func flushThinkingShapeChanges() {
            // Share all existing idle/scroll-settle consumers; a card tap is not
            // streaming text and must not get stranded behind the 3s throttle.
            flushErrorCardHeights()
            // [T-thinking-collapse-blank] A thinking block's expand/collapse is a
            // DISCRETE shape change, not a streaming text update: it happens once
            // per turn, so it must not wait on `streamingUIUpdatesSuspended`
            // (that flag pauses continuous re-layout while the user scrolls, and
            // it is only cleared by the NEXT gesture). Gate on it and the row
            // keeps its expanded height after the text is hidden — the reported
            // "collapsed card leaves a blank block until the next message lands".
            // Gesture/layout guards below still apply, so no mid-drag relayout.
            guard vm?.isLoadingSession == false,
                  let cv = viewController?.collectionView, !cv.isTracking,
                  !cv.isDragging, !cv.isDecelerating,
                  let layout = viewController?.messageListLayout, !layout.deferSelfSizing,
                  let ds = dataSource, !thinkingHeightState.pendingItems.isEmpty else { return }
            var completed = Set<MessageListItem>()
            var unhosted = [MessageListItem]()
            for item in thinkingHeightState.pendingItems {
                guard let ip = ds.indexPath(for: item),
                      let expanded = thinkingHeightState.pendingExpansion(for: item) else { continue }
                var hasHost = false
                if let cell = cv.cellForItem(at: ip) as? SelfSizingCell {
                    forEachIOS15Host(in: cell.contentView) { host in
                        hasHost = true
                        host.noteIOS15HostingContentShape(AnyHashable(expanded))
                        host.consumeIOS15PendingStableShrink()
                    }
                }
                // A visible host owns all its cache eviction after fresh natural
                // geometry, never clear it here and then again in publication.
                if !hasHost { unhosted.append(item) }
                completed.insert(item)
            }
            if !unhosted.isEmpty {
                performHostingHeightChange {
                    for item in unhosted {
                        guard let ip = ds.indexPath(for: item) else { continue }
                        (cv.cellForItem(at: ip) as? SelfSizingCell)?.clearCachedHeight()
                        layout.invalidateHeight(at: ip.item, discardPrecalc: true)
                        if case .assistantBlock(let mid, let bid) = item {
                            layout.invalidateBlockMemos(messageId: mid, blockId: bid)
                        }
                    }
                    layout.invalidateLayout()
                }
            }
            thinkingHeightState.complete(completed)
        }

        private func flushStreamingLayout() {
            guard let vm, !vm.isLoadingSession, !vm.streamingUIUpdatesSuspended else { return }
            flushThinkingShapeChanges()
            // Check if a deferred snapshot can now be applied (sheet dismissed).
            flushPendingSnapshotIfNeeded(caller: "flushStreamingLayout")

            guard let cv = viewController?.collectionView,
                  let layout = viewController?.messageListLayout else { return }

            // Adaptive throttle: 100ms when auto-scrolling (user watching),
            // 3s when user has scrolled away (reading earlier content).
            let interval: TimeInterval = scrollMode == .autoScrolling ? 0.1 : 3.0
            let now = Date()
            if now.timeIntervalSince(lastStreamingLayoutTime) < interval {
                // Schedule a trailing fire so the final update isn't lost.
                if pendingStreamingLayout == nil {
                    let work = DispatchWorkItem { [weak self] in
                        self?.pendingStreamingLayout = nil
                        self?.doFlushStreamingLayout()
                    }
                    pendingStreamingLayout = work
                    DispatchQueue.main.asyncAfter(deadline: .now() + interval, execute: work)
                }
                return
            }
            pendingStreamingLayout?.cancel()
            pendingStreamingLayout = nil
            doFlushStreamingLayout()
        }

        /// Actually perform the streaming layout flush + scroll.
        private func doFlushStreamingLayout() {
            guard let vm, !vm.isLoadingSession, !vm.streamingUIUpdatesSuspended else { return }
            flushThinkingShapeChanges()
            lastStreamingLayoutTime = Date()
            guard let layout = viewController?.messageListLayout else { return }
            // A block's @Published content does not publish on ChatMessage.
            // Rebuild estimates on committed batches, not just blocks.count or
            // array changes. Keep dirty identities while suspended; resume will
            // drain them even if processing has already ended.
            if !pendingTextLayoutItems.isEmpty, let ds = dataSource {
                let dirty = pendingTextLayoutItems.filter { item in
                    switch item {
                    case .assistantBlock(let mid, let bid):
                        return vm.messages.contains { $0.id == mid && $0.blocks.contains { $0.id == bid } }
                    case .assistantFooter(let mid):
                        return vm.messages.contains { $0.id == mid && $0.role == .assistant }
                    default: return false
                    }
                }
                pendingTextLayoutItems = dirty
                for item in dirty {
                    guard let ip = ds.indexPath(for: item) else { continue }
                    layout.invalidateHeight(at: ip.item, discardPrecalc: true)
                    if case .assistantBlock(let mid, let bid) = item {
                        layout.invalidateBlockMemos(messageId: mid, blockId: bid)
                    }
                    (viewController?.collectionView?.cellForItem(at: ip) as? SelfSizingCell)?.clearCachedHeight()
                }
                applySnapshot(messages: vm.messages, caller: "text-batch")
                // Also reconfigure at stream end: live ranges have now cleared,
                // so the final cell must measure from the complete attributed text.
                var snapshot = ds.snapshot()
                let present = Set(snapshot.itemIdentifiers)
                let changed = dirty.filter { present.contains($0) }
                pendingTextLayoutItems.subtract(changed)
                if !changed.isEmpty {
                    snapshot.reconfigureItems(Array(changed))
                    ds.apply(snapshot, animatingDifferences: false)
                }
                AppLogger(category: "StreamLayout").info("[V64R-TEXT-BATCH] refreshed=\(changed.count) processing=\(vm.isProcessing)")
            }
            // Always invalidate layout — even during scrolling. The layout's
            // invalidationContext already skips contentOffsetAdjustment when
            // isTracking/isDecelerating, so this won't cause scroll jitter.
            // Skipping invalidation entirely caused text blocks that transitioned
            // from empty to non-empty (via streaming bypass) to stay at ~0 height.
            layout.invalidateLayout()

            if scrollMode == .autoScrolling {
                scheduleCoalescedScroll()
            }
        }

        /// Coalesce rapid scroll signals into a single scroll action.
        /// Uses a short 80ms delay — just enough to batch multiple near-simultaneous
        /// signals without noticeable visual lag during streaming.
        private func scheduleCoalescedScroll() {
            pendingScrollWork?.cancel()
            let work = DispatchWorkItem { [weak self] in
                guard let self else { return }
                let isTracking = self.viewController?.collectionView?.isTracking ?? false
                if self.scrollMode != .autoScrolling || isTracking { return }
                self.scrollToBottomNow()
            }
            pendingScrollWork = work
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.08, execute: work)
        }

        // MARK: - Snapshot

        /// When a snapshot is deferred (e.g. streaming UI updates suspended),
        /// set to true so we know to re-apply later.
        private var hasPendingSnapshot: Bool = false

        /// [T-messagelist-snapshot-unique-ids] `items` with every repeat of an
        /// identifier removed (first occurrence wins). Returns the input
        /// untouched in the normal, duplicate-free case.
        static func uniqueItems(_ items: [MessageListItem], caller: String) -> [MessageListItem] {
            var seen = Set<MessageListItem>()
            seen.reserveCapacity(items.count)
            var dropped: [MessageListItem] = []
            let unique = items.filter { item in
                if seen.insert(item).inserted { return true }
                dropped.append(item)
                return false
            }
            guard !dropped.isEmpty else { return items }
            AppLogger(category: "SnapshotDiag").error("[SnapshotDiag] dropped \(dropped.count) duplicate item id(s) before apply (caller=\(caller)) first=\(dropped[0])")
            return unique
        }

        private func applySnapshot(messages rawMessages: [ChatMessage], caller: String = "?") {
            guard let vm, !vm.isLoadingSession else { return }

            // [T-bridge-message-ui-leak] Single UI-collection sink for EVERY
            // path that pushes messages to the list (loadSession, live inject,
            // compact rebuild, snapshot reload, rebind…). Filter the internal
            // role-alternation bridge (#579) here so it can never surface as a
            // chat bubble regardless of which path produced it — replacing the
            // former reliance on a single filter inside loadSession, which other
            // rebuild paths bypassed (the leak seen 2026-07-24).
            let messages = rawMessages.contains(where: { $0.isInternalBridge })
                ? rawMessages.filter { !$0.isInternalBridge }
                : rawMessages
            // [T-subagent-callback-visible] Every sub agent callback renders,
            // progress and final alike.
            //
            // There used to be a dedup here ([T-agent-callback-dedup]): a final
            // report was hidden whenever the parent still held the delegate
            // block for that child, since the block already shows status, tier,
            // elapsed and opens the same detail. That was defensible on its own
            // terms and still left the transcript with no record that the sub
            // agent reported back AT ALL — and the block quietly changing state
            // is not the same as seeing the hand-off happen where it happened,
            // in order, among the other turns. Progress reports were exempted
            // first (they were invisible for minutes at a time); the final
            // report now follows for the same reason.
            //
            // The scan that built the child-id set went with it: it walked
            // every message and every block on each snapshot, and nothing reads
            // the result any more.

            // Content changed (new/removed messages) — the up-button's turn-walk
            // anchor may no longer line up, so restart it on the next tap.
            lastJumpedUserId = nil

            // Subscribe to thinking block toggle notifications (once)
            if attachmentSizeChangedSub == nil {
                attachmentSizeChangedSub = NotificationCenter.default.publisher(for: .minisAttachmentSizeChanged)
                    .receive(on: DispatchQueue.main)
                    .sink { [weak self] notification in
                        // [T-ios-image-squish-probe §2] Coalesce a same-tick
                        // burst into ONE refresh pass. A six-image message now
                        // fires up to 12 of these (header probe + decode
                        // completion per image), and the handler below is a
                        // full-list invalidate + reconfigureItems — running it
                        // per notification is 12 back-to-back relayout storms.
                        // Notifications already arrive on main; the pending
                        // flag folds every arrival within the current runloop
                        // tick into the single async pass scheduled below.
                        guard let self else { return }
                        self.pendingAttachmentSizeUrls.append((notification.object as? String) ?? "<nil>")
                        guard !self.attachmentSizeRefreshScheduled else { return }
                        self.attachmentSizeRefreshScheduled = true
                        DispatchQueue.main.async { [weak self] in
                            guard let self else { return }
                            self.attachmentSizeRefreshScheduled = false
                            let urls = self.pendingAttachmentSizeUrls
                            self.pendingAttachmentSizeUrls.removeAll()
                            self.handleAttachmentSizeChanged(coalescedUrls: urls)
                        }
                    }
            }

            if attachMountSub == nil {
                attachMountSub = NotificationCenter.default.publisher(for: .minisUserAttachmentsMounted)
                    .receive(on: DispatchQueue.main)
                    .sink { [weak self] notification in
                        let alog = AppLogger(category: "AttachMount")
                        guard let self,
                              let msgId = notification.object as? UUID,
                              let cv = self.viewController?.collectionView,
                              let layout = self.viewController?.messageListLayout,
                              let ds = self.dataSource else { return }
                        // Targeted, O(1): only the mounted message's own cell.
                        // Mirrors the .thinkingBlockToggled handler — clear BOTH
                        // height layers (the layout's index cache, so the next
                        // seed's corrected precalc can land past the
                        // occupied-slot guard, and the cell's width-matched
                        // cache, so PLAF stops short-circuiting to the stale
                        // tile-less height), then reconfigure so the hosting
                        // view re-measures with the tiles actually mounted.
                        // Deliberately NOT a visible-cells sweep — one message
                        // mounted, one cell invalidated (FB13213926 discipline:
                        // no extra hosting-graph re-entries).
                        let snapshot = ds.snapshot()
                        let item = MessageListItem.wholeMessage(msgId)
                        guard let idx = snapshot.itemIdentifiers.firstIndex(of: item) else {
                            alog.info("[AttachMount] msg=\(msgId.uuidString.prefix(8)) not in snapshot — nothing to invalidate")
                            return
                        }
                        let ip = IndexPath(item: idx, section: 0)
                        (cv.cellForItem(at: ip) as? SelfSizingCell)?.clearCachedHeight()
                        layout.invalidateHeight(at: idx)
                        var snap = snapshot
                        snap.reconfigureItems([item])
                        ds.apply(snap, animatingDifferences: false)
                        layout.invalidateLayout()
                        alog.info("[AttachMount] msg=\(msgId.uuidString.prefix(8)) idx=\(idx) invalidated + reconfigured")
                    }
            }

            if thinkingToggleSub == nil {
                thinkingToggleSub = NotificationCenter.default.publisher(for: .thinkingBlockToggled)
                    .receive(on: DispatchQueue.main)
                    .sink { [weak self] notification in
                        let tlog = AppLogger(category: "ThinkingCollapse")
                        guard let self else {
                            tlog.warning("[ThinkingCollapse] sink fired but self gone")
                            return
                        }
                        guard let blockId = notification.object as? UUID else {
                            tlog.warning("[ThinkingCollapse] notif object not UUID: \(String(describing: notification.object))")
                            return
                        }
                        guard let cv = self.viewController?.collectionView,
                              let layout = cv.collectionViewLayout as? MessageListLayout,
                              let snapshot = self.dataSource?.snapshot() else {
                            tlog.warning("[ThinkingCollapse] block=\(blockId.uuidString.prefix(8)) infra missing: cv=\(self.viewController?.collectionView != nil) ds=\(self.dataSource != nil)")
                            return
                        }
                        // Compatibility API only: model and notification converge
                        // on one idempotent shape transition, never a second flush.
                        for item in snapshot.itemIdentifiers {
                            guard case .assistantBlock(let mid, let bid) = item, bid == blockId,
                                  let message = self.vm?.messages.first(where: { $0.id == mid }),
                                  let block = message.displayBlocks.first(where: { $0.id == bid }) else { continue }
                            self.recordThinkingShape(item, expanded: block.isThinkingExpanded)
                            break
                        }
                    }
            }

            // Rebuild O(1) lookup indices
            messageIndex.removeAll(keepingCapacity: true)
            for (i, msg) in messages.enumerated() {
                messageIndex[msg.id] = i
            }

            // Clean up bridges
            let currentIds = Set(messages.map(\.id))
            let removedIds = Set(cellBridges.keys).subtracting(currentIds)
            for id in removedIds { bridgeSheetSubs.removeValue(forKey: id) }
            cellBridges = cellBridges.filter { currentIds.contains($0.key) }
            for (mid, state) in errorCardStates where !currentIds.contains(mid) { state.onHeightChange = nil }
            errorCardStates = errorCardStates.filter { currentIds.contains($0.key) }
            pendingErrorCardHeights.formIntersection(currentIds)
            for message in messages {
                guard let state = errorCardStates[message.id] else { continue }
                let bridge = cellBridges[message.id]
                state.reconcile(messageID: message.id, rawError: message.error,
                                retryAttempt: bridge?.autoRetryAttempt ?? 0,
                                processing: bridge?.isActiveMessage ?? false)
            }
            lastFooterShapeByMessage = lastFooterShapeByMessage.filter { currentIds.contains($0.key) }

            // [T-ios-first-block-footer-gap] Precompute the last assistant id once.
            // The inner loop below used to run `messages.last(where:)` for every
            // assistant message, which is O(n²) on a long transcript and was
            // visible in the device hang stacks as `applySnapshot` taking >2s.
            let lastAssistantMessageId = messages.last(where: { $0.role == .assistant })?.id
            if toolGroupToggleSub == nil {
                toolGroupToggleSub = NotificationCenter.default.publisher(for: .toolGroupToggled)
                    .receive(on: DispatchQueue.main)
                    .sink { [weak self] notification in
                        guard let self, let firstBlockId = notification.object as? UUID else { return }
                        self.toggleToolGroup(firstBlockId: firstBlockId)
                    }
            }

            // [T-fold-consecutive-tools] Decide the folded runs before building
            // items, and publish them before the apply below — configureCell
            // reads them for every `.toolGroup` cell it builds.
            if toolFoldSessionId != vm.sessionId {
                toolFoldSessionId = vm.sessionId
                expandedToolGroups.removeAll()
                presentedToolGroupKeys.removeAll()
            }
            let toolFolds = planToolFolds(messages: messages)
            let previousFoldRuns = toolFoldRunByFirstBlock
            toolFoldRunsByMessage = toolFolds.runs
            toolFoldRunByFirstBlock = Dictionary(
                toolFolds.runs.values.flatMap { $0 }.map { ($0.firstBlockId, $0) },
                uniquingKeysWith: { first, _ in first })
            // [T-fold-tool-notes] A run can now GROW under the same row (a
            // remark turns into a note once the model calls another tool, and
            // the calls after it join), and its row keeps its identity — so
            // the diff alone never re-renders it with the new count / time.
            changedToolGroupItems = toolFoldRunByFirstBlock.compactMap { first, run in
                guard let old = previousFoldRuns[first], old != run else { return nil }
                return MessageListItem.toolCallGroup(run.messageId, first)
            }
            presentedToolGroupKeys.formUnion(toolFoldRunByFirstBlock.values.map(\.key))
            toolFoldDeferred = toolFolds.deferred

            // Build items
            var newItems: [MessageListItem] = []
            // [T-ios-orphan-user-tail GH#262/#263] The Resume banner lives in
            // the assistant FOOTER cell, and a user row never gets one — so a
            // transcript ending on a user turn that never received a reply had
            // canResume=true with nowhere to draw the button. Emit a footer
            // after that trailing user row, reusing the cell that already knows
            // how to size and render the banner rather than teaching the user
            // bubble (whose contentKey and height estimate are content-only) to
            // grow one. Scoped to the LAST message and to canResume, so an
            // ordinary user turn mid-history is untouched.
            let orphanTailUserId: UUID? = {
                guard vm.canResume, !vm.isProcessing,
                      let last = messages.last, last.role == .user else { return nil }
                return last.id
            }()
            // [T-assistant-header-dedup] The avatar + name header opens a
            // reply to the PERSON: it is emitted only for the first assistant
            // message after a real user turn. Consecutive assistant messages
            // (tool-result message → text summary) share one header, and an
            // agent callback — user role on the wire, but written by the
            // system — does not restart the sequence either. compactDivider /
            // systemInfo are not turns, so they leave the state untouched.
            // The first message of a transcript gets a header (nothing to
            // compare against).
            var lastSpeakerWasUser = true
            for message in messages {
                switch message.role {
                case .user, .compactDivider, .systemInfo:
                    newItems.append(.wholeMessage(message.id))
                    if message.id == orphanTailUserId {
                        newItems.append(.assistantFooter(message.id))
                    }
                    if message.role == .user, message.agentCallback == nil {
                        lastSpeakerWasUser = true
                    }
                case .assistant:
                    if lastSpeakerWasUser {
                        newItems.append(.assistantHeader(message.id))
                    }
                    lastSpeakerWasUser = false
                    // [T-fold-consecutive-tools] A folded run becomes one
                    // `.toolGroup` row; its blocks follow that row only
                    // while it is expanded.
                    let runs = toolFolds.runs[message.id] ?? []
                    var nextRun = 0
                    var bi = 0
                    let blocks = message.displayBlocks
                    while bi < blocks.count {
                        if nextRun < runs.count, runs[nextRun].firstBlockId == blocks[bi].id {
                            let run = runs[nextRun]
                            nextRun += 1
                            newItems.append(.toolCallGroup(message.id, run.firstBlockId))
                            if expandedToolGroups.contains(run.key) {
                                newItems.append(contentsOf: run.memberIds.map { .assistantBlock(message.id, $0) })
                            }
                            bi += run.memberIds.count
                            continue
                        }
                        newItems.append(.assistantBlock(message.id, blocks[bi].id))
                        bi += 1
                    }
                    // Only emit a footer cell when it will actually render
                    // content. A footer with zero visible content (no typing
                    // indicator, no error, no resume, no usage) was leaving a
                    // phantom 4pt gap above the next user message. When the
                    // footer IS needed later (e.g. showUsage toggled by
                    // double-tap), the toggle triggers a snapshot refresh
                    // which re-evaluates this condition.
                    let isLastAssistant = (message.id == lastAssistantMessageId)
                    let needsFooter = isLastAssistant
                        || message.error != nil
                        || message.streamInterruptCount > 0
                        || (cellBridges[message.id]?.showUsage == true)
                    if needsFooter {
                        newItems.append(.assistantFooter(message.id))
                    }
                }
            }

            // [T-messagelist-snapshot-unique-ids] Diffable data sources abort
            // (NSInternalInconsistencyException, "identifiers are not unique")
            // when an item appears twice. That needs only one duplicated
            // message or block id in `messages` — e.g. a sync merge or reload
            // race leaving the same row twice — and it takes the whole app
            // down (field crash: build 25, iOS 16.0.3, inside this apply). Keep
            // the first occurrence and log, so a data glitch costs one hidden
            // duplicate row instead of a crash.
            newItems = Self.uniqueItems(newItems, caller: caller)

            // [T-ios-first-block-footer-gap] One O(n) pass instead of a
            // `firstIndex(of:)` scan inside the per-message loop. The device
            // hang stacks showed `Array.firstIndex(of:)` →
            // `MessageListItem.__derived_enum_equals` at the top of 2s
            // `applySnapshot` samples on long transcripts.
            var footerIndexByMessage: [UUID: Int] = [:]
            for (index, item) in newItems.enumerated() {
                guard case .assistantFooter(let mid) = item,
                      footerIndexByMessage[mid] == nil else { continue }
                footerIndexByMessage[mid] = index
            }

            syncThinkingLayoutSubscriptions(messages)
            syncQuestionCardLayoutSubscriptions(messages)

            // Remap height cache + set accurate estimates for ALL item types
            if let layout = viewController?.messageListLayout {
                layout.updateCacheForSnapshot(oldIds: previousSnapshotIds, newIds: newItems)

                // [T-ios-first-block-footer-gap] Collapse the footer the moment
                // a turn's FIRST block appears.
                //
                // While the block set is empty the footer legitimately renders a
                // TypingIndicator and measures ~48pt. As soon as any block
                // exists, `hasVisibleContent` flips true — its `default` arm
                // covers tool and thinking blocks — so `showTyping` goes false
                // and the footer body renders nothing, padding included. Nothing
                // told the layout: the existing invalidation (127b546c9) waits
                // for the `isProcessing` true->false edge, which is still far
                // away mid-turn. The stale ~48pt frame is the blank strip
                // reported under the first tool card, confirmed in the view
                // debugger as an `AssistantFooterCellV3` on an empty frame, and
                // in the log as `stale-height held=48.0 needs=22.0`.
                //
                // Detected here, in the data layer, rather than from a SwiftUI
                // observer: a previous attempt hung this off
                // `blockContentFilledSignal`, which only fires for TEXT blocks
                // transitioning empty -> non-empty. Tool blocks are created
                // already populated and never take that path, so the footer was
                // only fixed later, when some unrelated text block streamed —
                // by which point the gap had been visible for seconds. Counting
                // blocks covers every block kind and cannot be skipped by a
                // same-update-cycle observer (the failure mode behind the
                // thinking-collapse bug).
                for message in messages where message.role == .assistant {
                    let count = message.blocks.count
                    let previous = lastBlockCountByMessage[message.id]
                    lastBlockCountByMessage[message.id] = count
                    guard previous == 0, count >= 1,
                          let footerIdx = footerIndexByMessage[message.id]
                    else { continue }
                    layout.invalidateHeight(at: footerIdx)
                    if let cv = viewController?.collectionView {
                        let fip = IndexPath(item: footerIdx, section: 0)
                        (cv.cellForItem(at: fip) as? SelfSizingCell)?.clearCachedHeight()
                    }
                    AppLogger(category: "BottomGapDiag").info(
                        "[BottomGapDiag][footer-collapse] msg=\(message.id.uuidString.prefix(8)) "
                        + "blocks 0→\(count) footerIdx=\(footerIdx) — invalidated (typing indicator just unmounted)")

                    // [T-ios-first-block-footer-gap] Clearing the caches is not
                    // enough on its own — the cell must also be told to
                    // re-measure, or UIKit keeps presenting the frame it already
                    // has and nothing ever asks SwiftUI for a new size.
                    //
                    // Three earlier attempts each fixed a real but insufficient
                    // piece: the seed (an estimate, only consulted when no
                    // measured height exists), the block-count edge (this hook,
                    // which cleared caches), and `FooterHeightShape` (which never
                    // ran at all — `updateBridge` is driven by
                    // `CombineLatest4(isProcessing, autoRetryAttempt,
                    // autoRetryCountdown, canResume)`, and a block arriving moves
                    // none of those four, so the comparison was dead code for
                    // this transition; that is why `[footer-shape]` logged zero
                    // times in the last capture).
                    //
                    // Deferred to the next runloop turn: this runs inside
                    // `applySnapshot`, and calling `reconfigureItems` +
                    // `dataSource.apply` re-entrantly during an apply is exactly
                    // the hazard the surrounding code documents. By then the
                    // footer cell is realised, so `invalidateFooterHeightCaches`
                    // can also clear the cell-side `lastComputedHeight` — which
                    // it could not do a moment ago, since `cellForItem` returns
                    // nil for a cell that has not been dequeued yet.
                    // Also refresh the bridge so `FooterHeightShape` sees this
                    // transition. Without it the shape comparison added for this
                    // bug can never fire on a block arrival, since nothing else
                    // calls `updateBridge` at that moment.
                    if let bridge = cellBridges[message.id] {
                        updateBridge(bridge, message: message, in: messages)
                    }

                    let mid = message.id
                    DispatchQueue.main.async { [weak self] in
                        guard let self, let ds = self.dataSource else { return }
                        self.invalidateFooterHeightCaches(messageId: mid)
                        var snap = ds.snapshot()
                        let footerItem = MessageListItem.assistantFooter(mid)
                        guard snap.itemIdentifiers.contains(footerItem) else { return }
                        snap.reconfigureItems([footerItem])
                        ds.apply(snap, animatingDifferences: false)
                        AppLogger(category: "BottomGapDiag").info(
                            "[BottomGapDiag][footer-reconfig] msg=\(mid.uuidString.prefix(8)) "
                            + "— caches cleared + cell reconfigured, footer must re-measure now")
                    }
                }
                // Drop entries for messages no longer present so the map cannot
                // grow without bound across a long session.
                let liveIds = Set(messages.map(\.id))
                lastBlockCountByMessage = lastBlockCountByMessage.filter { liveIds.contains($0.key) }

                // [T-ios-earlier-stream-seed-freeze] New snapshot => block set
                // / tool statuses may have changed, so the live-message memo
                // must not be reused across it. This runs once per flush, not
                // per cell.
                streamGeneration &+= 1

                let cvWidth = viewController?.collectionView.bounds.width ?? 390
                // [T-ios-listsessions-perf] Reset the height-cache tally for
                // this pass; the summary is logged once the loop finishes.
                heightCacheHits = 0
                heightCacheMisses = 0
                heightMeasureSeconds = 0
                let latestAssistantId = Self.latestAssistantMessage(in: messages)?.id
                let liveAssistantIds = Self.liveAssistantMessageIds(messages: messages,
                                                                    isProcessing: vm.isProcessing)
                for (i, item) in newItems.enumerated() {
                    // [T-ios-scroll-decel-height-drift] Register the stable
                    // content key for this index so a later self-size writes the
                    // real height back under the key, and seed precalc from any
                    // previously-measured real height. This kills the estimate→
                    // real "settle jitter" for .wholeMessage (user) cells, whose
                    // estimate is a coarse char-count heuristic (±13–52pt off),
                    // on every re-entry after the first measurement. NO new
                    // measurement happens here — we reuse the height UIKit
                    // already computed (see MessageListLayout.invalidationContext).
                    let contentKey = Self.contentKey(for: item, messages: messages, messageIndex: messageIndex)
                    layout.setContentKey(contentKey, at: i)
                    let itemMessageId = Self.messageId(of: item)
                    let isLiveCompact = itemMessageId.flatMap { messageIndex[$0] }
                        .map { messages[$0].role == .systemInfo && messages[$0].isCompactLoading } ?? false
                    let isLiveItem = isLiveCompact
                        || (itemMessageId.map { liveAssistantIds.contains($0) } ?? false)
                    if isLiveItem {
                        // Stable item identity does not mean stable content. Drop
                        // both index caches before the cachedHeight fast path;
                        // the switch below computes a fresh text precalc.
                        layout.invalidateHeight(at: i, discardPrecalc: true)
                        layout.invalidateMemo(forKey: contentKey)
                        // UIKit still uses the OLD snapshot until apply below.
                        // Resolve by identity, never by this new index.
                        if let oldIndexPath = dataSource?.indexPath(for: item),
                           let cell = viewController?.collectionView.cellForItem(at: oldIndexPath) as? SelfSizingCell {
                            cell.clearCachedHeight()
                            cell.contentKey = nil
                        }
                    }
                    var isMarkdownText = false
                    if case .assistantBlock(let messageId, let blockId) = item,
                       let messageIdx = messageIndex[messageId], messageIdx < messages.count,
                       let block = messages[messageIdx].blocks.first(where: { $0.id == blockId }),
                       case .text = block.kind {
                        isMarkdownText = true
                    }
                    layout.markMarkdownText(isMarkdownText, key: contentKey, at: i)

                    // [T-ios-footer-hug] Content-aware spacing policy — must run
                    // BEFORE the cachedHeight guard below, or footers that
                    // already measured would skip it and fall back to the
                    // default hug, re-gluing a prominent banner on the next
                    // prepare(). Hug ONLY when the footer shows the quiet
                    // meta/usage row (or nothing); error banner / resume banner
                    // / typing indicator keep the full itemSpacing (user report
                    // 2026-07-21). Mirrors BridgedAssistantFooterV3's sections.
                    var footerProminent = false
                    if case .assistantFooter(let footerMsgId) = item {
                        let footerMsg = messageIndex[footerMsgId].flatMap {
                            $0 < messages.count ? messages[$0] : nil
                        }
                        let isLastMsg = messages.last?.id == footerMsgId
                        let hasError = footerMsg?.error != nil
                        let showsResume = isLastMsg && !hasError
                            && vm.canResume && !vm.isProcessing
                        // [T-ios-first-block-footer-gap] `isActive` must mirror
                        // the VIEW's typing-indicator condition VERBATIM, which
                        // is `bridge.isActiveMessage && !hasVisibleContent`.
                        // The `hasVisibleContent` half was missing here, so this
                        // seed said "prominent" (48pt) for the whole turn while
                        // `BridgedAssistantFooterV3` had already stopped drawing
                        // the indicator the moment the first block appeared.
                        //
                        // That mismatch is why invalidating the footer was not
                        // enough: the log shows `[footer-collapse] … invalidated`
                        // immediately followed by `[footer] seeded=48
                        // prominent=true` in the SAME pass — the seed re-applied
                        // the stale 48pt a few lines later, so the frame never
                        // actually shrank and `stale-height held=48 needs=22`
                        // kept firing.
                        //
                        // [T-ios-typing-indicator-scope] Same single source of
                        // truth the view uses, so the seeded height and the
                        // rendered row can never disagree.
                        let isActive = footerMsgId == latestAssistantId && vm.isProcessing
                            && (footerMsg?.shouldShowTypingIndicator ?? false)
                        footerProminent = hasError || showsResume || isActive
                        layout.setFooterHug(!footerProminent, at: i)

                    }

                    guard layout.cachedHeight(at: i) == nil else { continue }

                    // [T-entry-precalc-window] 进入会话时，原来会对**每一条**做
                    // 昂贵的文本预计算（日志里一次 319 条），长会话首帧要卡好几秒，
                    // 期间界面全黑。这里只精算"尾部一段"（进入会话总是滚到底部），
                    // 其余用粗估；滚上去时再逐条实测，视觉上只在首次滚动时补一次。
                    if i < max(0, newItems.count - Self.entryPrecalcTailWindow) {
                        layout.setEstimatedHeight(
                            Self.estimateItemHeight(item, messages: messages, width: cvWidth,
                                     messageIndex: messageIndex, cache: &userBubbleHeightCache),
                            at: i)
                        continue
                    }

                    // Re-entry seed: if we have a real measured height for this
                    // exact content key at this width, use it as precalc — the
                    // cell lands at its true height with zero on-screen jump.
                    if !isLiveItem, let memo = layout.measuredHeight(forKey: contentKey, width: cvWidth) {
                        layout.setPrecalcHeight(memo, at: i)
                        continue
                    }

                    switch item {
                    case .toolCallGroup:
                        // [T-115-collapse-tools] Fixed-height "Ran N tools"
                        // summary row (no markdown / TextKit): exact 28pt.
                        layout.setEstimatedHeight(ToolGroupRowView.rowHeight, at: i)

                    case .assistantHeader:
                        // Header is always a fixed "icon + name" label row.
                        // Was 28 when the icon was 18pt and the .body text
                        // (20.3pt line) set the height; at 22pt the icon is
                        // now the taller element, adding 1.67pt. Seeding 30
                        // keeps the estimate on the same side of the real
                        // height as before rather than under-seeding every
                        // assistant turn.
                        layout.setEstimatedHeight(30, at: i)

                    case .assistantFooter:
                        // Prominent banners (error/resume/typing) measure
                        // ~44-56pt; the quiet meta footer is ~0-4pt. Seeding
                        // closer to the real height keeps the first-display
                        // correction (and its scroll shift) small.
                        // (footerProminent computed above, pre-guard.)
                        layout.setEstimatedHeight(footerProminent ? 48 : 4, at: i)
                        #if DEBUG
                        // [BottomGapDiag] The footer is the item DIRECTLY BELOW
                        // the last block of the live assistant turn — i.e.
                        // exactly where the user reports the gap, under "the
                        // first tool card after sending".
                        //
                        // It is also the only item whose height is driven by
                        // transient state rather than content: 48pt while
                        // `isProcessing` (typing indicator / resume / error
                        // banner), ~4pt once quiet. If it is seeded at 48 and
                        // the real content turns out shorter — or the estimate
                        // is never corrected because the cell is off-screen when
                        // the state flips — the surplus reads as dead space
                        // under that first card, and stays until something else
                        // forces a re-measure. That matches "only the first one
                        // is wrong, later ones are fine": later blocks push the
                        // footer down and out of the suspect position.
                        //
                        // Log the seed, the state that chose it, and whatever
                        // real height the layout already holds, so the estimate
                        // can be compared against the truth.
                        AppLogger(category: "BottomGapDiag").info(
                            "[BottomGapDiag][footer] idx=\(i) seeded=\(footerProminent ? 48 : 4) "
                            + "prominent=\(footerProminent) isProcessing=\(vm.isProcessing) "
                            + "cached=\(layout.cachedHeight(at: i).map { String(format: "%.1f", $0) } ?? "-") "
                            + "precalc=\(layout.precalcHeight(at: i).map { String(format: "%.1f", $0) } ?? "-")")
                        #endif

                    case .assistantBlock(let msgId, let blockId):
                        guard let msgIdx = messageIndex[msgId], msgIdx < messages.count else { continue }
                        let msg = messages[msgIdx]
                        guard let block = msg.displayBlocks.first(where: { $0.id == blockId }) else { continue }

                        switch block.kind {
                        case .text:
                            // Use TextKit layout for accurate height pre-calculation.
                            // [T-ios-listsessions-perf] Cached by CONTENT (see
                            // HeightCacheKey) rather than by the attributed
                            // string's identity, so a re-render of unchanged
                            // text — stream finalize, compaction re-parse,
                            // session reload — hits instead of re-measuring
                            // through the near-O(n^2) sizeThatFits path.
                            if let attrStr = block.cachedAttributedString {
                                let textWidth = max(cvWidth - 32, 100)
                                let key = HeightCacheKey(
                                    content: block.content,
                                    width: textWidth,
                                    // 16.5 = the base size MarkdownNSRenderer is
                                    // built with for assistant markdown
                                    // (SelectableMarkdownView:387). Must track
                                    // the RENDERER's size, not the list's own
                                    // `scale` (16), or a Dynamic Type change
                                    // would collide instead of missing.
                                    fontSize: FontSettings.shared.scaledMessage(16.5)
                                )
                                // Never cache a string that carries attachments. An
                                // image's height is decided at LAYOUT time by
                                // attachmentBounds from NativeMediaImageCache —
                                // 200 pt placeholder until the bitmap's size is
                                // known — so the SAME content measures differently
                                // before and after decode. Cached, that placeholder
                                // height would be re-seeded by every later precalc
                                // (handleAttachmentSizeChanged invalidates the
                                // layout height, and the next pass re-reads this
                                // cache), and now that the cache outlives session
                                // change it would follow the message into its next
                                // open. Images are rare in text blocks; measuring
                                // them every pass is the pre-5c behaviour.
                                let cacheable = !attrStr.containsAttachments(
                                    in: NSRange(location: 0, length: attrStr.length))
                                let height: CGFloat
                                if cacheable, let cached = attrStringHeightCache[key] {
                                    height = cached
                                    heightCacheHits += 1
                                } else {
                                    let t0 = CFAbsoluteTimeGetCurrent()
                                    height = Self.measureAttributedStringHeight(attrStr, width: textWidth)
                                    heightMeasureSeconds += CFAbsoluteTimeGetCurrent() - t0
                                    if cacheable { attrStringHeightCache[key] = height }
                                    heightCacheMisses += 1
                                }
                                // height includes the text view's 8pt insets;
                                // +4 = the SwiftUI wrapper's .padding(.vertical, 2)
                                // that the historical "+8" never accounted for
                                // (the constant +5 first-measure growth in the
                                // debug.scrollMetrics traces = this 4pt + ceil).
                                layout.setPrecalcHeight(height + 4, at: i)
                                #if DEBUG
                                // [T-ios-scroll-metrics-ring] Record content
                                // features at the seed site (the only place the
                                // block object and its precalc height coexist) so
                                // the pulled trace can attribute ct-precalc
                                // mismatches to specific markdown constructs.
                                if ScrollMetricsRecorder.shared.isEnabled {
                                    let c = block.content
                                    let feats = "code=\(c.contains("```") ? 1 : 0)|tbl=\(c.contains("|") ? 1 : 0)|list=\(c.range(of: #"(?m)^\s*[-*+] "#, options: .regularExpression) != nil ? 1 : 0)|head=\(c.range(of: #"(?m)^#{1,6} "#, options: .regularExpression) != nil ? 1 : 0)|icode=\(c.contains("`") ? 1 : 0)|bold=\(c.contains("**") ? 1 : 0)|nl=\(c.filter { $0 == "\n" }.count)|n=\(c.count)"
                                    ScrollMetricsRecorder.shared.record(
                                        kind: "seed", idx: i, a: height + 4,
                                        key: contentKey, src: "tv", note: feats,
                                        tag: Self.stableCellTag(for: item, messages: messages, messageIndex: messageIndex))
                                }
                                #endif
                            } else if block.content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                                // Match AssistantBlockView: whitespace-only markdown
                                // renders no view and must not receive the 200pt
                                // fallback estimate or participate in self-sizing.
                                layout.setEstimatedHeight(0, at: i)
                            } else {
                                // Streaming text — no cachedAttributedString yet,
                                // so use the char-count heuristic.
                                //
                                // [T-ios-stream-bubble-spacing] The measured path
                                // above adds +8 (the bubble's .padding(.vertical, 2)
                                // plus the TextKit↔SwiftUI line-height delta). The
                                // heuristic's estimateTextBlockHeight only seeds
                                // `total = 4`, so a streaming text cell came out
                                // ~4pt short on its vertical padding — the bubble
                                // looked cramped/edge-to-edge until a later layout
                                // pass ran the real systemLayoutSizeFitting measure
                                // (which includes the padding) and "snapped" the
                                // spacing back. Add the same +4 here so the first
                                // streamed frame already reserves that padding.
                                // The +4 padding compensation now lives inside
                                // estimateTextBlockHeight, so all estimate paths
                                // agree — no per-call-site fudge here.
                                let est = Self.estimateItemHeight(item, messages: messages, width: cvWidth,
                                     messageIndex: messageIndex, cache: &userBubbleHeightCache)
                                layout.setEstimatedHeight(est, at: i)
                            }
                        case .thinking:
                            // Estimator returns 36pt collapsed (matches header-only rendering),
                            // or header + capped content height when expanded. Hard-coded 88
                            // caused a -48pt correction per cell on first render, producing a
                            // contentSize-shrink jitter chain when scrolling through history.
                            let est = Self.estimateItemHeight(item, messages: messages, width: cvWidth,
                                     messageIndex: messageIndex, cache: &userBubbleHeightCache)
                            layout.setEstimatedHeight(est, at: i)
                        case .readImageTool:
                            // In V3 block cells, readImageTool renders as a
                            // ToolCapsuleView (36pt), same as other tool types.
                            layout.setEstimatedHeight(CGFloat(ToolDetailsDisplayPolicy.rowHeight()), at: i)
                        case .info:
                            let infoLines = max(1, block.content.components(separatedBy: "\n").count)
                            layout.setEstimatedHeight(block.turnContinuation != nil ? 44 : CGFloat(20 + infoLines * 16), at: i)
                        case .questionCard:
                            // [T-115-ask-card] Height depends on question count
                            // / options / status — the estimate switch below
                            // mirrors QuestionCardView's layout closely enough;
                            // the real measured height corrects it on layout.
                            layout.setEstimatedHeight(Self.estimateItemHeight(item, messages: messages, width: cvWidth,
                                     messageIndex: messageIndex, cache: &userBubbleHeightCache), at: i)
                        default:
                            // Preserve the published compact seed when OFF.
                            // When ON, helper cards and capsules have distinct bases.
                            let isHelper: Bool
                            if case .delegateTool = block.kind { isHelper = !HelperBlockInfo.isControlOnly(block) }
                            else { isHelper = false }
                            let height = ToolDetailsDisplayPolicy.isEnabled
                                ? ToolDetailsDisplayPolicy.rowHeight(isHelperCard: isHelper) : 36
                            layout.setEstimatedHeight(CGFloat(height), at: i)
                        }

                    case .wholeMessage(let msgId):
                        // [T-ios-user-msg-estimate-tail-jitter] Accurate TextKit
                        // precalc for USER message bubbles. The "stops then
                        // twitches" decel-tail jank traced to user (wholeMessage)
                        // cells whose coarse
                        // char-count estimate was ~10pt short (idx150: est 77 →
                        // real 87): when such a cell scrolled into view during the
                        // decel tail it re-measured taller, grew contentSize, and
                        // misaligned UIKit's already-computed decel target → 30fps
                        // micro-correction near the stop + a POST-SETTLE offset
                        // jump. The user bubble is a plain SwiftUI Text (no
                        // cachedAttributedString), so it never got the accurate
                        // precalc the .text blocks do. Measure it with the SAME
                        // font + wrap width + paddings as the real render so the
                        // cell lands at its true height and contentSize stays
                        // stable through the glide. Falls back to the coarse
                        // estimator for compactDivider / systemInfo / empty.
                        if let msg = messages.first(where: { $0.id == msgId }),
                           msg.role == .user {
                            // Real wrap is bounded by maxContentWidth (the
                            // .frame(maxWidth:) on BridgedWholeMessageV3); using
                            // the wider cvWidth would under-wrap → under-estimate
                            // on iPad. Use the effective width.
                            let effWidth = maxContentWidth > 0 ? min(cvWidth, maxContentWidth) : cvWidth
                            let h = Self.measureUserBubbleHeight(for: msg, cvWidth: effWidth,
                                                                 cache: &userBubbleHeightCache)
                            if let h {
                                layout.setPrecalcHeight(h, at: i)
                                #if DEBUG
                                // [T-ios-scroll-metrics-ring] Feature capture for
                                // the +7 user-bubble subset attribution.
                                if ScrollMetricsRecorder.shared.isEnabled {
                                    let c = msg.content
                                    let cjk = c.unicodeScalars.contains { $0.value >= 0x4E00 && $0.value <= 0x9FFF }
                                    let feats = "cjk=\(cjk ? 1 : 0)|nl=\(c.filter { $0 == "\n" }.count)|n=\(c.count)|att=\(msg.attachments.count)|inAtt=\(msg.inputAttachments.count)|tag=\(c.contains("<user-attached-files>") ? 1 : 0)"
                                    ScrollMetricsRecorder.shared.record(
                                        kind: "seed", idx: i, a: h,
                                        key: Self.contentKey(for: item, messages: messages, messageIndex: messageIndex),
                                        src: "bubble", note: feats,
                                        tag: Self.stableCellTag(for: item, messages: messages, messageIndex: messageIndex))
                                }
                                #endif
                            } else {
                                // empty text (attachment-only) — coarse estimate
                                layout.setEstimatedHeight(
                                    Self.estimateItemHeight(item, messages: messages, width: cvWidth,
                                     messageIndex: messageIndex, cache: &userBubbleHeightCache), at: i)
                            }
                        } else {
                            // compactDivider / systemInfo — coarse estimate is fine
                            let est = Self.estimateItemHeight(item, messages: messages, width: cvWidth,
                                     messageIndex: messageIndex, cache: &userBubbleHeightCache)
                            layout.setEstimatedHeight(est, at: i)
                        }
                    }
                }

                #if DEBUG
                // [T-ios-listsessions-perf] One line per snapshot pass. This is
                // the evidence the on-device run reads to confirm (or refute)
                // that the identity-keyed cache was missing on re-render — the
                // assumption behind switching to a content key. A healthy
                // steady state is hits >> misses with measured_ms near zero;
                // misses staying high would mean the key is still too specific.
                let measured = heightCacheHits + heightCacheMisses
                if measured > 0 {
                    let ms = heightMeasureSeconds * 1000
                    let rate = Int((Double(heightCacheHits) / Double(measured)) * 100)
                    heightCacheLogger.debug(
                        "caller=\(caller) items=\(measured) hits=\(heightCacheHits) "
                        + "misses=\(heightCacheMisses) hitRate=\(rate)% "
                        + "measured=\(String(format: "%.1f", ms))ms "
                        + "cacheSize=\(attrStringHeightCache.count)")
                }
                #endif
            }

            // Rebuild item→index lookup
            itemToIndex.removeAll(keepingCapacity: true)
            for (i, item) in newItems.enumerated() {
                itemToIndex[item] = i
            }

            // Track streaming cell ranges so layout doesn't adjust offset for
            // them. [T-stream-hover-earlier-streaming] Not just the LAST
            // assistant message: with queued-turn interrupts an EARLIER
            // assistant message can still be receiving content (running /
            // streaming tool blocks) while the newest turn streams text. Every
            // such message's item span must be excluded from the visible-cell
            // offset adjustment, or browse-mode hovering over it gets dragged
            // down by each flush's growth delta.
            if vm.isProcessing {
                // [T-ios-earlier-stream-seed-freeze] Shared with the seed/memo
                // exclusion in configureCell — these two had drifted (that one
                // still tested only `messages.last`), which is what let a
                // growing earlier message be frozen at a stale height. One
                // rule, one implementation.
                let streamingIds = Array(Self.liveAssistantMessageIds(messages: messages,
                                                                     isProcessing: true))
                var ranges: [Range<Int>] = []
                for id in streamingIds {
                    // [T-assistant-header-dedup] A message without its own
                    // header starts at its first block.
                    guard let start = newItems.firstIndex(where: {
                        $0 == .assistantHeader(id) || Self.item($0, belongsTo: id)
                    }) else { continue }
                    var end = start + 1
                    while end < newItems.count, Self.item(newItems[end], belongsTo: id) {
                        end += 1
                    }
                    ranges.append(start..<end)
                }

                // [T-ios-compacting-row-vanishes-on-scroll] The live
                // "Compacting conversation… (N chars)" row counts as streaming
                // too, even though it is a `systemInfo` row rather than an
                // assistant turn.
                //
                // Its text is rewritten on every SSE delta, exactly like
                // streamed assistant text. But `SelfSizingCell`'s interaction
                // guard short-circuits any NON-streaming cell that has a cached
                // height while `deferSelfSizing || streamingActive` — it returns
                // the cached height and skips `super` entirely, so the cell's
                // `UIHostingConfiguration` is never re-rendered. Compaction sets
                // `isProcessing = true`, so `streamingActive` is already true;
                // once the user drags, `deferSelfSizing` is set as well. The row
                // therefore froze at whatever it last displayed and the spinner
                // stopped updating — reported as the indicator "disappearing"
                // mid-compaction while the work carried on in the background.
                //
                // Registering it here is the same fix the earlier-streaming
                // regression used ([T-ios-earlier-stream-seed-freeze]): one
                // rule, expressed in the one place that decides which cells may
                // skip measuring. Scoped to rows still marked
                // `isCompactLoading`, so a finished/failed/cancelled status row
                // settles back to the cheap path immediately.
                for msg in messages where msg.role == .systemInfo && msg.isCompactLoading {
                    // [T-hang-snapshot-key-cost] Dictionary lookup, not
                    // `firstIndex(of:)`. The linear scan compared
                    // MessageListItem values (derived enum equality) once per
                    // element — the device hang samples showed
                    // `firstIndex(of:)` → `__derived_enum_equals` 8 times in a
                    // single 4 s hang. `itemToIndex` is already built above.
                    if let idx = itemToIndex[.wholeMessage(msg.id)] {
                        ranges.append(idx..<(idx + 1))
                    }
                }
                ranges.sort { $0.lowerBound < $1.lowerBound }
                viewController?.messageListLayout?.streamingCellRanges = ranges
            } else {
                viewController?.messageListLayout?.streamingCellRanges = []
            }
            // Keep the layout's pin flag in sync here too — the scrollMode
            // didSet may have fired before the layout existed (initial value).
            // [T-ios-stream-natural-transitions]
            viewController?.messageListLayout?.isAutoScrollPinning = (scrollMode == .autoScrolling)
            let oldCount = previousSnapshotIds.count
            // Lock the messages array the snapshot (and messageIndex, rebuilt
            // above) was built from. configureCell / prefetch MUST read this
            // same array: reading vm.messages there instead can race a
            // concurrent loadSession() that replaced the array with freshly
            // created ChatMessage/AssistantBlock objects (new UUIDs) — the
            // snapshot's block IDs then match nothing and the cell configures
            // EMPTY (silent `guard ... else return`). Updated BEFORE the
            // skip-return below so it stays in lockstep with messageIndex.
            // [T-ios-blocks-lost-render]
            snapshotMessages = messages
            // Skip diffable-data-source apply when items haven't changed —
            // avoids expensive UIKit cell creation/layout on redundant snapshots.
            if newItems == previousSnapshotIds, changedToolGroupItems.isEmpty {
                // Live content can change without any structural diff. The
                // estimate pass above refreshed its heights; commit positions
                // even when UIKit does not need another snapshot apply.
                if vm.isProcessing { viewController?.messageListLayout?.invalidateLayout() }
                AppLogger(category: "SnapshotDiag").info("[SnapshotDiag] SKIP caller=\(caller) items unchanged (count=\(newItems.count)) — no re-apply")
                // [T-ios-bg-resume-collapse] …but a SKIP is exactly wrong for a
                // flush that was DEFERRED across a suspend window. While
                // suspended, block content grows IN PLACE: the text of an
                // existing block gets longer, a tool capsule's placeholder is
                // replaced by its output. None of that changes the item
                // identifiers, so `newItems == previousSnapshotIds` holds and
                // this early return fires — no diff, no `reconfigureItems`, no
                // `applyContentConfiguration`, and therefore nothing that would
                // drop the visible cells' `lastComputedHeight`. Those cells go
                // on answering PLAF with the height they measured BEFORE the
                // app was backgrounded, while their SwiftUI content is now
                // taller: `prepare()` stacks the following cells from the stale
                // frame (the reported overlap) and `clipsToBounds` crops the
                // cell's own text.
                //
                // [T-ios-double-loadsession-stale-cells] `bind3-sessionLoad` is
                // the SAME hazard, arriving by a different route, and the field
                // log (sid=A57908B6, 2026-08-10) shows it is the one that
                // actually fired. loadSession() ran TWICE 90s apart on one
                // session: a cold start at 16:02:49 that built cells from
                // INCOMPLETE data (lastTextLen=23, the agent loop was still
                // running server-side), then a reload at 16:04:35 after the
                // iCloud sync-hold released, with the complete data
                // (lastTextLen=226). Both times the trace is identical:
                //
                //   16:02:49.722  caller=flushPending(updateUIVC-backstop) totalItems=77
                //   16:02:49.818  SKIP caller=bind3-sessionLoad (count=77)
                //   16:04:35.504  caller=flushPending(updateUIVC-backstop) totalItems=83
                //   16:04:35.536  SKIP caller=bind3-sessionLoad (count=83)
                //
                // The b897a71a backstop wins the race to apply the item list by
                // 30-100ms, so by the time bind3 — the AUTHORITATIVE post-load
                // apply — runs, `previousSnapshotIds` already matches and it
                // SKIPs. That is destructive here in a way it is not for other
                // callers: bind3 has just called `clearHeightCache()` on the
                // line above, wiping heightCache / precalcHeights /
                // measuredHeightByContentKey. The seed loop upstream re-seeds
                // the layout side, but the SKIP returns before any
                // `reconfigureItems`, so `applyContentConfiguration` never runs
                // and the CELLS keep the `lastComputedHeight` they measured
                // against the PREVIOUS generation's content. PLAF checks that
                // cell-side cache FIRST, so those cells keep answering with the
                // 23-char height while the data source holds the 226-char
                // content — cross-generation reuse, and the collapse the user
                // photographed at 16:08:37.
                //
                // Gated to the callers that can leave stale cells behind — the
                // deferred flushes and the post-load apply — so the
                // redundant-snapshot fast path this SKIP exists for (many per
                // second mid-stream, caller=bind1-messages / bind4b) keeps
                // returning immediately and pays nothing.
                if caller.hasPrefix("flushPending") || caller.hasPrefix("suspend-resume")
                    || caller == "bind3-sessionLoad" {
                    remeasureVisibleCells(reason: "skip-after-defer(\(caller))")
                }
                return
            }
            let oldSet = Set(previousSnapshotIds)
            let inserted = newItems.filter { !oldSet.contains($0) }
            previousSnapshotIds = newItems

            // Per-block dump of the last assistant message. `debug` rather than
            // `info` for two reasons: it fired on every apply (1,503 times on
            // 2026-08-11, most of them several lines each), and `tail` puts RAW
            // message content — shell commands, tool output, anything the user
            // or a tool produced — into a log file that gets exported.
            //
            // `AppLogger.debug` is `#if DEBUG` internally AND takes an
            // @autoclosure, so in Release neither the log nor the string
            // interpolation that builds it exists.
            let snapLog = AppLogger(category: "SnapshotDiag")
            let blockItems = newItems.filter { if case .assistantBlock = $0 { return true }; return false }
            if let lastAssistant = messages.last(where: { $0.role == .assistant }) {
                snapLog.debug("[SnapshotDiag] caller=\(caller) totalItems=\(newItems.count) blockItems=\(blockItems.count) lastAssistantBlocks=\(lastAssistant.blocks.count) msgCount=\(messages.count)")
                for (i, block) in lastAssistant.blocks.enumerated() {
                    let contentLen = block.content.count
                    let tail = String(block.content.suffix(20))
                    snapLog.debug("[SnapshotDiag]   block[\(i)] kind=\(block.kind) id=\(block.id.uuidString.prefix(8)) contentLen=\(contentLen) tail=\"\(tail)\"")
                }
            }

            var snapshot = NSDiffableDataSourceSnapshot<Section, MessageListItem>()
            snapshot.appendSections([.main])
            snapshot.appendItems(newItems, toSection: .main)
            if let link = searchLink, !link.seed.isEmpty, newItems != dataSource.snapshot().itemIdentifiers {
                DispatchQueue.main.async { [weak link] in link?.revision &+= 1 }
            }
            let regroupedRows = changedToolGroupItems.filter { oldSet.contains($0) && snapshot.indexOfItem($0) != nil }
            if !regroupedRows.isEmpty { snapshot.reconfigureItems(regroupedRows) }
            changedToolGroupItems = []
            // Suppress contentOffsetAdjustment during snapshot application so that
            // rapid cell self-sizing doesn't cause visible content jumps. After layout
            // settles, pin to bottom if autoScrolling.
            let snapshotLayout = viewController?.messageListLayout
            snapshotLayout?.suppressContentOffsetAdjustment = true
            isFlushing = true
            cellConfigCount = 0
            // [T-ios-preapply-endediting] End editing BEFORE the structural
            // apply, outside the batch-update transaction. Both TestFlight
            // crash families need a live first responder inside the list at
            // apply time: the AttributeGraph re-entry (synchronous
            // super.resignFirstResponder mid-transaction, C4wXLBpem 1.13(4))
            // and the _resignOrRebaseFirstResponderViewWithIndexPathMapping:
            // assertion (deferred resign returning false, 1.13(15)). Resigning
            // here removes the shared precondition for both. Cost: an active
            // text selection is dismissed when a structural update lands (new
            // block/message); reconfigure-only applies don't come through here
            // and leave selection alone.
            //
            // Deliberately NOT excluded for callers that run inside a SwiftUI
            // render pass (flushPending(updateUIVC-backstop), rebind). On
            // those paths the whole `dataSource.apply` below ALREADY runs in
            // the render pass — pre-8/17 code did the responder-chain walk
            // INSIDE the resulting batch update there, which is the precise
            // context of the C4wXLBpem stack. Moving the walk here keeps it in
            // the same pass but outside the batch-update/hosted-cell update
            // window, which is strictly earlier and strictly safer than what
            // shipped before; excluding a caller instead would keep a live
            // responder into the batch update — the exact window both crash
            // families live in. Verified live on updateUIVC-backstop with an
            // active selection (2026-08-22, iPhone 11/iOS 27).
            if let cv = viewController?.collectionView as? NoAnimationCollectionView,
               let responder = cv.trackedTextResponder, responder.isFirstResponder {
                AppLogger(category: "Responder").info("[Responder] pre-apply endEditing (caller=\(caller))")
                cv.endEditing(true)
            }
            (viewController?.collectionView as? NoAnimationCollectionView)?.isApplyingSnapshot = true
            dataSource.apply(snapshot, animatingDifferences: false)
            (viewController?.collectionView as? NoAnimationCollectionView)?.isApplyingSnapshot = false
            // [ToolLifecycle] Stage 5: log newly-inserted tool blocks now in the
            // applied snapshot. Only fires for inserts, so volume stays proportional
            // to actual new tool blocks appearing in the chat UI.
            if !inserted.isEmpty {
                let sid = vm.sessionId?.prefix(8) ?? "nil"
                let appState = UIApplication.shared.applicationState == .active ? "fg" : "bg"
                let suspended = vm.streamingUIUpdatesSuspended
                let processing = vm.isProcessing
                for item in inserted {
                    if case .assistantBlock(let msgId, let blockId) = item,
                       let msgIdx = messageIndex[msgId],
                       msgIdx < messages.count,
                       let block = messages[msgIdx].blocks.first(where: { $0.id == blockId }),
                       block.toolUseId != nil {
                        let toolName: String = switch block.kind {
                        case .shellTool: "shell_execute"
                        case .fileReadTool: "file_read"
                        case .fileWriteTool: "file_write"
                        case .fileEditTool: "file_edit"
                        case .browserTool: "browser_use"
                        case .readImageTool: "read_image"
                        case .memoryTool: "memory"
                        case .delegateTool: SubAgentDefinition.toolName
                        case .questionCard: "user_ask"
                        default: "unknown"
                        }
                        AppLogger(category: "ToolLC").verbose("[ToolLifecycle] RENDERED_CHATUI toolId=\(block.toolUseId?.prefix(20) ?? "nil") tool=\(toolName) sid=\(sid) appState=\(appState) suspended=\(suspended) isProcessing=\(processing) caller=\(caller)")
                    }
                }
            }
            // Re-mark layout dirty: isApplyingSnapshot suppressed the layoutSubviews()
            // that dataSource.apply() triggered internally, so UIKit thinks layout is
            // already done. Without this, layoutIfNeeded() below is a no-op and cells
            // won't be created until the next touch/scroll.
            viewController?.collectionView.setNeedsLayout()

            if let cv = viewController?.collectionView {
                // Clear stale height cache for newly inserted items. During
                // dataSource.apply(), UIKit may trigger preferredLayoutAttributesFitting
                // on OLD cells still occupying the indices where new items will go,
                // writing the old cell's height into heightCache at the new item's index.
                // This causes the new cell to inherit the old cell's height (e.g. a 28pt
                // footer height applied to a new text block), leading to overlap.
                if !inserted.isEmpty, let layout = snapshotLayout {
                    // [T-hang-snapshot-key-cost] Same O(n²) removal as above:
                    // `inserted` is the whole transcript when a session is
                    // opened, so a scan per element was quadratic exactly where
                    // it hurt most. `itemToIndex` is the map built a few dozen
                    // lines up.
                    for item in inserted {
                        if let idx = itemToIndex[item] {
                            layout.invalidateHeight(at: idx)
                        }
                    }
                }

                // [T-ios-plaf-cache-footer-typing-staleness] Fourth footer gap.
                //
                // The typing indicator's visibility is
                //   `bridge.isActiveMessage && (!hasVisibleContent || message.isAwaitingModelResponse)`
                // and BOTH of those inner terms are derived from `message`, not
                // from the bridge — `hasVisibleContent` walks `message.blocks`.
                // `FooterHeightShape` only samples bridge fields, and
                // `updateBridge` is not called when the trigger is a new block
                // arriving, so the shape comparison never runs for this
                // transition.
                //
                // Meanwhile the footer's item identity is `.assistantFooter(msgId)`,
                // which does not change when a block is appended, so the diff is
                // empty for it and UIKit never re-configures the cell (same
                // mechanism as gap 1 in cd50865c). The footer therefore keeps the
                // TALLER height it measured while "Minis is thinking…" was
                // showing, and once the first tool block lands the indicator
                // disappears but the reserved space does not — the blank strip
                // above the tool row that the user reported. It healed only on
                // re-entering the session, i.e. on a cold re-measure.
                //
                // Targeted on purpose: only the footer of the message that just
                // gained a block is invalidated (O(1) per insert, visible cells
                // only, via the same clearCachedHeight + invalidateHeight pair
                // used by the other three gaps). No new full traversal — that
                // would add main-thread hosting-graph re-entries and cut against
                // the FB13213926 series (b4268586 / 81e43b58 / e9d167c2).
                var footerDirtyMessageIds = Set<UUID>()
                for item in inserted {
                    if case .assistantBlock(let msgId, _) = item {
                        footerDirtyMessageIds.insert(msgId)
                    }
                }
                for msgId in footerDirtyMessageIds {
                    invalidateFooterHeightCaches(messageId: msgId)
                }

                cv.layoutIfNeeded()
                snapshotLayout?.suppressContentOffsetAdjustment = false
                isFlushing = false
                let rawMaxOff = cv.contentSize.height - cv.bounds.height + cv.adjustedContentInset.bottom
                let maxOff = max(0, rawMaxOff)
                if newItems.count < oldCount && cv.contentOffset.y > maxOff {
                    cv.setContentOffset(CGPoint(x: 0, y: maxOff), animated: false)
                    // After shrink, content may fall into the sub-viewport
                    // overflow region — re-evaluate compensation so any
                    // previously-inflated top inset relaxes back to base.
                    // Shrink (delete/clear) — contentSize dropped, any inset
                    // accumulated from streaming-time GROW is no longer needed
                    // and would leave a permanent blank gap at the bottom.
                    // forceRelax bypasses the monotonic guard.
                    applySubViewportCompensation(caller: "snapshot-shrink", forceRelax: true)
                } else if scrollMode == .autoScrolling && maxOff > 0 {
                    cv.contentOffset.y = maxOff
                    // Deferred pin-to-bottom: UIHostingConfiguration self-sizing may
                    // complete asynchronously after layoutIfNeeded(), updating contentSize
                    // via KVO. But if another applySnapshot starts before that KVO fires,
                    // isFlushing suppresses it. The coalesced scroll (80ms) catches the
                    // final contentSize and corrects any undershoot.
                    scheduleCoalescedScroll()
                } else {
                    // Sub-viewport (rawMaxOff <= 0) or non-autoScrolling: keep
                    // the top-inset compensation tracking contentSize so the
                    // last cell stays pinned to the overlay top.
                    applySubViewportCompensation(caller: "snapshot-subVP")
                }
                // Sync isNearBottom after snapshot apply. applySnapshot runs
                // under isFlushing=true, which suppresses the contentSize KVO
                // observer — so the KVO-side sync we added doesn't run here.
                // Without this, contentSize can grow past the visible area
                // (sub-viewport overflow) without anyone updating vm.isNearBottom,
                // leaving the scroll-to-bottom button hidden when it should appear.
                if let vm = self.vm {
                    let nb = isNearBottom()
                    if vm.isNearBottom != nb {
                        vm.isNearBottom = nb
                    }
                }
                syncScrollFlags()
            } else {
                snapshotLayout?.suppressContentOffsetAdjustment = false
                isFlushing = false
            }
        }

        /// Invalidate user rows only; assistant metadata edits must not flush the list.
        private func refreshUserAvatarRows() {
            userBubbleHeightCache.removeAll()
            guard let cv = viewController?.collectionView,
                  let layout = viewController?.messageListLayout,
                  let ds = dataSource, let messages = vm?.messages else { return }
            var snapshot = ds.snapshot()
            let userIDs = Set(messages.filter { $0.role == .user && $0.agentCallback == nil }.map(\.id))
            let items = snapshot.itemIdentifiers.filter {
                if case .wholeMessage(let id) = $0 { return userIDs.contains(id) }
                return false
            }
            guard !items.isEmpty else { return }
            performHostingHeightChange(preserveVisibleAnchor: true) {
                for item in items {
                    guard let ip = ds.indexPath(for: item) else { continue }
                    let key = Self.contentKey(for: item, messages: messages, messageIndex: messageIndex)
                    layout.invalidateMemo(forKey: key)
                    layout.invalidateHeight(at: ip.item, discardPrecalc: true)
                    (cv.cellForItem(at: ip) as? SelfSizingCell)?.clearCachedHeight()
                }
                snapshot.reconfigureItems(items)
                (cv as? NoAnimationCollectionView)?.isApplyingSnapshot = true
                ds.apply(snapshot, animatingDifferences: false)
                (cv as? NoAnimationCollectionView)?.isApplyingSnapshot = false
                // Clear BOTH sides of reconfigure, as in remeasureVisibleCells.
                for item in items {
                    guard let ip = ds.indexPath(for: item) else { continue }
                    (cv.cellForItem(at: ip) as? SelfSizingCell)?.clearCachedHeight()
                }
                layout.invalidateLayout()
            }
        }

        private func reconfigureAllCells() {
            viewController?.messageListLayout?.clearHeightCache()
            // [T-ios-listsessions-perf] Not cleared: the font size is IN the
            // key, so the post-change measurements miss and re-measure while
            // the pre-change entries simply age out of the LRU. Clearing would
            // throw away every other session's still-valid heights to solve a
            // problem the key already solves.
            userBubbleHeightCache.removeAll()
            reconfigureVisibleCells()
        }

        /// Reconfigure all cells without clearing the height cache.
        /// Used after compact to update opacity without losing measured heights.
        private func reconfigureVisibleCells() {
            var snapshot = dataSource.snapshot()
            let items = snapshot.itemIdentifiers
            guard !items.isEmpty else { return }
            snapshot.reconfigureItems(items)
            (viewController?.collectionView as? NoAnimationCollectionView)?.isApplyingSnapshot = true
            dataSource.apply(snapshot, animatingDifferences: false)
            (viewController?.collectionView as? NoAnimationCollectionView)?.isApplyingSnapshot = false
        }

        // MARK: - Accurate Height Measurement

        /// Measure the rendered height of an NSAttributedString using TextKit's
        /// full layout engine (NSLayoutManager + NSTextContainer). This correctly
        /// handles NSTextAttachment subclasses (tables, code blocks, images) by
        /// calling attachmentBounds() during layout, unlike boundingRect() which
        /// uses the attachment's 1×1px placeholder image.
        /// [T-ios-decel-inv-estimate-calibration] Measure with the REAL render
        /// engine: an offscreen SelectableMarkdownTextView (MinisLayoutManager +
        /// 4/4 textContainerInset), exactly what the live cell hosts. The
        /// previous bare-NSLayoutManager measure drifted +4..+21pt on ~30% of
        /// blocks (multi-paragraph / emoji-heading content) — debug.measureCompare
        /// ground truth showed the drift is engine-internal (usesFontLeading was
        /// ruled out: identical results), so no formula over the bare engine can
        /// close it. Measuring with the same engine is exact BY CONSTRUCTION.
        /// Cost: avg 1.4ms/block (vs 0.67ms bare), cached by content in
        /// attrStringHeightCache (see HeightCacheKey — keyed on the markdown
        /// source plus width and font size, NOT the attributed string's
        /// identity), main-thread only (seed loop already is).
        ///
        /// RETURNS the full text-view height INCLUDING its 8pt vertical insets
        /// (4 top + 4 bottom) — callers add only the SwiftUI wrapper's
        /// .padding(.vertical, 2) (+4), NOT the historical +8.
        static func measureAttributedStringHeight(_ attrStr: NSAttributedString, width: CGFloat) -> CGFloat {
            // Watchdog guard: UITextView.sizeThatFits is near-O(n²) in line
            // count (the 29k-char / 8-10s SLOW MEASURE history,
            // T-ios-longreply-boundingRect-watchdog). Above the cap, fall back
            // to the linear bare-NSLayoutManager measure and accept its small
            // drift — on a 10000pt+ cell a ±20pt error is invisible.
            guard attrStr.length <= 8000 else {
                let storage = NSTextStorage(attributedString: attrStr)
                let container = NSTextContainer(size: CGSize(width: width, height: .greatestFiniteMagnitude))
                container.lineFragmentPadding = 0
                let lm = NSLayoutManager()
                lm.addTextContainer(container)
                storage.addLayoutManager(lm)
                lm.ensureLayout(for: container)
                // +8 = the text view insets the tv path includes natively.
                return ceil(lm.usedRect(for: container).height) + 8
            }
            measureTextView.attributedText = attrStr
            let size = measureTextView.sizeThatFits(
                CGSize(width: width, height: .greatestFiniteMagnitude))
            return ceil(size.height)
        }

        /// Shared offscreen measurement text view (main-thread only).
        private static let measureTextView = SelectableMarkdownTextView()

        /// [T-ios-user-msg-estimate-tail-jitter] Accurate height for a USER
        /// message cell, measured with the SAME font / wrap width / paddings as
        /// `ChatMessageRow.userRow` renders, so the precalc lands the cell at its
        /// true height (the coarse char-count estimator was ~10pt short, which
        /// grew contentSize mid-decel and caused the stop-then-twitch tail jank).
        /// Returns nil for attachment-only / empty text (caller falls back to the
        /// coarse estimate). Cached by content|width|fontsize.
        ///
        /// Layout constants mirror AIChatView.userRow:
        ///   - font: .system(size: scaledMessage(16.5))
        ///   - bubble: .padding(.horizontal,14) .padding(.vertical,10)  → +20 height, -28 width
        ///   - row:   HStack { Spacer(minLength: 60); VStack(spacing:6){ attachments?; bubble } }
        ///   - cell:  .padding(.horizontal, 16) on the whole row
        /// No on-screen view is touched; pure TextKit measurement (usedRect).
        static func measureUserBubbleHeight(for message: ChatMessage, cvWidth: CGFloat,
                                            cache: inout [String: CGFloat]) -> CGFloat? {
            let receiptHeight: CGFloat = message.turnContinuationBlock == nil ? 0 : 52
            // [T-p3-agent-callback-cell] Callback cards have a fixed height.
            if message.agentCallback != nil { return AgentCallbackCellView.rowHeight + receiptHeight }
            // userDisplayText: strip the <user-attached-files> block, trim.
            var text = message.content
            if let start = text.range(of: "<user-attached-files>") {
                let end = text.range(of: "</user-attached-files>")
                let endBound = end?.upperBound ?? text.endIndex
                text = String(text[text.startIndex..<start.lowerBound] + text[endBound...])
                    .trimmingCharacters(in: .whitespacesAndNewlines)
            }

            let attachCount = message.attachments.isEmpty
                ? message.inputAttachments.count : message.attachments.count

            // [T-ios-user-attach-estimate-mismatch] Attachment tile block, from
            // the SAME constants the renderer uses (UserAttachmentList).
            //
            // This was `rows * 70 + 6` with a `70`-pitch row count, while the
            // renderer draws 64pt tiles with 6pt FlowLayout spacing — a +6pt
            // over-estimate per row on EVERY image bubble, and a row-count
            // disagreement near width boundaries. `70` appeared nowhere in the
            // rendering code; it was estimator-only drift.
            let fontSize = FontSettings.shared.scaledMessage(16.5)
            // [T-ios-queued-bubble-withdraw-width] A QUEUED message renders a
            // withdraw button beside the bubble:
            //
            //     HStack(spacing: 6) { Text(...).padding(.horizontal, 14)
            //                          if isQueued { Button(xmark, size 22) } }
            //
            // (ChatMessageViews.swift userRow). That button and its spacing eat
            // ~28pt of the row, so the text actually wraps 28pt NARROWER than
            // this estimate assumed — the estimate counted fewer lines than the
            // render produces, the cell was laid out too short, and SwiftUI
            // truncated the Text to fit (one line + ellipsis, with the
            // attachment tiles spilling over neighbouring rows).
            //
            // This is why the bug looked intermittent and "self-healed": the
            // button exists ONLY while the message is queued. Once the send
            // queue drains, `isQueued` flips false, the button disappears, and
            // any later re-measure lands on the correct height — so scrolling
            // or re-entering the session appeared to fix it, while every newly
            // sent message reproduced it.
            //
            // Under-estimates are the harmful direction (over-estimates merely
            // leave a gap); subtract the button when it is actually rendered.
            // Avatar + gap borrow 36pt from the 60pt spacer, so wrap widths stay unchanged.
            let avatarHeight: CGFloat = SoulStore.cachedMetadata.userIcon.isEmpty ? 0 : 28
            let withdrawButtonWidth: CGFloat = message.isQueued ? (22 /*icon*/ + 6 /*HStack spacing*/) : 0
            let usableTextWidth = max(cvWidth - 32 /*cell*/ - 60 /*Spacer*/ - 28 /*bubble pad*/ - withdrawButtonWidth, 80)

            let attachH = UserAttachmentTileMetrics.blockHeight(
                count: attachCount,
                availableWidth: cvWidth - 32 /*cell*/ - 60 /*Spacer*/
            )

            guard !text.isEmpty else {
                // Attachment-only message: return tiles height if any, else nil
                // so the caller uses the coarse estimate (covers oddball cases).
                // Avatar-only rows still need their 28pt circle + 8pt row padding.
                if avatarHeight > 0 { return max(attachH, avatarHeight + 8) + receiptHeight }
                return attachCount > 0 ? attachH + receiptHeight : (receiptHeight > 0 ? receiptHeight : nil)
            }

            // `usableTextWidth` is part of the key, so the queued vs sent forms
            // (which differ by the withdraw button's 28pt) can't share a cached
            // measurement — the entry is invalidated implicitly when the queue
            // drains. Stated here because that is load-bearing, not incidental.
            let key = "\(text.count)|\(Int(usableTextWidth))|\(Int(fontSize))|\(attachCount)|\(text.hashValue)" + (receiptHeight > 0 ? "|receipt" : "") + (avatarHeight > 0 ? "|avatar" : "")
            if let cached = cache[key] {
                return cached
            }

            // [T-ios-user-msg-estimate-tail-jitter] Measure with UILabel, NOT raw
            // NSLayoutManager.usedRect. SwiftUI `Text` lays each line at the
            // font's full line-height box (with default leading); a bare
            // NSLayoutManager usedRect is ~2-3pt/line TIGHTER, so it
            // under-estimated by ~7pt on a multi-line bubble — and an
            // UNDER-estimate is exactly what makes the cell lay out short, so
            // SwiftUI Text truncates with "..." during scroll then visibly
            // expands at settle (the user-reported symptom). UILabel
            // (numberOfLines=0, byWordWrapping) reproduces SwiftUI Text's
            // Cheap TextKit measurement (boundingRect). NOTE: this gives the
            // font's TextKit line height (~fontSize×1.21), which is ~2.4pt/line
            // SHORTER than SwiftUI Text's rendered line box — so it slightly
            // under-estimates multi-line bubbles. We accept that here because the
            // real "…→expand" jitter is NOT primarily this residual (proven: every
            // measurement engine still left the symptom); the actual cause is
            // being investigated separately. Keep the measurement cheap.
            let font = UIFont.systemFont(ofSize: fontSize)
            let attr = NSAttributedString(string: text, attributes: [.font: font])
            let bounds = attr.boundingRect(
                with: CGSize(width: usableTextWidth, height: .greatestFiniteMagnitude),
                options: [.usesLineFragmentOrigin, .usesFontLeading],
                context: nil
            )
            let textH = ceil(bounds.height)
            // [T-ios-decel-inv-estimate-calibration → superseded] There used to
            // be a CJK-gated flat +7 here, calibrated from CJK samples that
            // measured +6.3–7.0 taller than this estimate and attributed to
            // "SwiftUI Text gives PingFang-fallback lines a taller box". The
            // row-chrome measurement below shows that reading was wrong: those
            // bubbles were short by the script-independent row constant, and
            // gating the correction on CJK is precisely what left Latin bubbles
            // 7pt short. Superseded by `rowChrome`, applied unconditionally.
            //
            // [T-ios-user-bubble-row-chrome] The row wrapper costs a CONSTANT
            // 7pt that this estimator never accounted for, so a Latin user
            // bubble was seeded 7pt SHORT — the harmful direction (the cell
            // lays out short, so SwiftUI Text truncates / the layout
            // under-reserves, and the correction on re-measure is the blank
            // strip around the message the user reported).
            //
            // Measured on device (iPhone 11), estimate vs the height the cell
            // actually needs, via [BottomGapDiag][user-bubble-estimate] paired
            // with [BottomGapDiag][seed-drift]:
            //
            //   Latin   18ch  1 line : est   42.0 → cell   49.0  (-7.0)
            //   Latin  500ch 20 lines: est  439.0 → cell  445.5  (-6.5)
            //   Latin 1135ch 49 lines: est 1065.0 → cell 1072.0  (-7.0)
            //
            // CONSTANT, not per-line. A throwaway probe isolated where it comes
            // from: boundingRect == UILabel (engineDelta +0.0) and the isolated
            // SwiftUI bubble == textH + 20 exactly (chromeMiss +0.0), while the
            // REAL ChatMessageRow measured textH + 20 + 7 (rowVsEst +7.0). The
            // text engine and the bubble padding were already correct; the miss
            // is entirely the row structure around them.
            //
            // This also explains — and replaces — the old "CJK correction". That
            // was a flat +7 gated on CJK presence, calibrated from a handful of
            // CJK samples that landed +7 taller than the estimate. It was never
            // about the script: those bubbles were short by the SAME row chrome
            // every bubble is short by, and gating it on CJK is exactly why
            // Latin bubbles kept the -7 and produced this report. Proven by
            // adding the row constant while the CJK term was still in: a CJK
            // bubble then over-reserved by precisely 7pt
            // (est 870 → cell 863, `dir=RESERVED-TOO-MUCH`), i.e. the two terms
            // were double-counting one 7pt. So the CJK special case is dropped
            // and the correction becomes unconditional.
            //
            // Why the report says "long messages": the shortfall is the same 7pt
            // at every length, but on a screen-filling bubble the re-measure
            // relayouts a full-height row (visible blank strip), while on a 42pt
            // bubble it is absorbed silently.
            let rowChrome: CGFloat = 7
            // bubble vertical padding (10*2) + row chrome + attachment block + 1pt safety.
            let total = max(textH + 20 + rowChrome + attachH + 1, avatarHeight + 8) + receiptHeight
            cache[key] = total
            #if DEBUG
            // [BottomGapDiag][user-bubble-estimate] Cheap trace of what this
            // estimator produced; pairs with [BottomGapDiag][seed-drift] at the
            // PLAF site, which prints the height the cell ACTUALLY needs. The
            // two together are what localised the constant 7pt row chrome, and
            // they stay as the regression tripwire (a future +N drift shows up
            // as a non-zero delta immediately).
            AppLogger(category: "BottomGapDiag").info(
                "[BottomGapDiag][user-bubble-estimate] chars=\(text.count) "
                + "textH=\(String(format: "%.1f", textH)) attachH=\(String(format: "%.1f", attachH)) "
                + "total=\(String(format: "%.1f", total)) "
                + "w=\(String(format: "%.0f", usableTextWidth))")
            #endif
            return total
        }


        // MARK: - Height Estimation

        /// [T-ios-scroll-decel-height-drift] The owning message id for a list
        /// item (used to detect the actively streaming message so its cells are
        /// excluded from the height memo).
        static func messageId(of item: MessageListItem) -> UUID? {
            switch item {
            case .wholeMessage(let id): return id
            case .assistantHeader(let id): return id
            case .assistantFooter(let id): return id
            case .assistantBlock(let mid, _): return mid
            case .toolCallGroup(let mid, _): return mid
            }
        }

        /// [T-ios-earlier-stream-seed-freeze] Ids of every assistant message
        /// whose content can still GROW right now — not just the newest one.
        ///
        /// This is the same rule the layout's `streamingCellRanges` uses
        /// (612dddf7, "[T-stream-hover-earlier-streaming]"): with queued-turn
        /// interrupts, an EARLIER assistant message can still be receiving
        /// content through a running/streaming tool block while a newer turn
        /// streams text. Extracted into one helper because the two places that
        /// need it had drifted apart — the seed/memo exclusion in
        /// `configureCell` still tested only `messages.last`, so a growing
        /// earlier message was treated as settled history and got frozen at a
        /// stale height (see the call site for the resulting overlap).
        static func latestAssistantMessage(in messages: [ChatMessage]) -> ChatMessage? {
            messages.last(where: { $0.role == .assistant })
        }

        static func liveAssistantMessageIds(messages: [ChatMessage], isProcessing: Bool) -> Set<UUID> {
            guard isProcessing else { return [] }
            var ids: Set<UUID> = []
            let latestAssistant = latestAssistantMessage(in: messages)
            if let latestAssistant {
                ids.insert(latestAssistant.id)
            }
            for msg in messages where msg.role == .assistant && msg.id != latestAssistant?.id {
                let hasLiveTool = msg.blocks.contains { blk in
                    switch blk.toolStatus {
                    case .running, .streaming: return true
                    default: return false
                    }
                }
                if hasLiveTool { ids.insert(msg.id) }
            }
            return ids
        }

        /// [T-ios-scroll-decel-height-drift] Stable per-content key for the
        /// measured-height memo, keyed by item identity AND a cheap content
        /// fingerprint (content length / attachment count). The fingerprint makes
        /// the key CHANGE when the content changes height without changing
        /// identity — streaming append, async image/attachment load, tool output
        /// growth — so a stale (shorter, mid-stream) height can't be seeded onto
        /// a now-taller cell. Combined with the width-gated lookup (rotation) and
        /// clearHeightCache (session switch / font-size change), this closes the
        /// memo's staleness paths. Font size is NOT in the key because a font
        /// change routes through clearHeightCache (wipes the whole memo).
        #if DEBUG
        /// [T-ios-scroll-metrics-ring] Stable content-hash identity for a cell.
        /// Unlike contentKey (built on runtime UUIDs, regenerated when history
        /// paging reloads message objects), this survives object regeneration:
        /// same rendered content → same tag. Used ONLY by the scroll-metrics
        /// ring so one cell's height trajectory can be followed across
        /// seed/measure/inv/flush events and across reload generations.
        static func stableCellTag(for item: MessageListItem, messages: [ChatMessage], messageIndex: [UUID: Int]) -> String {
            func digest(_ s: String) -> String {
                var h: UInt32 = 5381
                for b in s.prefix(96).utf8 { h = (h &* 33) &+ UInt32(b) }
                return String(h, radix: 36)
            }
            func msg(_ id: UUID) -> ChatMessage? {
                guard let i = messageIndex[id], i < messages.count else { return nil }
                return messages[i]
            }
            switch item {
            case .wholeMessage(let id):
                let c = msg(id)?.content ?? ""
                return "w#\(digest(c))#\(c.count)"
            case .assistantHeader(let id):
                let c = msg(id)?.blocks.first?.content ?? ""
                return "h#\(digest(c))"
            case .assistantFooter(let id):
                let c = msg(id)?.blocks.first?.content ?? ""
                return "f#\(digest(c))"
            case .assistantBlock(let mid, let bid):
                guard let b = msg(mid)?.displayBlocks.first(where: { $0.id == bid }) else { return "b#?" }
                let c = b.content
                return "b#\(digest(c))#\(c.count)#\(b.kind)"
            case .toolCallGroup(let mid, let fid):
                return "g#\(mid.uuidString)#\(fid.uuidString)"
            }
        }
        #endif

        static func contentKey(for item: MessageListItem, messages: [ChatMessage], messageIndex: [UUID: Int]) -> String {
            func msg(_ id: UUID) -> ChatMessage? {
                guard let i = messageIndex[id], i < messages.count else { return nil }
                return messages[i]
            }
            switch item {
            case .wholeMessage(let id):
                // [T-hang-snapshot-key-cost] utf8.count, not count.
                //
                // `String.count` is grapheme-cluster counting: it walks the
                // whole string and, for CJK text, runs the grapheme breaking
                // algorithm over every scalar. This key is recomputed for EVERY
                // item on EVERY snapshot pass, so on a 120k-token session the
                // main thread re-counted a few hundred KB of Chinese text
                // several times a second. The device hang samples
                // (2026-10-26 07:56) pinned the main thread inside
                // `contentKey` → `_CFStringCheckAndGetCharacterAtIndex` and then
                // the scene-update watchdog killed the app at 20 s.
                //
                // utf8.count is O(1) for native Swift strings and still changes
                // whenever the text does — which is all this key needs (it is a
                // length fingerprint, never the text itself).
                let n = msg(id)?.content.utf8.count ?? 0
                let a = msg(id)?.attachments.count ?? 0
                let avatarSuffix = msg(id)?.role == .user && msg(id)?.agentCallback == nil
                    && !SoulStore.cachedMetadata.userIcon.isEmpty ? ":avatar" : ""
                return "w:\(id.uuidString):\(n):\(a)" + (msg(id)?.turnContinuationBlock == nil ? "" : ":receipt") + avatarSuffix
            case .assistantHeader(let id):
                return "h:\(id.uuidString)"
            case .assistantFooter(let id):
                return "f:\(id.uuidString)"
            case .assistantBlock(let mid, let bid):
                let block = msg(mid)?.displayBlocks.first(where: { $0.id == bid })
                let n = block?.content.utf8.count ?? 0
                return "b:\(mid.uuidString):\(bid.uuidString):\(n)" + ToolDetailsDisplayPolicy.cacheSuffix(isTool: block?.kind.isToolKind == true)
            case .toolCallGroup(let mid, let fid):
                return "g:\(mid.uuidString):\(fid.uuidString)"
            }
        }

        /// Legacy 3-arg form for call sites outside the snapshot pass, where no
        /// index or shared cache is at hand.
        static func estimateItemHeight(_ item: MessageListItem, messages: [ChatMessage], width: CGFloat) -> CGFloat {
            var cache: [String: CGFloat] = [:]
            return estimateItemHeight(item, messages: messages, width: width,
                                      messageIndex: nil, cache: &cache)
        }

        /// [T-hang-snapshot-key-cost] Full form used by the snapshot pass.
        ///
        /// Two costs removed here, both visible in the 2026-10-26 07:56 hang
        /// samples:
        ///
        /// 1. `messages.first(where:)` per item made the estimate pass O(items ×
        ///    messages); `messageIndex` is already built by applySnapshot, so the
        ///    lookup is O(1) now.
        /// 2. The `.user` branch really measures text with a UILabel — and the
        ///    old code handed it a fresh `throwaway` dictionary on every call, so
        ///    every user bubble in the transcript was re-measured on EVERY pass.
        ///    Entering a long session therefore paid for hundreds of text
        ///    measurements before the first frame. It now shares the caller's
        ///    persistent `userBubbleHeightCache`, which is cleared when the
        ///    session changes.
        static func estimateItemHeight(_ item: MessageListItem, messages: [ChatMessage], width: CGFloat,
                                       messageIndex: [UUID: Int]?,
                                       cache: inout [String: CGFloat]) -> CGFloat {
            func lookup(_ id: UUID) -> ChatMessage? {
                if let messageIndex, let i = messageIndex[id], i < messages.count {
                    return messages[i]
                }
                return messages.first(where: { $0.id == id })
            }
            let scale = FontSettings.shared.scaledMessage(16)
            let lineHeight = scale * 1.4
            // [T-ios-user-attach-estimate-mismatch] The former `hPad` local died
            // with the `.user` branch's coarse tile arithmetic — the attachment
            // block now comes from UserAttachmentTileMetrics, which derives its
            // own available width. `estimateTextBlockHeight` keeps its own copy.

            switch item {
            case .wholeMessage(let msgId):
                guard let msg = lookup(msgId) else { return 44 }
                switch msg.role {
                case .compactDivider: return 44
                case .systemInfo: return 36
                case .user:
                    // [T-ios-user-msg-estimate-tail-jitter] Use the SAME accurate
                    // UILabel-based measurement as the precalc path, NOT the coarse
                    // char-count heuristic. The heuristic (cpl = tw/(scale*0.55))
                    // under-counts lines — a 3-line message estimated as 2 lines —
                    // so when this estimate is the height used during a fast scroll
                    // / offscreen pass (before precalc lands, or via the
                    // configureCell/prefetch estimate fallback), the
                    // UIHostingConfiguration lays the Text into a 2-line box and
                    // SwiftUI truncates it to "2 lines + …"; at settle the real
                    // measure returns 3 lines and the cell visibly expands, jolting
                    // the whole page. Routing the estimate through the accurate
                    // measurement makes the offscreen height already 3 lines, so the
                    // Text never truncates and there is nothing to expand.
                    if let h = Self.measureUserBubbleHeight(for: msg, cvWidth: width, cache: &cache) {
                        return h
                    }
                    // Fallback (empty/attachment-only): coarse heuristic.
                    //
                    // [T-ios-user-attach-estimate-mismatch] Two fixes here:
                    //  1. Same 70-vs-64 correction as measureUserBubbleHeight —
                    //     use the shared tile metrics rather than a local guess.
                    //  2. Count `inputAttachments` when `attachments` is empty,
                    //     matching measureUserBubbleHeight. A queued image-only
                    //     message (attachments not yet populated) previously
                    //     estimated 0 + 44 = 44pt against a real ~70pt — a 26pt
                    //     UNDER-estimate, the harmful direction and by far the
                    //     largest of the three errors in this path.
                    let attachCount = msg.attachments.isEmpty
                        ? msg.inputAttachments.count : msg.attachments.count
                    let imgH = UserAttachmentTileMetrics.blockHeight(
                        count: attachCount,
                        availableWidth: width - 32 /*cell*/ - 60 /*Spacer*/
                    )
                    return imgH + 44
                case .assistant: return 200
                }
            case .assistantHeader:
                return 28
            case .assistantBlock(let msgId, let blockId):
                guard let msg = lookup(msgId),
                      let block = msg.displayBlocks.first(where: { $0.id == blockId }) else { return 44 }
                switch block.kind {
                case .text:
                    if let attrStr = block.cachedAttributedString {
                        let textWidth = max(width - 32, 100)
                        // [T-ios-longreply-boundingRect-watchdog] CTFramesetter instead
                        // of NSAttributedString.boundingRect. estimateItemHeight runs
                        // in prefetch/scroll-back for every not-yet-measured cell;
                        // boundingRect's TextKit1 layout is near-O(n²) in line count
                        // and could burn hundreds of ms per cell (watchdog risk on
                        // long history). CTFramesetter is 70–700× faster with the same
                        // height (±1pt). This is only a layout ESTIMATE, and the .text
                        // block's cachedAttributedString is attachment-free markdown
                        // text (attachments render as separate blocks), so it's safe.
                        let textH = SelectableMarkdownView.ctFramesetterHeight(for: attrStr, width: textWidth)
                        // +12 = text view insets (8) + SwiftUI wrapper vertical
                        // padding (4). This CT path is the coarse prefetch
                        // fallback; the seed loop's precalc uses the exact
                        // render-engine measure (measureAttributedStringHeight).
                        return textH + 12
                    }
                    return Self.estimateTextBlockHeight(block.content, width: width, scale: scale, lineHeight: lineHeight)
                case .thinking:
                    // Header (icon 14pt or label 13pt) + vPad 10·2 + capsule border ≈ 36pt,
                    // + 4pt block-wrapper vertical padding = 40 (same calibration as tool
                    // capsules, [T-ios-decel-inv-estimate-calibration]).
                    // When expanded, content area adds up to 300pt of inner text + 10pt bottom pad.
                    let headerH: CGFloat = 40
                    guard block.isThinkingExpanded, !block.content.isEmpty else {
                        return headerH
                    }
                    let innerWidth = max(width - 24, 100)         // 12pt horizontal pad each side
                    let innerLineHeight: CGFloat = 13 * 1.4 + 3   // .lineSpacing(3) on 13pt font
                    let lines = block.content.split(separator: "\n", omittingEmptySubsequences: false)
                    var textH: CGFloat = 0
                    let cpl = max(1, innerWidth / 7)              // ~7pt per CJK/wide glyph at 13pt
                    for line in lines {
                        let wrapped = max(1, ceil(CGFloat(line.count) / cpl))
                        textH += wrapped * innerLineHeight
                    }
                    let contentH = min(textH + 10, 300)            // ScrollView capped at 300pt
                    let total = headerH + contentH
                    return total
                // [T-ios-decel-inv-estimate-calibration] Tool capsules measure exactly
                // 36pt: ToolCapsuleView has NO vertical padding (unlike .text/.thinking,
                // which add .padding(.vertical, 2) → +4). The debug.scrollMetrics ring
                // proved the split: with 40 here, every real tool capsule corrected
                // 40→36 (-4) mid-decel; the +4 growths that motivated 40 were actually
                // collapsed THINKING blocks (handled above with headerH = 40).
                case .readImageTool: return CGFloat(ToolDetailsDisplayPolicy.rowHeight())
                // [T-subagent-control-capsule] A delegateTool block is one of
                // two very different views, and estimating both at 36 left a
                // visible gap under every one of them.
                //
                // A CONTROL call (status / steer / resume / cancel) renders as
                // an ordinary ToolCapsuleView — 36pt, like the default below.
                // A real delegation renders HelperBlockView, a two-line card
                // with 12pt of vertical padding per side, which measures ~58pt.
                // Estimating the card at 36 seeded every delegate cell short;
                // the correction that followed was applied to the cell but the
                // extra space stayed reserved around it.
                case .delegateTool:
                    // `isControlOnly`, not `controlSummary`: same answer, and
                    // this runs per item on a layout hot path — no point
                    // building a localized label just to discard it.
                    return CGFloat(ToolDetailsDisplayPolicy.rowHeight(isHelperCard: !HelperBlockInfo.isControlOnly(block)))
                case .info:
                    if block.turnContinuation != nil { return 44 }
                    let lineCount = max(1, block.content.components(separatedBy: "\n").count)
                    return CGFloat(20 + lineCount * 16)
                case .questionCard:
                    // [T-115-ask-card] Coarse mirror of QuestionCardView:
                    // header row + per-question text/input/option rows + submit
                    // + footnote while waiting; condensed answer-summary rows
                    // once answered. The measured height corrects on layout.
                    return Self.estimateQuestionCardHeight(block, width: width)
                default: return CGFloat(ToolDetailsDisplayPolicy.rowHeight())  // Tool capsule; default OFF remains 36
                }
            case .assistantFooter:
                return 4
            case .toolCallGroup:
                // [T-115-collapse-tools] Fixed-height summary row; no markdown.
                return ToolGroupRowView.rowHeight
            }
        }

        static func estimateTextBlockHeight(_ content: String, width: CGFloat, scale: CGFloat, lineHeight: CGFloat) -> CGFloat {
            // Whitespace-only markdown renders no visible Text view. Keep the
            // estimator aligned with AssistantBlockView and snapshot seeding.
            guard !content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return 0 }
            let hPad: CGFloat = 80
            let tw = max(width - hPad, 100)
            let cpl = tw / (scale * 0.5)
            var total: CGFloat = 4

            let lines = content.split(separator: "\n", omittingEmptySubsequences: false)
            var i = 0
            while i < lines.count {
                let line = lines[i]
                let trimmed = line.trimmingCharacters(in: .whitespaces)

                // Fenced code block
                if trimmed.hasPrefix("```") {
                    var codeLines = 0
                    i += 1
                    while i < lines.count {
                        let cl = lines[i].trimmingCharacters(in: .whitespaces)
                        if cl.hasPrefix("```") { i += 1; break }
                        codeLines += 1
                        i += 1
                    }
                    total += 32 + CGFloat(max(codeLines, 1)) * 18 + 24
                    continue
                }

                // Table
                if trimmed.hasPrefix("|") && trimmed.contains("|") {
                    var tableRows = 0
                    while i < lines.count {
                        let tl = lines[i].trimmingCharacters(in: .whitespaces)
                        if tl.hasPrefix("|") && tl.contains("|") {
                            if !tl.contains("---") { tableRows += 1 }
                            i += 1
                        } else {
                            break
                        }
                    }
                    total += CGFloat(max(tableRows, 1)) * 36 + 16
                    continue
                }

                // Horizontal rule
                if trimmed == "---" || trimmed == "***" || trimmed == "___" {
                    total += 16
                    i += 1
                    continue
                }

                // Image
                if trimmed.hasPrefix("![") && trimmed.contains("](") {
                    total += Self.estimateMarkdownImageHeight(line: trimmed, containerWidth: tw)
                    i += 1
                    continue
                }

                // Math block
                if trimmed == "$$" {
                    i += 1
                    while i < lines.count && lines[i].trimmingCharacters(in: .whitespaces) != "$$" {
                        i += 1
                    }
                    i += 1
                    total += 80
                    continue
                }

                // Regular text
                if trimmed.isEmpty {
                    total += lineHeight * 0.5
                } else {
                    let charCount = CGFloat(trimmed.count)
                    let wrappedLines = max(1, ceil(charCount / cpl))
                    total += wrappedLines * lineHeight
                }
                i += 1
            }

            // [T-ios-stream-bubble-spacing] +4 to match the measured-path baseline
            // (cachedAttributedString branch returns usedRect + 8; this heuristic
            // seeds total = 4, so it ran 4pt short). Centralizing the compensation
            // HERE — rather than at one applySnapshot call site — means EVERY
            // consumer (applySnapshot precalc, configureCell's estimate, and the
            // prefetch estimate) gets the padded height. The earlier per-call-site
            // +4 didn't stick because configureCell re-set the estimate from this
            // function WITHOUT the +4, overwriting it; a streaming cell then laid
            // out ~4pt short and SwiftUI clipped the bubble's .padding(.vertical, 2),
            // so the text looked glued to the bubble edges until a real measure ran.
            return max(total, lineHeight + 4) + 4
        }

        /// [T-115-ask-card] Coarse height estimate for a question card block.
        /// Mirrors QuestionCardView's layout: header (~34) + per-question rows
        /// (text 19/line + 40pt input OR 34pt option row each) + submit (~42)
        /// + footnote (~24) while waiting; condensed answer-summary rows (~30
        /// each) once answered / unconfirmed. The real measured height
        /// corrects this on layout, so precision here only affects pre-layout
        /// scroll jumpiness, not final rendering.
        static func estimateQuestionCardHeight(_ block: AssistantBlock, width: CGFloat) -> CGFloat {
            // [T-user-ask] Official user_ask card (not the legacy question_card
            // payload): coarse estimate of the pending / resolved card. The
            // real measured height corrects it on layout, as before.
            if !UserAskCardModel.isLegacyPayload(block.content) {
                let results = UserAskCardModel.results(block.content)
                if !results.isEmpty { return 64 }            // resolved: one collapsed summary line
                if let request = UserAskCardModel.request(block), let q = request.questions.first {
                    var h: CGFloat = 52                       // header + paddings
                    let cpl = max(10, max(width - 56, 180) / 14)
                    h += max(1, ceil(CGFloat(q.question.count) / cpl)) * 20
                    if q.type == .confirm {
                        h += 44 + 44 + 44 + 20               // impact line + cancel-reason row + action bar
                    } else {
                        h += CGFloat((q.options ?? []).count) * 48
                        h += q.isOpenEnded ? 48 : 144        // Other (+ You decide + Add a note) rows
                        h += 48                              // Next / Submit
                    }
                    return ceil(h)
                }
                return 84
            }
            let innerWidth = max(width - 56, 180)
            let cpl = max(10, innerWidth / 13)   // ~13pt per CJK/wide glyph at 14pt
            var h: CGFloat = 42                  // header pill row + paddings
            guard let data = block.content.data(using: .utf8),
                  let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
                return 84
            }
            let questions = (obj["questions"] as? [[String: Any]]) ?? []
            let status = (obj["status"] as? String) ?? "pending"
            if status == "answered", let answers = obj["answers"] as? [String: String] {
                if answers.isEmpty {
                    h += 30
                } else {
                    for (qID, _) in answers {
                        _ = qID
                        h += 32
                    }
                }
                return ceil(h + 12)
            }
            for q in questions {
                guard let text = q["question"] as? String, !text.isEmpty else { continue }
                let lines = max(1, ceil(CGFloat(text.count) / cpl))
                h += 6 + lines * 19
                let opts = (q["options"] as? [String]) ?? []
                h += opts.isEmpty ? 42 : CGFloat(opts.count) * 35 + 6
            }
            h += 46   // submit button + its spacing
            h += 24   // timeout footnote
            return ceil(h)
        }

        /// Estimate height for a Markdown image line by checking the image cache.
        /// Falls back to 200pt placeholder if the image hasn't been loaded yet.
        private static func estimateMarkdownImageHeight(line: String, containerWidth: CGFloat) -> CGFloat {
            let maxImageWidth: CGFloat = 400
            // Extract URL from ![alt](url)
            guard let openParen = line.range(of: "]("),
                  let closeParen = line.range(of: ")", range: openParen.upperBound..<line.endIndex) else {
                return 200
            }
            let src = String(line[openParen.upperBound..<closeParen.lowerBound])
            if let cached = NativeMediaImageCache.shared.image(for: src) {
                let imgWidth = min(min(containerWidth, cached.size.width), maxImageWidth)
                let aspect = cached.size.height / max(cached.size.width, 1)
                let maxH = UIScreen.main.bounds.height / 2
                return min(imgWidth * aspect, maxH) + 6
            }
            return 200
        }

        // MARK: - Scroll

        private let nearBottomThreshold: CGFloat = 20

        /// Tighter threshold for *re-acquiring* `.autoScrolling` after a
        /// deliberate user interaction settles. `nearBottomThreshold` (20pt)
        /// is right for *maintaining* the bottom-pin during streaming, but
        /// reusing it to re-arm auto-scroll caused trackpad jitter on iPad:
        /// a tiny two-finger scroll up leaves the offset well within 20pt of
        /// the bottom, so settle flipped straight back to `.autoScrolling`,
        /// the contentSize KVO re-pinned to the bottom, and that fought the
        /// next small scroll — the scrollbar darted up and down. Requiring the
        /// content to be essentially flush with the bottom (≤4pt) means a
        /// deliberate small scroll stays in `.userBrowsing`, while a scroll
        /// that genuinely lands at the bottom still resumes follow-along.
        /// [T-ios-trackpad-scroll-jitter]
        private let reacquireAutoScrollThreshold: CGFloat = 4

        /// [T-ios-wheel-scroll-pin-fight] How far the offset must move UP in one
        /// callback before it counts as the user scrolling away from the bottom.
        ///
        /// Sized to sit above self-sizing noise and below one wheel notch: cells
        /// at the bottom re-measure by roughly +/-1-5pt while TextKit lays out,
        /// images load and tables reflow, and treating that as intent would drop
        /// auto-follow mid-stream. A wheel notch or trackpad flick moves far more.
        private let indirectScrollExitThreshold: CGFloat = 10

        /// [T-ios-wheel-scroll-pin-fight] Is this scroll being driven by an
        /// indirect pointer (mouse wheel, trackpad, iPhone Mirroring) rather
        /// than a finger?
        ///
        /// The scroll view's own pan recognizer answers this precisely: a touch
        /// drag always has at least one touch down while it is active, whereas
        /// indirect scrolling drives the same recognizer with NO touches. So
        /// "recognizer is active AND reports zero touches" is exactly the
        /// indirect case, with no private API and nothing platform-specific.
        ///
        /// This gate is what keeps the fix off touch-only devices entirely: on
        /// a plain iPhone or iPad the condition is never true, so the
        /// auto-follow exit below can never run and behaviour there is
        /// unchanged. It is deliberately the FIRST condition checked.
        ///
        /// Momentum after a trackpad flick still reports zero touches while
        /// decelerating, which is correct -- that is still the user's scroll.
        private static func isIndirectScroll(_ scrollView: UIScrollView) -> Bool {
            let pan = scrollView.panGestureRecognizer
            switch pan.state {
            case .began, .changed, .ended:
                return pan.numberOfTouches == 0
            default:
                // .possible/.failed/.cancelled: not an active user scroll.
                // Momentum frames after an indirect flick arrive with the
                // recognizer ended and no touches, covered by .ended above.
                return scrollView.isDecelerating && pan.numberOfTouches == 0
            }
        }

        /// Previous `scrollViewDidScroll` offset, for the comparison above.
        /// Seeded on every mode change and programmatic jump so the first
        /// callback after one cannot read as a large upward move.
        private var lastDidScrollOffsetY: CGFloat = 0

        /// Whether a list item is part of the given assistant message's span
        /// (block or footer — the header is the span's start, matched
        /// separately). [T-stream-hover-earlier-streaming]
        static func item(_ item: MessageListItem, belongsTo messageId: UUID) -> Bool {
            switch item {
            case .assistantBlock(let mid, _): return mid == messageId
            case .assistantFooter(let mid): return mid == messageId
            case .toolCallGroup(let mid, _): return mid == messageId
            case .wholeMessage, .assistantHeader: return false
            }
        }

        func isNearBottom() -> Bool {
            return isWithinBottom(nearBottomThreshold)
        }

        /// True when the viewport is at (or within `threshold` of) the very top
        /// of the content — the first message's top is showing. Drives the
        /// up-button's hide: once the user has walked all the way up, there's
        /// nowhere further to jump. The top resting offset is
        /// -adjustedContentInset.top (content pinned under the nav bar).
        func isAtContentTop(_ threshold: CGFloat = 8) -> Bool {
            guard let cv = viewController?.collectionView else { return false }
            return cv.contentOffset.y <= -cv.adjustedContentInset.top + threshold
        }

        /// True when the content offset is within `threshold` pt of the
        /// maximum (bottom) offset.
        func isWithinBottom(_ threshold: CGFloat) -> Bool {
            guard let cv = viewController?.collectionView else { return true }
            // Use adjustedContentInset to account for input bar + tool bar overlay insets.
            let maxOffset = cv.contentSize.height - cv.bounds.height + cv.adjustedContentInset.bottom
            return maxOffset - cv.contentOffset.y < threshold
        }

        /// [T-115-chat-search] Scroll the collection view to the message and
        /// flash its cell with a transient highlight. Consumers must change
        /// `jump.nonce` for every user tap (same-message re-jumps included).
        func displayedSearchItems() -> Set<MessageListItem> {
            Set(dataSource?.snapshot().itemIdentifiers ?? [])
        }

        let searchPaint = ChatSearchPaint()
        func clearSearchMark() {
            let paint = searchPaint
            if paint.current != nil {
                DispatchQueue.main.async { [weak paint] in paint?.current = nil }
            }
            searchMark?.removeFromSuperview()
            searchMark = nil
        }

        // Search only the rendered text in this block, never Markdown source offsets.
        // Tables and code represented by attachments fall back to the containing cell.
        private func searchRect(_ jump: MessageSearchJump, in root: UIView) -> CGRect? {
            guard jump.match.key.field == .body else { return nil }
            func find(_ view: UIView) -> SelectableMarkdownTextView? {
                if let text = view as? SelectableMarkdownTextView { return text }
                for child in view.subviews { if let text = find(child) { return text } }
                return nil
            }
            guard let text = find(root), let string = text.text,
                  !string.contains("\u{fffc}") else { return nil }
            let matches = ChatSearchMatcher.nsRanges(of: jump.query, in: string, limit: ChatSearchEngine.perUnitLimit)
            guard matches.indices.contains(jump.match.ordinal) else { return nil }
            let match = matches[jump.match.ordinal]
            guard let start = text.position(from: text.beginningOfDocument, offset: match.location),
                  let end = text.position(from: start, offset: match.length),
                  let range = text.textRange(from: start, to: end) else { return nil }
            let rect = text.firstRect(for: range)
            guard !rect.isNull, !rect.isEmpty else { return nil }
            return text.convert(rect, to: root)
        }

        func handleSearchJump(_ jump: MessageSearchJump) {
            clearSearchMark()
            guard jump.sessionId == vm?.sessionId, ChatSearchLink.allowed(jump.sessionId),
                  jump.match.key.messageId == jump.messageId,
                  let ds = dataSource, let cv = viewController?.collectionView,
                  let ip = ds.indexPath(for: jump.item) else { return }
            scrollMode = .userBrowsing
            cv.scrollToItem(at: ip, at: .centeredVertically, animated: false)
            DispatchQueue.main.async { [weak self] in
                guard let self, self.lastHandledSearchJump == jump, self.vm?.sessionId == jump.sessionId,
                      ChatSearchLink.allowed(jump.sessionId), let cv = self.viewController?.collectionView,
                      let path = self.dataSource?.indexPath(for: jump.item),
                      let cell = cv.cellForItem(at: path), !cv.isDragging else { return }
                let root = cell.contentView
                let rect = self.searchRect(jump, in: root)
                let y = rect?.midY ?? root.bounds.height * jump.fraction
                let targetY = root.convert(CGPoint(x: 0, y: y), to: cv).y
                let inset = cv.adjustedContentInset
                let center = (cv.bounds.height + inset.top - inset.bottom) / 2
                let maximum = cv.contentSize.height - cv.bounds.height + inset.bottom
                cv.setContentOffset(CGPoint(x: cv.contentOffset.x, y: max(-inset.top, min(maximum, targetY - center))), animated: false)
                guard self.dataSource?.itemIdentifier(for: path) == jump.item, cv.cellForItem(at: path) === cell else { return }
                if jump.match.key.blockId == nil, jump.match.key.field == .body {
                    self.searchPaint.current = jump
                    DispatchQueue.main.asyncAfter(deadline: .now() + 3) { [weak self] in
                        if self?.searchPaint.current == jump { self?.searchPaint.current = nil }
                    }
                    return
                }
                let overlay = UIView(frame: rect ?? root.bounds)
                overlay.backgroundColor = UIColor.systemYellow.withAlphaComponent(0.28)
                overlay.isUserInteractionEnabled = false
                overlay.tag = 0x5EAC
                root.addSubview(overlay)
                self.searchMark = overlay
                DispatchQueue.main.asyncAfter(deadline: .now() + (rect == nil ? 1.0 : 3.0)) { [weak overlay] in
                    overlay?.removeFromSuperview()
                }
            }
        }

        func scrollToLastItem(animated: Bool = false) {
            guard let cv = viewController?.collectionView else { return }
            let section = cv.numberOfSections - 1
            guard section >= 0 else { return }
            let item = cv.numberOfItems(inSection: section) - 1
            guard item >= 0 else { return }
            cv.scrollToItem(at: IndexPath(item: item, section: section), at: .bottom, animated: animated)
        }

        /// The user-message id the up-button last jumped to, so a repeated tap
        /// walks one turn further back. Reset (nil) whenever the anchoring
        /// context changes — manual drag, jump-to-bottom, snapshot change, or
        /// session load — so the next tap re-anchors to the current viewport
        /// instead of continuing from a stale turn.
        var lastJumpedUserId: UUID?

        /// Diagnostics: which user turn the current viewport TOP is in.
        /// Returns (turnIndex, totalTurns); turnIndex is 0-based into the ordered
        /// list of user messages, -1 if unresolved. Cheap enough to call from a
        /// throttled scroll sampler.
        func currentViewportUserTurn() -> (index: Int, total: Int) {
            guard let cv = viewController?.collectionView,
                  let vm, let ds = dataSource else { return (-1, 0) }
            let msgs = vm.messages
            let userIds = msgs.compactMap { $0.isUserTurnAnchor ? $0.id : nil }
            guard !userIds.isEmpty else { return (-1, 0) }
            let topItemMsgId: UUID? = cv.indexPathsForVisibleItems.min()
                .flatMap { ds.itemIdentifier(for: $0) }
                .flatMap { Self.messageId(of: $0) }
            let topMsgIdx = topItemMsgId.flatMap { id in msgs.firstIndex(where: { $0.id == id }) } ?? 0
            let anchor = msgs[...topMsgIdx].reversed().first(where: { $0.role == .user })?.id ?? userIds.first!
            return (userIds.firstIndex(of: anchor) ?? -1, userIds.count)
        }

        /// Up-button action: walk backwards through the conversation one user
        /// turn at a time. Replaces the old "jump to the very first message":
        ///   - First tap: scroll to the user message of the turn the viewport is
        ///     currently in (nearest role==.user at or above the top visible item).
        ///   - Repeated taps (no intervening drag / new message / etc): each tap
        ///     goes to the PREVIOUS turn's user message.
        ///   - At the first turn already: stay put, no overscroll.
        /// A browse action — must NOT touch scrollMode (same rationale as the old
        /// scrollToTopNow: leave auto-scroll as-is so streaming doesn't yank the
        /// user back down after they jump up).
        func scrollToPreviousUserTurn(animated: Bool = true) {
            guard let cv = viewController?.collectionView,
                  let vm, let ds = dataSource else { return }
            let msgs = vm.messages
            guard !msgs.isEmpty else { return }

            // Ordered list of user-message ids as they appear in the conversation.
            let userIds = msgs.compactMap { $0.role == .user ? $0.id : nil }
            guard !userIds.isEmpty else {
                // No user turns (rare) — fall back to the top of the list.
                if cv.numberOfSections > 0, cv.numberOfItems(inSection: 0) > 0 {
                    cv.scrollToItem(at: IndexPath(item: 0, section: 0), at: .top, animated: animated)
                }
                return
            }

            // Resolve the message id at the top of the viewport → its message
            // index → the nearest user message at or above it (the current turn's
            // anchor).
            let topItemMsgId: UUID? = cv.indexPathsForVisibleItems.min()
                .flatMap { ds.itemIdentifier(for: $0) }
                .flatMap { Self.messageId(of: $0) }
            let topMsgIdx = topItemMsgId.flatMap { id in msgs.firstIndex(where: { $0.id == id }) } ?? 0
            let currentAnchor = msgs[...topMsgIdx].reversed().first(where: { $0.isUserTurnAnchor })?.id ?? userIds.first!

            // Decide the target: if the viewport is already at the anchor we last
            // jumped to (user has seen this turn's start), step to the previous
            // turn; otherwise land on the current turn's anchor first.
            // [T-sub-agents-turn-anchor] A remembered id that is no longer a
            // valid anchor (it was a callback before this fix, or its message
            // was deleted) would make the first tap look like a no-op: the
            // comparison below fails, so it re-lands on the current anchor
            // instead of stepping back. Forget it and treat this as a fresh
            // jump.
            if let last = lastJumpedUserId, !userIds.contains(last) {
                lastJumpedUserId = nil
            }

            let target: UUID
            if lastJumpedUserId == currentAnchor,
               let pos = userIds.firstIndex(of: currentAnchor), pos > 0 {
                target = userIds[pos - 1]
            } else {
                target = currentAnchor
            }

            guard let targetItem = ds.snapshot().itemIdentifiers.first(where: {
                if case .wholeMessage(let id) = $0, id == target { return true }
                return false
            }), let ip = ds.indexPath(for: targetItem) else {
                AppLogger(category: "ScrollDiag").info("[ScrollDiag][prevUserTurn] ABORT target item not found target=\(target.uuidString.prefix(8))")
                return
            }

            lastJumpedUserId = target
            let curTurn = userIds.firstIndex(of: currentAnchor) ?? -1
            let tgtTurn = userIds.firstIndex(of: target) ?? -1
            AppLogger(category: "ScrollDiag").info("[ScrollDiag][prevUserTurn][CALL] curTurn=\(curTurn) targetTurn=\(tgtTurn)/\(userIds.count) topMsgIdx=\(topMsgIdx) currentAnchor=\(currentAnchor.uuidString.prefix(8)) target=\(target.uuidString.prefix(8)) ip=\(ip.section).\(ip.item) \(Self.nbDump(cv))")
            // Also record to the in-memory ring (debug.scrollMetrics) — the
            // on-device FILE log pipeline can stall, but the ring is live.
            // idx=target user-turn index, a=current viewport turn, b=total turns,
            // pos encodes the resulting button visibility for this frame.
            #if DEBUG
            let nbNow = isNearBottom()
            ScrollMetricsRecorder.shared.record(kind: "prevUserTurn", idx: tgtTurn,
                a: Double(curTurn), b: Double(userIds.count),
                pos: "call buttonsVisible=\(!msgs.isEmpty && !nbNow)",
                offset: Double(cv.contentOffset.y), note: Self.nbDump(cv))
            #endif
            cv.scrollToItem(at: ip, at: .top, animated: animated)
            // Re-sync isNearBottom so the up/down buttons reflect the new
            // position. Two syncs on purpose:
            //  - the immediate main.async catches the common case;
            //  - the delayed one covers UIKit's animated scrollToItem, whose
            //    internal animation may not fire a terminal scrollViewDidScroll
            //    at the settled offset. 0.4s covers the default scroll animation.
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                let cv2 = self.viewController?.collectionView
                let nb = self.isNearBottom()
                #if DEBUG
                ScrollMetricsRecorder.shared.record(kind: "prevUserTurn",
                    a: nb ? 1 : 0, b: (self.vm?.isNearBottom == true) ? 1 : 0,
                    pos: "sync-immediate", offset: Double(cv2?.contentOffset.y ?? -9999),
                    note: Self.nbDump(cv2))
                #endif
                _ = nb
                self.syncScrollFlags()
            }
            if animated {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { [weak self] in
                    guard let self else { return }
                    let cv2 = self.viewController?.collectionView
                    let nb = self.isNearBottom()
                    #if DEBUG
                    ScrollMetricsRecorder.shared.record(kind: "prevUserTurn",
                        a: nb ? 1 : 0, b: (self.vm?.isNearBottom == true) ? 1 : 0,
                        pos: "sync-0.4s", offset: Double(cv2?.contentOffset.y ?? -9999),
                        note: Self.nbDump(cv2))
                    #endif
                    _ = nb
                    self.syncScrollFlags()
                }
            }
        }

        /// Compact dump of the isWithinBottom inputs for ScrollDiag logs.
        static func nbDump(_ cv: UICollectionView?) -> String {
            guard let cv else { return "cv=nil→isWithinBottom RETURNS TRUE" }
            let maxOff = cv.contentSize.height - cv.bounds.height + cv.adjustedContentInset.bottom
            let diff = maxOff - cv.contentOffset.y
            return "off=\(String(format: "%.0f", cv.contentOffset.y)) cs=\(String(format: "%.0f", cv.contentSize.height)) bh=\(String(format: "%.0f", cv.bounds.height)) adjBot=\(String(format: "%.0f", cv.adjustedContentInset.bottom)) maxOff=\(String(format: "%.0f", maxOff)) diff=\(String(format: "%.0f", diff))"
        }

        /// Base contentInset.top (without sub-viewport overflow compensation).
        /// iOS 26+ relies on system; older iOS uses an 8pt manual padding.
        var baseContentInsetTop: CGFloat {
            if #available(iOS 26, *) { return 0 } else { return 8 }
        }

        /// Base contentInset.bottom = inputBarHeight + floatingBarHeight + 8.
        /// Set by updateUIViewController; the actual cv.contentInset.bottom
        /// equals this plus the current sub-viewport compensation (if any).
        /// `applySubViewportCompensation` is the only place that writes
        /// contentInset.bottom — it reads this base and adds overflow.
        var baseBottomInset: CGFloat = 0

        /// When content overflows the visible area but is still smaller than the
        /// UIKit-scrollable threshold, UIKit clamps maxOffset at 0 and the
        /// bottom of the content gets hidden behind the bottom overlay.
        ///
        /// Compensate by inflating `contentInset.bottom` by the overflow
        /// amount so UIKit's natural maxOffset moves down (= contentSize -
        /// bounds + bottomInset becomes positive). The user can then scroll
        /// up to reveal the bottom rows that were hidden by the floating bar.
        /// `contentInset.top` stays at `baseContentInsetTop` so the first row
        /// is always glued to the safe area — no blank above the user message.
        ///
        /// `applySubViewportCompensation` is the only writer of
        /// `cv.contentInset.bottom`. updateUIViewController writes
        /// `coord.baseBottomInset`; this function reads it and applies
        /// `baseBottomInset + (needs ? overflow : 0)`.
        ///
        /// Returns true if compensation is currently active.
        @discardableResult
        func applySubViewportCompensation(caller: String = "?", forceRelax: Bool = false) -> Bool {
            guard let cv = viewController?.collectionView else { return false }
            let safeAreaTop = cv.safeAreaInsets.top
            // Use baseBottomInset (set by updateUIViewController) as the truth
            // for the non-compensated bottom. Reading cv.adjustedContentInset.bottom
            // here would create a feedback loop: we'd be measuring the inset we
            // just inflated and concluding we don't need to inflate any more.
            let bottomInsetBase = baseBottomInset
            let visibleH = cv.bounds.height - safeAreaTop - bottomInsetBase
            let overflow = cv.contentSize.height - visibleH
            // Active compensation: content overflows but UIKit thinks no scroll
            // is needed. UIKit's natural maxContentOffset is
            //   contentSize - bounds + adjustedContentInset.top + adjustedContentInset.bottom
            // safeAreaTop becomes adjustedContentInset.top, so include it here —
            // omitting it under-counts maxOffset by safeAreaTop (~116pt) and
            // wrongly engages compensation when content already fits naturally.
            let rawMaxOff = cv.contentSize.height - cv.bounds.height
                          + bottomInsetBase + safeAreaTop
            let needsCompensation = overflow > 0 && rawMaxOff <= 0
            let prevBottomInset = cv.contentInset.bottom

            // [B-fix] Monotonic compensation: during streaming, contentSize
            // grows token-by-token. The naive `desired = needs ? base+overflow
            // : base` jumps the inset back to base the moment `rawMaxOff`
            // crosses 0 (~content reaches bounds.height), and the PIN below
            // chases the inset down — visually the streaming cell snaps from
            // mid-screen back to the bottom by ~overflow pt (observed: 114pt
            // jump at 17:35:39, log [CHANGE] bottomInset 302.7→188.4 RELAX).
            //
            // Hold the inflated inset until either (a) caller explicitly asks
            // for a RELAX (e.g. mode change, snapshot-shrink, clear), or (b)
            // the cell can naturally scroll past `prevBottomInset - base` —
            // i.e. rawMaxOff has caught up to the existing inflation, so
            // releasing it produces no geometric jump.
            let priorInflation = max(0, prevBottomInset - bottomInsetBase)
            let canSafelyRelax = rawMaxOff >= priorInflation - 0.5
            let desiredBottomInset: CGFloat
            if needsCompensation {
                // Grow only — never let the inset shrink mid-stream.
                desiredBottomInset = max(prevBottomInset, bottomInsetBase + overflow)
            } else if forceRelax || canSafelyRelax {
                desiredBottomInset = bottomInsetBase
            } else {
                desiredBottomInset = prevBottomInset
            }
            let bottomInsetWillChange = abs(prevBottomInset - desiredBottomInset) > 0.5
            if bottomInsetWillChange {
                let reason: String
                if desiredBottomInset < prevBottomInset {
                    reason = forceRelax ? "RELAX-FORCED" : "RELAX-SAFE (rawMaxOff≥priorInfl)"
                } else if needsCompensation && prevBottomInset <= bottomInsetBase + 0.5 {
                    reason = "ENGAGE (overflow=\(String(format: "%.0f", overflow)))"
                } else {
                    reason = "GROW (overflow=\(String(format: "%.0f", overflow)))"
                }
                AppLogger(category: "SubViewport").info("[CHANGE] from=\(caller) bottomInset \(String(format: "%.1f", prevBottomInset))→\(String(format: "%.1f", desiredBottomInset)) Δ\(String(format: "%+.1f", desiredBottomInset - prevBottomInset)) — \(reason)")
                cv.contentInset.bottom = desiredBottomInset
            } else if priorInflation > 0.5 {
                // [BottomGapDiag] The inset did NOT change but is still inflated
                // above base — i.e. compensation is being HELD by the [B-fix]
                // monotonic rule (`canSafelyRelax == false`). This is invisible to
                // the `[CHANGE]` log above, which only fires on movement, yet it
                // is precisely the state that leaves reserved blank space under
                // the last bubble. Logging it is the whole point of this probe:
                // if the reported gap correlates with HOLD lines, the monotonic
                // relax condition is the root cause.
                AppLogger(category: "BottomGapDiag").info(
                    "[BottomGapDiag][HOLD] from=\(caller) inflation=\(String(format: "%.1f", priorInflation)) "
                    + "inset=\(String(format: "%.1f", prevBottomInset)) base=\(String(format: "%.1f", bottomInsetBase)) "
                    + "rawMaxOff=\(String(format: "%.1f", rawMaxOff)) overflow=\(String(format: "%.1f", overflow)) "
                    + "needsComp=\(needsCompensation) canRelax=\(canSafelyRelax) — inflated inset retained")
            }
            // Pin offset so content's bottom reaches the overlay top
            // (= bounds - bottomInset in viewport coords). Active in both the
            // compensation and the natural-scroll regime, as long as we are in
            // autoScrolling mode and there's something to pin to. Read the
            // INFLATED inset (cv.adjustedContentInset.bottom) for the pin
            // target so we glue to the just-applied bottom.
            if scrollMode == .autoScrolling {
                // [PIN-fix] Pin against the BASE bottom inset, not the
                // inflated one. Reading inflated `cv.adjustedContentInset.bottom`
                // here would push the cell up by `bottomI - base` (= the
                // sub-viewport compensation amount, up to ~90pt observed),
                // because the inflated inset effectively reserves blank space
                // BELOW the input bar that nobody can see. The compensation's
                // sole job is to make UIKit's natural maxOffset positive so
                // the user can scroll up to reveal the last cell — it is NOT
                // meant to define the resting position. Pinning to base keeps
                // the last cell glued to the input-bar top.
                //
                // adjustedContentInset.top still applies (safe-area /
                // navigation bar) — keep that as-is.
                let pinBottomInset = bottomInsetBase + cv.safeAreaInsets.bottom
                let rawTarget = cv.contentSize.height - cv.bounds.height + pinBottomInset
                // Clamp: don't let target go below -adjustedTop (would scroll
                // past the top edge), and don't exceed the inflated-inset
                // maxOff (would over-scroll past content end).
                let inflatedMaxOff = cv.contentSize.height - cv.bounds.height + cv.adjustedContentInset.bottom
                let topLimit = -cv.adjustedContentInset.top
                let target = min(max(rawTarget, topLimit), inflatedMaxOff)
                if target > topLimit - 0.5 && abs(cv.contentOffset.y - target) > 0.5 {
                    cv.contentOffset.y = target
                }
            }
            return needsCompensation
        }

        func scrollToBottomNow(animated: Bool = false) {
            guard let cv = viewController?.collectionView else { return }
            // Sub-viewport overflow path: re-evaluate compensation, then pin.
            if applySubViewportCompensation(caller: "scrollToBottom") {
                syncScrollFlags()
                return
            }
            let maxOff = cv.contentSize.height - cv.bounds.height + cv.adjustedContentInset.bottom
            guard maxOff > 0 else { return }
            let target = CGPoint(x: 0, y: maxOff)
            if animated {
                isAnimatingScrollToBottom = true
                cv.setContentOffset(target, animated: true)
                // The animated set's final scrollViewDidScroll should land within
                // the near-bottom threshold, but an interrupted animation or
                // sub-pixel/inset rounding can leave vm.isNearBottom stuck false,
                // so the scroll-to-bottom button keeps showing while already at
                // the bottom. Re-sync once the animation settles.
                DispatchQueue.main.async { [weak self] in self?.syncScrollFlags() }
            } else {
                cv.contentOffset = target
                syncScrollFlags()
            }
        }

        /// Push the current near-bottom / far-from-top readings to the view
        /// model (change-gated to avoid @Published churn). Call after any
        /// programmatic scroll whose terminal scrollViewDidScroll may not fire
        /// or may land just outside a threshold.
        /// Re-sync isNearBottom after a programmatic jump (up-turn walk /
        /// jump-to-bottom) so the floating up/down buttons — both gated on
        /// !isNearBottom — reflect the settled position even when the terminal
        /// scrollViewDidScroll lands just outside the threshold. Called on the
        /// main thread after a jump settles.
        func syncScrollFlags() {
            guard let vm else { return }
            let nb = isNearBottom()
            if vm.isNearBottom != nb {
                AppLogger(category: "ScrollDiag").info("[ScrollDiag][syncScrollFlags] isNearBottom \(vm.isNearBottom)→\(nb) \(Self.nbDump(viewController?.collectionView))")
                vm.isNearBottom = nb
            }
            let atTop = isAtContentTop()
            if vm.isAtFirstTurn != atTop { vm.isAtFirstTurn = atTop }
        }

        // MARK: - Scrolling Screenshot Capture

        /// [T-ios-copy-screenshot-diag-logs] Locate the UITextView descendant
        /// (if any) that currently holds an active text-range selection in
        /// the collection view subtree. Used only by the screenshot
        /// diagnostic trace — non-destructive (does NOT clear selection).
        /// Returns the first textView found with a non-zero selectedRange,
        /// matching the depth-first walk order of `clearTextSelection`.
        @MainActor
        private func activeSelectableTextView(in cv: UICollectionView) -> UITextView? {
            var found: UITextView? = nil
            func walk(_ view: UIView) {
                if found != nil { return }
                if let tv = view as? UITextView, tv.selectedRange.length > 0 {
                    found = tv
                    return
                }
                for sub in view.subviews { walk(sub) }
            }
            walk(cv)
            return found
        }

        /// Walk all subviews of `cv` and clear any active text selection so
        /// selection handles, magnifier loupes, focus rings and tinted ranges
        /// don't show up in screenshots.
        @MainActor
        private func clearTextSelection(in cv: UICollectionView) {
            // Dismiss keyboard / global edit menu first.
            cv.window?.endEditing(true)
            UIMenuController.shared.hideMenu()

            func walk(_ view: UIView) {
                if let tv = view as? UITextView {
                    if tv.isFirstResponder { tv.resignFirstResponder() }
                    // Collapse selection to a zero-length range (nil doesn't
                    // always clear UITextView's internal selection state).
                    if let start = tv.position(from: tv.beginningOfDocument, offset: 0) {
                        tv.selectedTextRange = tv.textRange(from: start, to: start)
                    }
                    tv.selectedTextRange = nil
                }
                for sub in view.subviews { walk(sub) }
            }
            walk(cv)
        }

        /// Capture a conversation turn by scrolling the live collection view
        /// page by page and stitching the snapshots into a single image.
        ///
        /// Uses fixed-height pages (`usableH`). Each page is cropped to
        /// exclude the nav bar (top) and input bar (bottom) overlay areas.
        /// Original `contentOffset` is restored before returning.
        @MainActor
        func captureScrollingTurnScreenshot(userMessageId: UUID, assistantMessageId: UUID?) -> UIImage? {
            // [T-ios-copy-screenshot-diag-logs] All ChatScreenshot logs share
            // this monotonic anchor so users can read elapsed-ms deltas
            // between stages without reasoning about wall-clock timestamps.
            let t0 = CACurrentMediaTime()
            func ms() -> String { String(format: "%6.1fms", (CACurrentMediaTime() - t0) * 1000) }

            guard let cv = viewController?.collectionView,
                  let snapshot = dataSource?.snapshot() else {
                screenshotLogger.info("captureScrolling: no cv or snapshot")
                chatScreenshotLogger.info("[Stage1-Entry] \(ms()) ABORT — no cv or snapshot")
                return nil
            }
            let items = snapshot.itemIdentifiers

            guard let startIdx = items.firstIndex(where: {
                if case .wholeMessage(let id) = $0, id == userMessageId { return true }
                return false
            }) else {
                screenshotLogger.info("captureScrolling: user item not found")
                chatScreenshotLogger.info("[Stage1-Entry] \(ms()) ABORT — user message id=\(userMessageId.uuidString.prefix(8)) not found in snapshot")
                return nil
            }

            // [T-ios-copy-screenshot-missing-assistant] End the capture at the
            // LAST item belonging to the assistant message, whatever kind it is
            // — not specifically its `.assistantFooter`.
            //
            // An assistant turn is expanded into header + one item per block +
            // (conditionally) a footer. `needsFooter` is only true for the LAST
            // assistant message, or when the turn has an error / interrupt /
            // usage row (see the snapshot builder). So for every earlier turn
            // there is no `.assistantFooter` item at all, `lastIndex(where:)`
            // returned nil, and `endIdx` fell back to `startIdx` — the range
            // collapsed onto the user message alone, which is exactly the
            // reported bug: screenshotting any non-latest turn produced the
            // user's text with the model's reply missing.
            //
            // Matching on the owning message id covers all three item kinds, so
            // the range ends at the true bottom of the turn whether or not a
            // footer was emitted.
            let endIdx: Int
            if let assistantMessageId,
               let i = items.lastIndex(where: {
                   Coordinator.messageId(of: $0) == assistantMessageId
               }) {
                endIdx = i
            } else {
                endIdx = startIdx
            }

            guard endIdx >= startIdx else { return nil }

            // [Stage1-Entry] full pre-capture state dump. The most important
            // fields for the top-blank symptom are contentOffset.y vs the
            // measured user-message frame.minY — if these don't align after
            // the warming pass, the page loop's first iteration crops from
            // the wrong starting Y.
            let savedOffset = cv.contentOffset
            // [T-ios-copy-screenshot-top-blank] Suspend the auto-scroll
            // pinning machinery for the duration of the capture. When
            // the session is in `.autoScrolling` mode, the contentSize
            // KVO observer (around line 695) reacts to any layout
            // change — including the stream-driven cell-height
            // measurements that fire while we hold the runloop — by
            // resetting `cv.contentOffset.y = max(cv.contentOffset.y,
            // maxOff)`. That silently undoes our setContentOffset
            // writes during the page loop and the top of the turn
            // ends up missing from the canvas. Switch to
            // `.userBrowsing` for the capture (the same flag scrollViewWillBeginDragging
            // uses) and also clear `clampAfterSessionLoad`.
            // Restored before returning.
            let savedScrollMode = self.scrollMode
            let savedClampAfterSessionLoad = self.clampAfterSessionLoad
            self.scrollMode = .userBrowsing
            self.clampAfterSessionLoad = false
            chatScreenshotLogger.info("[Stage1-Entry] \(ms()) userMsg=\(userMessageId.uuidString.prefix(8)) startIdx=\(startIdx) endIdx=\(endIdx) totalItems=\(items.count) scrollMode=\(savedScrollMode == .autoScrolling ? "auto" : "browse")→browse(suspended) clampAfterSessionLoad=\(savedClampAfterSessionLoad)→false")
            chatScreenshotLogger.info("[Stage1-Entry] \(ms()) cv.contentOffset=(\(String(format: "%.1f", savedOffset.x)),\(String(format: "%.1f", savedOffset.y)))")
            chatScreenshotLogger.info("[Stage1-Entry] \(ms()) cv.bounds=\(String(format: "%.0fx%.0f", cv.bounds.width, cv.bounds.height)) cv.contentSize=\(String(format: "%.0fx%.0f", cv.contentSize.width, cv.contentSize.height))")
            chatScreenshotLogger.info("[Stage1-Entry] \(ms()) cv.adjustedContentInset=(t=\(String(format: "%.1f", cv.adjustedContentInset.top)) b=\(String(format: "%.1f", cv.adjustedContentInset.bottom)))")
            // Pre-warming frame readback — these may be ESTIMATED if the
            // user-message cell was off-screen at long-press time.
            let entryFirstFrame = cv.layoutAttributesForItem(at: IndexPath(item: startIdx, section: 0))?.frame
            let entryLastFrame = cv.layoutAttributesForItem(at: IndexPath(item: endIdx, section: 0))?.frame
            chatScreenshotLogger.info("[Stage1-Entry] \(ms()) PRE-warm firstFrame=\(entryFirstFrame.map { String(format: "y=%.1f h=%.1f", $0.minY, $0.height) } ?? "nil") lastFrame=\(entryLastFrame.map { String(format: "y=%.1f h=%.1f", $0.minY, $0.height) } ?? "nil")")
            // Is the user message currently visible? If yes, no scroll
            // adjustment needed; if not, warming has to do real work.
            let visibleRange: ClosedRange<CGFloat>? = {
                let bounds = cv.bounds
                return savedOffset.y...(savedOffset.y + bounds.height)
            }()
            if let f = entryFirstFrame, let vr = visibleRange {
                let onScreen = f.maxY >= vr.lowerBound && f.minY <= vr.upperBound
                chatScreenshotLogger.info("[Stage1-Entry] \(ms()) userMessage visibleAtLongPress=\(onScreen) frameRange=[\(String(format: "%.1f", f.minY)),\(String(format: "%.1f", f.maxY))] viewportRange=[\(String(format: "%.1f", vr.lowerBound)),\(String(format: "%.1f", vr.upperBound))]")
            }
            // Active text selection state — text-selection menu path enters
            // here with selection ranges held by some UITextView descendant.
            // Knowing whether selection is held and which direction it was
            // dragged is the spec's prime suspect for the top-blank symptom.
            let activeSel = self.activeSelectableTextView(in: cv)
            if let tv = activeSel {
                let r = tv.selectedRange
                chatScreenshotLogger.info("[Stage1-Entry] \(ms()) selection ACTIVE on textView=\(String(format: "%p", Int(bitPattern: Unmanaged.passUnretained(tv).toOpaque()))) range=(loc=\(r.location), len=\(r.length)) textLen=\(tv.textStorage.length)")
            } else {
                chatScreenshotLogger.info("[Stage1-Entry] \(ms()) no active text selection")
            }

            clearTextSelection(in: cv)
            cv.layoutIfNeeded()
            // [T-ios-copy-screenshot-top-blank] After clearing the active
            // text selection, give UIKit one runloop tick to finish
            // releasing the selection state. Without this short wait,
            // scrollToItem below sometimes no-ops or partial-commits — the
            // cv is still inside its selection-locked autoscroll state from
            // the long-press gesture that opened the menu — and the
            // measured firstFrame.minY ends up offset from where the
            // page-loop expects it, dropping the top of the user message
            // off the final canvas.
            RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.05))

            let viewportH = cv.bounds.height
            let bottomMask = max(0, cv.adjustedContentInset.bottom)
            let topMask = max(0, cv.adjustedContentInset.top)
            let navSafetyGap: CGFloat = 10
            let cropTop = topMask + navSafetyGap
            let usableH = max(1, viewportH - cropTop - bottomMask)

            chatScreenshotLogger.info("[Stage2-Warming] \(ms()) BEGIN viewportH=\(String(format: "%.1f", viewportH)) topMask=\(String(format: "%.1f", topMask)) bottomMask=\(String(format: "%.1f", bottomMask)) cropTop=\(String(format: "%.1f", cropTop)) usableH=\(String(format: "%.1f", usableH))")
            // --- Warming pass ---
            // On first session load, cells above the viewport haven't been
            // configured yet (UICollectionView lazy-loads). First scroll the
            // user message into view so its cell is created and measured,
            // then scroll page-by-page through the assistant response.
            // After this pass all layout frames reflect measured heights.
            do {
                // Step 1: bring the user message cell on screen.
                let beforeStep1 = cv.contentOffset.y
                cv.scrollToItem(at: IndexPath(item: startIdx, section: 0), at: .top, animated: false)
                cv.layoutIfNeeded()
                RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.15))
                let afterStep1 = cv.contentOffset.y
                chatScreenshotLogger.info("[Stage2-Warming] \(ms()) STEP1 scrollToItem(startIdx) offset: \(String(format: "%.1f", beforeStep1)) → \(String(format: "%.1f", afterStep1)) Δ=\(String(format: "%.1f", afterStep1 - beforeStep1))")

                // Step 2: scroll through the rest of the turn so all cells
                // between startIdx and endIdx are configured.
                let estLast = cv.layoutAttributesForItem(at: IndexPath(item: endIdx, section: 0))?.frame.maxY
                    ?? (cv.contentOffset.y + viewportH * 3)
                var warmY = cv.contentOffset.y + cropTop
                var warmCount = 0
                chatScreenshotLogger.info("[Stage2-Warming] \(ms()) STEP2 begin estLast=\(String(format: "%.1f", estLast)) initialWarmY=\(String(format: "%.1f", warmY))")
                while warmY < estLast && warmCount < 200 {
                    warmCount += 1
                    cv.contentOffset = CGPoint(x: 0, y: warmY - cropTop)
                    cv.layoutIfNeeded()
                    RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.1))
                    let actual = cv.contentOffset.y + cropTop
                    if actual + usableH >= estLast { break }
                    if actual <= warmY - 0.5 && warmCount > 1 { break }
                    warmY = actual + usableH
                }
                cv.layoutIfNeeded()
                screenshotLogger.info("captureScrolling: warming pass complete (\(warmCount) steps)")
                chatScreenshotLogger.info("[Stage2-Warming] \(ms()) END steps=\(warmCount) finalOffset=\(String(format: "%.1f", cv.contentOffset.y)) estLast=\(String(format: "%.1f", estLast))")
            }

            // [T-ios-copy-screenshot-top-blank] After the warming pass
            // re-anchor scroll to the user message's measured top. The
            // warming pass advances contentOffset turn-by-turn, leaving
            // the cv parked deep in the assistant response. Subsequent
            // page-loop code reads `firstAttrs.frame` for turnTopY but
            // never repositions the scroll view — so the first page
            // capture would start from wherever the warming pass left
            // off (= bottom of the turn) rather than from the user
            // message top. The page loop's per-page scrollToY corrects
            // this once it iterates, but the first frame readback
            // happens before that and prior code paths assumed
            // contentOffset already matched. Make the assumption hold
            // by explicitly scrolling startIdx back to top here.
            let beforeReAnchor = cv.contentOffset.y
            cv.scrollToItem(at: IndexPath(item: startIdx, section: 0), at: .top, animated: false)
            cv.layoutIfNeeded()
            RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.05))
            chatScreenshotLogger.info("[Stage3-ReAnchor] \(ms()) scrollToItem(startIdx, .top) offset: \(String(format: "%.1f", beforeReAnchor)) → \(String(format: "%.1f", cv.contentOffset.y)) Δ=\(String(format: "%.1f", cv.contentOffset.y - beforeReAnchor))")

            // --- Read final layout frames (now measured, not estimated) ---
            let firstAttrs = cv.layoutAttributesForItem(at: IndexPath(item: startIdx, section: 0))
            let lastAttrs = cv.layoutAttributesForItem(at: IndexPath(item: endIdx, section: 0))
            guard let firstFrame = firstAttrs?.frame, let lastFrame = lastAttrs?.frame else {
                screenshotLogger.info("captureScrolling: missing layout attributes")
                chatScreenshotLogger.info("[Stage3-ReAnchor] \(ms()) ABORT — missing layout attributes (firstAttrs=\(firstAttrs == nil ? "nil" : "ok") lastAttrs=\(lastAttrs == nil ? "nil" : "ok"))")
                cv.contentOffset = savedOffset
                self.scrollMode = savedScrollMode
                self.clampAfterSessionLoad = savedClampAfterSessionLoad
                return nil
            }
            let turnTopY = firstFrame.minY - 10
            let turnBottomY = lastFrame.maxY
            let totalH = turnBottomY - turnTopY
            chatScreenshotLogger.info("[Stage3-ReAnchor] \(ms()) MEASURED firstFrame=\(String(format: "y=%.1f h=%.1f maxY=%.1f", firstFrame.minY, firstFrame.height, firstFrame.maxY)) lastFrame=\(String(format: "y=%.1f h=%.1f maxY=%.1f", lastFrame.minY, lastFrame.height, lastFrame.maxY))")
            chatScreenshotLogger.info("[Stage3-ReAnchor] \(ms()) DERIVED turnTopY=\(String(format: "%.1f", turnTopY)) turnBottomY=\(String(format: "%.1f", turnBottomY)) totalH=\(String(format: "%.1f", totalH))")
            // KEY DIAGNOSTIC: alignment of cv.contentOffset.y vs turnTopY
            // matters because the first iteration of the page loop ASSUMES
            // a scroll has placed nextContentY (= turnTopY) at the cropTop
            // line. If contentOffset.y is far off from (turnTopY - cropTop),
            // the first scrollToY may clamp or no-op and the top of the
            // capture starts from elsewhere.
            let expectedOffsetY = turnTopY - cropTop
            let offsetDelta = cv.contentOffset.y - expectedOffsetY
            chatScreenshotLogger.info("[Stage3-ReAnchor] \(ms()) ALIGN cv.contentOffset.y=\(String(format: "%.1f", cv.contentOffset.y)) expected=(turnTopY - cropTop)=\(String(format: "%.1f", expectedOffsetY)) DELTA=\(String(format: "%.1f", offsetDelta)) (positive=scrolled past top)")
            // [T-ios-copy-screenshot-top-blank] Diagnostic dump of every
            // mechanism that could be pinning the cv to bottom and
            // overriding our setContentOffset writes — without these
            // we cannot tell whether scrollMode/autoScrolling, the
            // clamp-after-session-load timer, an in-flight animated
            // scroll, an active gesture, deceleration, or some other
            // observer is rejecting the offset write.
            let maxOff = max(0, cv.contentSize.height - cv.bounds.height + cv.adjustedContentInset.bottom)
            let nearBottom = (maxOff - cv.contentOffset.y) < 60
            chatScreenshotLogger.info("[Stage3-ReAnchor] \(ms()) PIN-STATE scrollMode=\(self.scrollMode == .autoScrolling ? "auto" : "browse") clampAfterSessionLoad=\(self.clampAfterSessionLoad) isAnimatingScrollToBottom=\(self.isAnimatingScrollToBottom) maxOff=\(String(format: "%.1f", maxOff)) currentOffset.y=\(String(format: "%.1f", cv.contentOffset.y)) nearBottom=\(nearBottom) tracking=\(cv.isTracking) decel=\(cv.isDecelerating) dragging=\(cv.isDragging) GRs=\((cv.gestureRecognizers ?? []).map { "\(type(of: $0)):\($0.state.rawValue)" }.joined(separator: ","))")
            // [T-ios-copy-screenshot-top-blank] Probe each scroll write
            // separately so the log records which one (if any) actually
            // moves the offset. Reading cv.contentOffset.y BEFORE every
            // setter + RIGHT AFTER (no runloop) shows whether UIKit
            // accepted the write synchronously; one runloop hop later
            // tells whether some observer rewrote it. Without this
            // breakdown we can't distinguish "setter rejected" from
            // "setter accepted but reverted".
            if abs(offsetDelta) > 1 {
                self.clearTextSelection(in: cv)
                // Disable scroll gestures temporarily — these are the
                // most visible suspect for blocking writes during a
                // selection long-press.
                let savedGRStates: [(UIGestureRecognizer, Bool)] = (cv.gestureRecognizers ?? []).map { ($0, $0.isEnabled) }
                for (gr, _) in savedGRStates { gr.isEnabled = false }

                // Attempt A: setContentOffset(animated:false)
                let pA0 = cv.contentOffset.y
                cv.setContentOffset(CGPoint(x: 0, y: max(0, expectedOffsetY)), animated: false)
                let pA1 = cv.contentOffset.y     // immediate readback (pre-runloop)
                cv.layoutIfNeeded()
                let pA2 = cv.contentOffset.y     // after layoutIfNeeded
                RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.1))
                let pA3 = cv.contentOffset.y     // after one runloop hop — if pA3 != pA2 someone wrote it back

                // Attempt B (only if A didn't reach target): direct assignment + runloop
                var pB0: CGFloat = -1, pB1: CGFloat = -1, pB2: CGFloat = -1
                if abs(pA3 - expectedOffsetY) > 1 {
                    pB0 = cv.contentOffset.y
                    cv.contentOffset = CGPoint(x: 0, y: max(0, expectedOffsetY))
                    pB1 = cv.contentOffset.y
                    RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.1))
                    pB2 = cv.contentOffset.y
                }

                for (gr, wasEnabled) in savedGRStates { gr.isEnabled = wasEnabled }
                chatScreenshotLogger.info("[Stage3-ReAnchor] \(ms()) FORCE-COMMIT-A setContentOffset(animated:false) target=\(String(format: "%.1f", expectedOffsetY)) trace: pre=\(String(format: "%.1f", pA0)) postSet=\(String(format: "%.1f", pA1)) postLayout=\(String(format: "%.1f", pA2)) postRunloop=\(String(format: "%.1f", pA3))")
                if pB0 >= 0 {
                    chatScreenshotLogger.info("[Stage3-ReAnchor] \(ms()) FORCE-COMMIT-B contentOffset= assignment target=\(String(format: "%.1f", expectedOffsetY)) trace: pre=\(String(format: "%.1f", pB0)) postSet=\(String(format: "%.1f", pB1)) postRunloop=\(String(format: "%.1f", pB2))")
                }
                // Final state for the page loop
                let postFinal = cv.contentOffset.y
                let postDelta = postFinal - expectedOffsetY
                chatScreenshotLogger.info("[Stage3-ReAnchor] \(ms()) FORCE-COMMIT FINAL offset=\(String(format: "%.1f", postFinal)) postDelta=\(String(format: "%.1f", postDelta)) (postDelta=0 means commit succeeded)")
            }
            guard totalH > 0 else {
                cv.contentOffset = savedOffset
                self.scrollMode = savedScrollMode
                self.clampAfterSessionLoad = savedClampAfterSessionLoad
                return nil
            }

            screenshotLogger.info("captureScrolling: turn=[\(Int(turnTopY)),\(Int(turnBottomY))] totalH=\(Int(totalH)) usableH=\(Int(usableH))")

            let scale = UIScreen.main.scale
            let cvWidth = cv.bounds.width

            // --- DEBUG: log appearance state ---
            let currentStyle = cv.traitCollection.userInterfaceStyle
            let windowStyle = cv.window?.traitCollection.userInterfaceStyle
            let windowOverride = cv.window?.overrideUserInterfaceStyle
            let cvOverride = cv.overrideUserInterfaceStyle
            screenshotLogger.info("captureScrolling [DEBUG] cv.traitCollection.userInterfaceStyle=\(currentStyle.rawValue) (0=unspec,1=light,2=dark)")
            screenshotLogger.info("captureScrolling [DEBUG] window.traitCollection.userInterfaceStyle=\(windowStyle?.rawValue ?? -1)")
            screenshotLogger.info("captureScrolling [DEBUG] window.overrideUserInterfaceStyle=\(windowOverride?.rawValue ?? -1)")
            screenshotLogger.info("captureScrolling [DEBUG] cv.overrideUserInterfaceStyle=\(cvOverride.rawValue)")
            screenshotLogger.info("captureScrolling [DEBUG] cv.backgroundColor=\(String(describing: cv.backgroundColor))")

            // Check superview/host backgrounds
            var sv = cv.superview
            var depth = 0
            while let v = sv, depth < 5 {
                let resolvedBg = v.backgroundColor?.resolvedColor(with: v.traitCollection)
                screenshotLogger.info("captureScrolling [DEBUG] superview[\(depth)] \(type(of: v)) bg=\(String(describing: resolvedBg)) overrideStyle=\(v.overrideUserInterfaceStyle.rawValue)")
                sv = v.superview
                depth += 1
            }

            // Resolve bg color and log it
            let bgResolved = UIColor.systemBackground.resolvedColor(with: cv.traitCollection)
            var bgR: CGFloat = 0; var bgG: CGFloat = 0; var bgB: CGFloat = 0; var bgA: CGFloat = 0
            bgResolved.getRed(&bgR, green: &bgG, blue: &bgB, alpha: &bgA)
            screenshotLogger.info("captureScrolling [DEBUG] resolved systemBackground RGBA=(\(bgR),\(bgG),\(bgB),\(bgA))")

            // Lock the collection view's appearance to its current mode
            let savedOverride = cv.overrideUserInterfaceStyle
            cv.overrideUserInterfaceStyle = currentStyle == .dark ? .dark : .light

            // The CV and its immediate parent have backgroundColor set to
            // black-transparent (UIColor(white:0, alpha:0)). On screen this
            // is invisible because the SwiftUI HostingView behind it provides
            // the real background. But drawHierarchy renders the CV subtree
            // in isolation — the black bg composites on top of our white fill,
            // producing a black screenshot. Temporarily swap to the correct
            // background color for the capture.
            let savedCvBg = cv.backgroundColor
            let savedParentBg = cv.superview?.backgroundColor
            cv.backgroundColor = bgResolved
            cv.superview?.backgroundColor = bgResolved

            // Final canvas — Use standard-range sRGB (8 bpc) — the default
            // UIGraphicsImageRendererFormat creates a wide-color
            // ExtendedSRGB 16 bpc bitmap, and many apps (WeChat, etc.)
            // render 16 bpc PNGs as black/white.
            // opaque = true ensures a solid background (no alpha channel)
            // so pasted images don't show as transparent/white.
            let format = UIGraphicsImageRendererFormat()
            format.scale = scale
            format.opaque = true
            format.preferredRange = .standard
            let finalSize = CGSize(width: cvWidth, height: totalH)
            let bg = bgResolved

            // Scroll through the turn range one page at a time. Each page:
            //   1. Scroll so `nextContentY` lands at the `cropTop` line
            //      (= topMask + navSafetyGap from the viewport top).
            //   2. Snapshot the full cv bounds.
            //   3. Crop the snapshot to [cropTop, cropTop + sliceH].
            //   4. Blit the crop into the final canvas at dstY.
            //   5. Advance by `usableH`.
            //
            // `cropTop` is the y-coordinate inside the viewport where the
            // usable (nav-bar-free) area starts. By scrolling so that
            // `nextContentY` sits exactly at `cropTop`, the crop always
            // starts exactly where the previous page's crop ended — no gap,
            // no overlap.
            // Snapshot each page into memory BEFORE entering the final
            // canvas renderer. Nesting `drawHierarchy(afterScreenUpdates:true)`
            // inside an outer `UIGraphicsImageRenderer.image { }` block can
            // produce black snapshots: the outer context is the current
            // graphics context, and `afterScreenUpdates:true` defers
            // rendering to a screen-update cycle that doesn't reliably
            // complete inside the nested renderer. Symptom was a stitched
            // image whose top pages were solid bg-color/black with only the
            // last page (drawn via the tail-clamp recovery path) showing
            // real content. Decouple the two phases: pass 1 collects page
            // snapshots with no outer graphics context active; pass 2
            // composites the collected snapshots into the final canvas.
            struct PageSlice {
                let snap: UIImage
                let viewportContentY: CGFloat
                let contentStart: CGFloat
                let contentEnd: CGFloat
            }
            var slices: [PageSlice] = []
            var drawnEndY: CGFloat = turnTopY

            /// Snapshot the current cv viewport, fill bg first.
            func snapshotViewport() -> UIImage {
                let pageSize = cv.bounds.size
                let pageFmt = UIGraphicsImageRendererFormat()
                pageFmt.scale = scale; pageFmt.opaque = true
                pageFmt.preferredRange = .standard
                let pr = UIGraphicsImageRenderer(size: pageSize, format: pageFmt)
                return pr.image { snapCtx in
                    bg.setFill()
                    snapCtx.fill(CGRect(origin: .zero, size: pageSize))
                    cv.drawHierarchy(in: CGRect(origin: .zero, size: pageSize), afterScreenUpdates: true)
                }
            }

            chatScreenshotLogger.info("[Stage4-PageLoop] \(ms()) BEGIN turnTopY=\(String(format: "%.1f", turnTopY)) turnBottomY=\(String(format: "%.1f", turnBottomY)) finalCanvas=\(String(format: "%.0fx%.0f", finalSize.width, finalSize.height)) scale=\(scale)")
            do {
                var nextContentY = turnTopY
                var lastActualY: CGFloat = -.greatestFiniteMagnitude
                var pageCount = 0

                while nextContentY < turnBottomY && pageCount < 200 {
                    pageCount += 1
                    let pageStart = CACurrentMediaTime()

                    // Place nextContentY at the cropTop line in the viewport.
                    let targetOffset = nextContentY - cropTop
                    let beforeOffset = cv.contentOffset.y
                    cv.contentOffset = CGPoint(x: 0, y: targetOffset)
                    cv.layoutIfNeeded()
                    cv.layer.displayIfNeeded()
                    RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.15))
                    self.clearTextSelection(in: cv)

                    // Read back actual offset (UIKit clamps near scroll edges).
                    let actualY = cv.contentOffset.y + cropTop
                    let clampDelta = (cv.contentOffset.y) - targetOffset
                    chatScreenshotLogger.info("[Stage4-PageLoop] \(ms()) page=\(pageCount) nextContentY=\(String(format: "%.1f", nextContentY)) target=(offset=\(String(format: "%.1f", targetOffset))) before=\(String(format: "%.1f", beforeOffset)) after=\(String(format: "%.1f", cv.contentOffset.y)) clampDelta=\(String(format: "%.1f", clampDelta)) actualY=\(String(format: "%.1f", actualY))")
                    if actualY <= lastActualY + 0.5 && pageCount > 1 {
                        chatScreenshotLogger.info("[Stage4-PageLoop] \(ms()) page=\(pageCount) BREAK — actualY=\(String(format: "%.1f", actualY)) <= lastActualY=\(String(format: "%.1f", lastActualY))+0.5 (no progress)")
                        break
                    }
                    lastActualY = actualY

                    let pageEndY = min(turnBottomY, actualY + usableH)
                    let sliceH = pageEndY - actualY
                    if sliceH <= 0 {
                        chatScreenshotLogger.info("[Stage4-PageLoop] \(ms()) page=\(pageCount) BREAK — sliceH=\(String(format: "%.1f", sliceH)) <= 0")
                        break
                    }

                    let snapStart = CACurrentMediaTime()
                    let snap = snapshotViewport()
                    let snapMs = (CACurrentMediaTime() - snapStart) * 1000
                    chatScreenshotLogger.info("[Stage4-PageLoop] \(ms()) page=\(pageCount) slice=[\(String(format: "%.1f", actualY)),\(String(format: "%.1f", pageEndY))] sliceH=\(String(format: "%.1f", sliceH)) snap=\(String(format: "%.0fx%.0f", snap.size.width, snap.size.height)) snapTime=\(String(format: "%.1f", snapMs))ms pageTime=\(String(format: "%.1f", (CACurrentMediaTime() - pageStart) * 1000))ms")

                    if pageCount <= 2, let cg = snap.cgImage,
                       let dp = cg.dataProvider, let data = dp.data,
                       let ptr = CFDataGetBytePtr(data) {
                        let bpp = cg.bitsPerPixel / 8
                        let bpr = cg.bytesPerRow
                        let sampleY = Int((cropTop + 10) * scale)
                        let sampleX = Int(10 * scale)
                        if sampleY < cg.height && sampleX < cg.width {
                            let offset = sampleY * bpr + sampleX * bpp
                            let r = ptr[offset]; let g = ptr[offset+1]; let b = ptr[offset+2]
                            let a = bpp >= 4 ? ptr[offset+3] : 255
                            self.screenshotLogger.info("captureScrolling [DEBUG] page\(pageCount) snap pixel(\(sampleX),\(sampleY)) RGBA=(\(r),\(g),\(b),\(a)) bpp=\(bpp) size=\(cg.width)x\(cg.height) colorSpace=\(String(describing: cg.colorSpace?.name))")
                        }
                    }

                    slices.append(PageSlice(snap: snap, viewportContentY: actualY - cropTop,
                                            contentStart: actualY, contentEnd: pageEndY))
                    drawnEndY = max(drawnEndY, pageEndY)

                    if pageEndY >= turnBottomY { break }
                    nextContentY = actualY + usableH
                }

                // Tail-clamp recovery (see commit 97af7f35): if contentOffset
                // clamping prevented the loop from reaching turnBottomY,
                // scroll to maxScrollY and snapshot the missing range.
                if drawnEndY < turnBottomY - 0.5 {
                    let maxScrollY = max(0, cv.contentSize.height - cv.bounds.height)
                    chatScreenshotLogger.info("[Stage4-PageLoop] \(ms()) tail-clamp NEEDED drawnEndY=\(String(format: "%.1f", drawnEndY)) < turnBottomY=\(String(format: "%.1f", turnBottomY)) maxScrollY=\(String(format: "%.1f", maxScrollY))")
                    cv.contentOffset = CGPoint(x: 0, y: maxScrollY)
                    cv.layoutIfNeeded()
                    cv.layer.displayIfNeeded()
                    RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.15))
                    self.clearTextSelection(in: cv)

                    let snap = snapshotViewport()
                    let tailContentEnd = min(turnBottomY, maxScrollY + cv.bounds.height)
                    slices.append(PageSlice(snap: snap, viewportContentY: maxScrollY,
                                            contentStart: drawnEndY, contentEnd: tailContentEnd))
                    self.screenshotLogger.info("captureScrolling: tail-clamp recovery added [\(Int(drawnEndY)),\(Int(tailContentEnd))] (was missing)")
                    drawnEndY = max(drawnEndY, tailContentEnd)
                }

                self.screenshotLogger.info("captureScrolling: \(pageCount) pages → \(Int(finalSize.width))x\(Int(finalSize.height)) drawnEnd=\(Int(drawnEndY))/turnBottom=\(Int(turnBottomY))")
                chatScreenshotLogger.info("[Stage4-PageLoop] \(ms()) END pages=\(pageCount) slices=\(slices.count) drawnEnd=\(String(format: "%.1f", drawnEndY)) turnBottom=\(String(format: "%.1f", turnBottomY)) coverageGap=\(String(format: "%.1f", turnBottomY - drawnEndY))")
                // SLICE-LEVEL DIAGNOSTIC: dump every slice's content
                // start/end + viewport origin. If the symptom is top-blank,
                // the first slice's contentStart should equal turnTopY. If
                // it's > turnTopY, we know the gap exactly.
                for (i, s) in slices.enumerated() {
                    chatScreenshotLogger.info("[Stage4-PageLoop] \(ms()) slice[\(i)] contentStart=\(String(format: "%.1f", s.contentStart)) contentEnd=\(String(format: "%.1f", s.contentEnd)) viewportContentY=\(String(format: "%.1f", s.viewportContentY)) snap=\(String(format: "%.0fx%.0f", s.snap.size.width, s.snap.size.height))")
                }
                if let firstSlice = slices.first {
                    let topGap = firstSlice.contentStart - turnTopY
                    chatScreenshotLogger.info("[Stage4-PageLoop] \(ms()) TOP-GAP=\(String(format: "%.1f", topGap)) (first slice content start minus turnTopY; positive = top of turn missing from canvas)")
                }
            }

            // Pass 2: composite the collected page snapshots into the final
            // canvas. All page bitmaps already exist as independent
            // UIImages — no nested drawHierarchy here.
            chatScreenshotLogger.info("[Stage5-Composite] \(ms()) BEGIN finalCanvas=\(String(format: "%.0fx%.0f", finalSize.width, finalSize.height)) sliceCount=\(slices.count)")
            let image = renderer(size: finalSize, format: format, bg: bg) { _ in
                for (i, slice) in slices.enumerated() {
                    let sliceH = slice.contentEnd - slice.contentStart
                    guard sliceH > 0, let cg = slice.snap.cgImage else {
                        self.chatScreenshotLogger.info("[Stage5-Composite] \(ms()) slice[\(i)] SKIP sliceH=\(String(format: "%.1f", sliceH)) hasCG=\(slice.snap.cgImage != nil)")
                        continue
                    }
                    let viewportYStart = slice.contentStart - slice.viewportContentY
                    let srcPx = CGRect(
                        x: 0,
                        y: viewportYStart * scale,
                        width: cvWidth * scale,
                        height: sliceH * scale
                    )
                    let dstY = slice.contentStart - turnTopY
                    if let cropped = cg.cropping(to: srcPx) {
                        let dst = CGRect(x: 0, y: dstY,
                                         width: cvWidth, height: sliceH)
                        UIImage(cgImage: cropped, scale: scale, orientation: .up).draw(in: dst)
                        self.chatScreenshotLogger.info("[Stage5-Composite] \(ms()) slice[\(i)] BLIT viewportYStart=\(String(format: "%.1f", viewportYStart)) srcPx=\(String(format: "%.0fx%.0f@%.0f,%.0f", srcPx.width, srcPx.height, srcPx.minX, srcPx.minY)) dstY=\(String(format: "%.1f", dstY)) dstH=\(String(format: "%.1f", sliceH))")
                    } else {
                        self.chatScreenshotLogger.info("[Stage5-Composite] \(ms()) slice[\(i)] CROP FAILED srcPx=\(String(format: "%.0fx%.0f@%.0f,%.0f", srcPx.width, srcPx.height, srcPx.minX, srcPx.minY)) cgSize=\(cg.width)x\(cg.height)")
                    }
                }
            }
            chatScreenshotLogger.info("[Stage5-Composite] \(ms()) END image=\(String(format: "%.0fx%.0f", image.size.width, image.size.height)) scale=\(image.scale)")

            cv.overrideUserInterfaceStyle = savedOverride
            cv.backgroundColor = savedCvBg
            cv.superview?.backgroundColor = savedParentBg

            // DEBUG: sample final image pixel
            if let cg = image.cgImage,
               let dp = cg.dataProvider, let data = dp.data,
               let ptr = CFDataGetBytePtr(data) {
                let bpp = cg.bitsPerPixel / 8
                let bpr = cg.bytesPerRow
                // Sample at (10, 10) — should be the background
                let offset = 10 * bpr + 10 * bpp
                let r = ptr[offset]; let g = ptr[offset+1]; let b = ptr[offset+2]
                let a = bpp >= 4 ? ptr[offset+3] : 255
                screenshotLogger.info("captureScrolling [DEBUG] FINAL image pixel(10,10) RGBA=(\(r),\(g),\(b),\(a)) bpp=\(bpp) size=\(cg.width)x\(cg.height)")
            }

            cv.contentOffset = savedOffset
            cv.layoutIfNeeded()
            self.scrollMode = savedScrollMode
            self.clampAfterSessionLoad = savedClampAfterSessionLoad
            chatScreenshotLogger.info("[Stage6-Exit] \(ms()) restored cv.contentOffset=\(String(format: "%.1f", savedOffset.y)) scrollMode=\(savedScrollMode == .autoScrolling ? "auto" : "browse") returning image=\(String(format: "%.0fx%.0f", image.size.width, image.size.height))")

            return image
        }

        private func renderer(size: CGSize, format: UIGraphicsImageRendererFormat, bg: UIColor,
                              actions: @escaping (UIGraphicsImageRendererContext) -> Void) -> UIImage {
            let r = UIGraphicsImageRenderer(size: size, format: format)
            return r.image { ctx in
                bg.setFill()
                ctx.fill(CGRect(origin: .zero, size: size))
                actions(ctx)
            }
        }

        // MARK: - UICollectionViewDataSourcePrefetching

        func collectionView(_ collectionView: UICollectionView, prefetchItemsAt indexPaths: [IndexPath]) {
            guard let vm, let layout = viewController?.messageListLayout else { return }
            // Items below come from previousSnapshotIds (snapshot-locked) — the
            // messages they're resolved against must be the SAME locked array,
            // or a concurrent loadSession() swap makes every lookup miss and
            // estimates collapse to the 44pt fallback. [T-ios-blocks-lost-render]
            let messages = snapshotMessages.isEmpty ? vm.messages : snapshotMessages
            let width = maxContentWidth
            for indexPath in indexPaths {
                let index = indexPath.item
                // Skip if we already have a measured or precalculated height.
                // estimateItemHeight calls NSAttributedString.boundingRect which invokes
                // CoreText font shaping (GSUB lookups) — for complex markdown blocks this
                // can take hundreds of ms per cell and accumulate into a watchdog crash
                // when the user scrolls back through long history. See 3a9fb98 for the
                // matching configureCell guard.
                guard layout.cachedHeight(at: index) == nil,
                      !layout.hasPrecalcHeight(at: index) else { continue }
                guard index < previousSnapshotIds.count else { continue }
                let item = previousSnapshotIds[index]
                let est = Self.estimateItemHeight(item, messages: messages, width: width)
                layout.setEstimatedHeight(est, at: index)
            }
        }

        // MARK: - UIScrollViewDelegate

        func scrollViewWillBeginDragging(_ scrollView: UIScrollView) {
            // [T-scroll-resume-no-touch] A real gesture takes over: drop the
            // fallback so it can't fire mid-drag.
            settleFallbackWork?.cancel()
            settleFallbackWork = nil
            // [T-settle-no-jump] 手指已经在动，先补上次欠下的高度校正。
            if pendingSettleFlush {
                pendingSettleFlush = false
                settleAfterInteraction(scrollView)
            }
            AppLogger(category: "ScrollDiag").info("[ScrollDiag][willBeginDragging] offset=\(String(format: "%.0f", scrollView.contentOffset.y)) contentSize=\(String(format: "%.0f", scrollView.contentSize.height)) visibleCells=\(viewController?.collectionView?.visibleCells.count ?? -1)")
            #if DEBUG
            // [DecelDisplayLink] Safety: if the user grabs again mid-decel, stop
            // the previous link so it doesn't keep ticking under the new gesture.
            stopDecelDisplayLink()
            #endif
            scrollMode = .userBrowsing
            // Cancel session-load clamp immediately — user has started interacting.
            clampAfterSessionLoad = false
            // A manual drag breaks the up-button's turn-walk chain: the next tap
            // should re-anchor to wherever the user landed, not continue the old
            // sequence.
            lastJumpedUserId = nil
            viewController?.messageListLayout?.deferSelfSizing = true
            vm?.setStreamingUIUpdatesSuspended(true)
        }

        func scrollViewWillEndDragging(
            _ scrollView: UIScrollView,
            withVelocity velocity: CGPoint,
            targetContentOffset: UnsafeMutablePointer<CGPoint>
        ) {
            // [ScrollDecel] Fires the instant the finger lifts and UIKit has
            // projected where the deceleration will land. Logs the launch
            // velocity + projected target so the upcoming decel can be
            // correlated to the content region it's about to render.
            decelTargetOffset = targetContentOffset.pointee.y
            #if DEBUG
            AppLogger(category: "ScrollDecel").info("[ScrollDecel][willEndDragging] vy=\(String(format: "%.0f", velocity.y))pt/s offset=\(String(format: "%.0f", scrollView.contentOffset.y)) → target=\(String(format: "%.0f", decelTargetOffset)) projDist=\(String(format: "%.0f", decelTargetOffset - scrollView.contentOffset.y)) cs=\(String(format: "%.0f", scrollView.contentSize.height))")
            #endif
        }

        func scrollViewDidEndDragging(_ scrollView: UIScrollView, willDecelerate decelerate: Bool) {
            // [T-scroll-resume-no-touch] Resume streaming UI updates the moment
            // the finger lifts. They used to be resumed only inside
            // `settleAfterInteraction`, which itself waited for the NEXT drag —
            // so after a single scroll the list froze: thinking text stopped
            // growing, and a collapsed thinking block kept its expanded height
            // (leaving a blank slab) until some later update forced a relayout.
            vm?.setStreamingUIUpdatesSuspended(false)
            if !decelerate {
                // [T-settle-no-jump] 松手不立刻重排：此时换高度会让整段内容
                // 位移一次（"抖一下停在不认识的位置"）。留到下次开始滑动时做。
                if isWithinBottom(reacquireAutoScrollThreshold) {
                    scrollMode = .autoScrolling
                }
                pendingSettleFlush = true
                scheduleSettleFallback()
            }
        }

        func scrollViewWillBeginDecelerating(_ scrollView: UIScrollView) {
            // [ScrollDecel] DECELERATION START — the marker the analysis hangs
            // off. Every subsequent slow frame is logged as "+Xms into decel".
            let now = CACurrentMediaTime()
            decelStartTime = now
            decelLastFrameTime = now
            decelStartOffset = scrollView.contentOffset.y
            decelFrameCount = 0
            decelSlowFrameCount = 0
            #if DEBUG
            let visibleN = viewController?.collectionView?.visibleCells.count ?? -1
            AppLogger(category: "ScrollDecel").info("[ScrollDecel][BEGIN] offset=\(String(format: "%.0f", decelStartOffset)) target=\(String(format: "%.0f", decelTargetOffset)) decelDist=\(String(format: "%.0f", decelTargetOffset - decelStartOffset)) visibleCells=\(visibleN) deferSelfSizing=\((viewController?.messageListLayout?.deferSelfSizing ?? false) ? 1 : 0)")
            // [DecelDisplayLink] Start the real-frame-rate meter only for this
            // decel phase. Drops/summary go to the log; CADisplayLink is removed
            // in scrollViewDidEndDecelerating below.
            startDecelDisplayLink()
            #endif
        }

        func scrollViewDidEndDecelerating(_ scrollView: UIScrollView) {
            // [ScrollDecel] DECELERATION END — summarize the phase: total
            // duration, frames, how many were slow (dropped), final offset.
            if decelStartTime > 0 {
                #if DEBUG
                let dur = (CACurrentMediaTime() - decelStartTime) * 1000
                AppLogger(category: "ScrollDecel").info("[ScrollDecel][END] dur=\(String(format: "%.0f", dur))ms frames=\(self.decelFrameCount) slowFrames=\(self.decelSlowFrameCount) offset \(String(format: "%.0f→%.0f", self.decelStartOffset, scrollView.contentOffset.y)) (target was \(String(format: "%.0f", self.decelTargetOffset)))")
                // [DecelDisplayLink] Print the REAL frame-rate summary for this
                // decel and stop the link. If actualFps≈vsync and drops=0 the
                // visual "jitter" wasn't a dropped frame at all.
                logDecelDisplayLinkSummary()
                stopDecelDisplayLink()
                #endif
                decelStartTime = 0
            }
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                // [T-settle-no-jump] 减速结束也不重排，等下次交互。
                if self.isWithinBottom(self.reacquireAutoScrollThreshold) {
                    self.scrollMode = .autoScrolling
                }
                self.pendingSettleFlush = true
                // [T-scroll-resume-no-touch] 惯性停下 = 交互结束，立刻恢复刷新，
                // 并把这次欠下的重排用兜底定时器补掉（不再等下一次手势）。
                self.vm?.setStreamingUIUpdatesSuspended(false)
                self.scheduleSettleFallback()
            }
        }

        /// [ScrollDecel] Called from scrollViewDidScroll. While decelerating,
        /// measures the gap since the previous frame; a gap above the threshold
        /// is a dropped/janky frame and gets logged with how far into the decel
        /// it happened, the current offset/scroll direction, and how many cells
        /// are on screen (heavy cells = expensive sizeThatFits). This is the
        /// "which stage of the decel started the costly render" signal.
        private func logDecelFrameIfSlow(_ scrollView: UIScrollView) {
            #if DEBUG
            guard decelStartTime > 0, scrollView.isDecelerating else { return }
            let now = CACurrentMediaTime()
            let gap = now - decelLastFrameTime
            decelLastFrameTime = now
            decelFrameCount += 1
            guard gap > decelSlowFrameThreshold else { return }
            decelSlowFrameCount += 1
            let sinceStart = (now - decelStartTime) * 1000
            let off = scrollView.contentOffset.y
            let dir = off >= decelStartOffset ? "↓" : "↑"
            let visibleN = viewController?.collectionView?.visibleCells.count ?? -1
            AppLogger(category: "ScrollDecel").warning("[ScrollDecel][SLOW-FRAME] +\(String(format: "%.0f", sinceStart))ms into decel gap=\(String(format: "%.0f", gap * 1000))ms offset=\(String(format: "%.0f", off))\(dir) remainToTarget=\(String(format: "%.0f", self.decelTargetOffset - off)) visibleCells=\(visibleN) frame#\(self.decelFrameCount)")
            #endif
        }

        // MARK: - [DecelDisplayLink] CADisplayLink frame meter (DEBUG only)
        //
        // The existing `[ScrollDecel] SLOW-FRAME` log measures the wall-clock gap
        // between consecutive `scrollViewDidScroll` callbacks. That is NOT the
        // same as a real dropped frame: during the tail of a decel UIKit stops
        // calling scrollViewDidScroll for the frames where contentOffset doesn't
        // visually change (snap-to-target), so a 250ms "gap" can happen with the
        // main thread completely idle and CADisplayLink ticking 16.7ms steady —
        // a false positive for jank. Run a CADisplayLink only during the decel
        // and measure actual frame intervals; >1.5× the expected vsync interval
        // is a real dropped frame.
        #if DEBUG
        private var decelDisplayLink: CADisplayLink?
        private var decelDLLastTimestamp: CFTimeInterval = 0
        private var decelDLFrames: Int = 0
        private var decelDLDrops: Int = 0
        private var decelDLMinGapMs: Double = .infinity
        private var decelDLMaxGapMs: Double = 0
        private var decelDLExpectedMs: Double = 16.67

        @objc private func decelDisplayLinkTick(_ link: CADisplayLink) {
            // The first tick has no prior timestamp — establish the baseline + expected interval.
            if decelDLLastTimestamp == 0 {
                decelDLLastTimestamp = link.timestamp
                decelDLExpectedMs = (link.targetTimestamp - link.timestamp) * 1000
                return
            }
            let gapMs = (link.timestamp - decelDLLastTimestamp) * 1000
            decelDLLastTimestamp = link.timestamp
            decelDLFrames += 1
            if gapMs < decelDLMinGapMs { decelDLMinGapMs = gapMs }
            if gapMs > decelDLMaxGapMs { decelDLMaxGapMs = gapMs }
            // A real dropped frame: gap exceeds 1.5× the expected vsync interval.
            // At 120Hz expected≈8.33ms → threshold≈12.5ms; at 60Hz ≈16.67ms → 25ms.
            let dropThreshold = decelDLExpectedMs * 1.5
            if gapMs > dropThreshold {
                decelDLDrops += 1
                let cv = viewController?.collectionView
                let off = cv?.contentOffset.y ?? 0
                let sinceStart = (CACurrentMediaTime() - decelStartTime) * 1000
                let dropped = Int((gapMs / decelDLExpectedMs).rounded()) - 1
                AppLogger(category: "ScrollDecel").warning("[DecelDisplayLink][DROP] +\(String(format: "%.0f", sinceStart))ms into decel gap=\(String(format: "%.1f", gapMs))ms (expected \(String(format: "%.1f", self.decelDLExpectedMs))ms, ~\(dropped) frame(s) dropped) offset=\(String(format: "%.0f", off)) remainToTarget=\(String(format: "%.0f", self.decelTargetOffset - off)) frame#\(self.decelDLFrames)")
            }
        }

        private func startDecelDisplayLink() {
            stopDecelDisplayLink()
            decelDLLastTimestamp = 0
            decelDLFrames = 0
            decelDLDrops = 0
            decelDLMinGapMs = .infinity
            decelDLMaxGapMs = 0
            let link = CADisplayLink(target: self, selector: #selector(decelDisplayLinkTick(_:)))
            link.add(to: .main, forMode: .common)
            decelDisplayLink = link
        }

        private func stopDecelDisplayLink() {
            decelDisplayLink?.invalidate()
            decelDisplayLink = nil
        }

        private func logDecelDisplayLinkSummary() {
            guard decelDLFrames > 0 else { return }
            let dur = (CACurrentMediaTime() - decelStartTime) * 1000
            let actualFps = decelDLFrames > 0 ? Double(decelDLFrames) / (dur / 1000) : 0
            let minGap = decelDLMinGapMs.isFinite ? decelDLMinGapMs : 0
            AppLogger(category: "ScrollDecel").info("[DecelDisplayLink][SUMMARY] dur=\(String(format: "%.0f", dur))ms frames=\(self.decelDLFrames) drops=\(self.decelDLDrops) actualFps=\(String(format: "%.1f", actualFps)) gapRange=[\(String(format: "%.1f", minGap))..\(String(format: "%.1f", self.decelDLMaxGapMs))]ms expected=\(String(format: "%.1f", self.decelDLExpectedMs))ms")
        }
        #endif

        /// Track last logged offset to detect jumps after settle.
        private var lastLoggedOffset: CGFloat = 0
        private var settleJustFinished = false

        func scrollViewDidScroll(_ scrollView: UIScrollView) {
            // [T-ios-wheel-scroll-pin-fight] Leave auto-follow when the user
            // scrolls up with an INDIRECT pointer (mouse wheel, trackpad,
            // iPhone Mirroring).
            //
            // `scrollViewWillBeginDragging` is the only ordinary way out of
            // `.autoScrolling` (the other two are scroll-to-top and the
            // screenshot pass), and indirect scrolling never fires it -- it is
            // not a touch drag. So the mode stayed `.autoScrolling` no matter
            // how far the user scrolled, and the contentSize KVO re-pinned the
            // viewport on every self-sizing tick: at the bottom, where cells
            // are still measuring, that reads as the view repeatedly yanking
            // itself back down. (The `[KVO] PIN-WHILE-SCROLLING ... MODE SHOULD
            // BE userBrowsing` line exists for exactly this case.)
            //
            // Scoped to INDIRECT scrolling only, so a touch-only device cannot
            // reach this at all and its behaviour is bit-for-bit unchanged --
            // see `isIndirectScroll`. Within that scope the trigger is the
            // offset moving up, and every other condition is a veto. Each guard
            // below protects one behaviour that must survive:
            //
            //   - moved up by more than noise -> streaming (offset grows) and
            //     cell self-sizing jitter (a few pt) can never trigger it;
            //   - not animating to bottom -> the scroll-to-bottom button's
            //     animation travels upward and must not cancel itself;
            //   - not in the session-load clamp -> the first-load settle window
            //     adjusts the offset on its own and is not user intent.
            //
            // The way back in is untouched: `settleAfterInteraction` re-acquires
            // auto-scroll only within `reacquireAutoScrollThreshold` (4pt) of the
            // bottom, the tight rule [T-ios-trackpad-scroll-jitter] already
            // settled on. Touch dragging is unaffected -- it still goes through
            // `scrollViewWillBeginDragging` and gets there first.
            let offsetY = scrollView.contentOffset.y
            if scrollMode == .autoScrolling,
               Self.isIndirectScroll(scrollView),
               !isAnimatingScrollToBottom,
               !clampAfterSessionLoad,
               offsetY < lastDidScrollOffsetY - indirectScrollExitThreshold {
                AppLogger(category: "ScrollDiag").info("[ScrollDiag][indirectScrollExit] offset \(String(format: "%.0f", lastDidScrollOffsetY))→\(String(format: "%.0f", offsetY)) panState=\(scrollView.panGestureRecognizer.state.rawValue) touches=\(scrollView.panGestureRecognizer.numberOfTouches) tracking=\(scrollView.isTracking) decel=\(scrollView.isDecelerating) — auto→browse")
                scrollMode = .userBrowsing
                // Same follow-ups willBeginDragging performs for a touch drag.
                lastJumpedUserId = nil
                viewController?.messageListLayout?.deferSelfSizing = true
            }
            lastDidScrollOffsetY = offsetY

            // [ScrollDecel] Detect dropped frames during the deceleration phase
            // (cheap: early-returns unless decelerating + frame gap exceeded).
            logDecelFrameIfSlow(scrollView)
            #if DEBUG
            // [T-ios-scroll-metrics-ring] Per-frame offset/contentSize sample —
            // lets the pulled trace reconstruct exactly when visible content
            // shifted vs when the offset moved (jitter = the two disagreeing).
            ScrollMetricsRecorder.shared.record(
                kind: "scroll", a: scrollView.contentOffset.y,
                b: scrollView.contentSize.height,
                pos: scrollView.isDecelerating ? "decel" : (scrollView.isTracking ? "drag" : "idle"),
                offset: scrollView.contentOffset.y)
            #endif
            if let vm {
                // IMPORTANT: only write when the value actually changes.
                // `isNearBottom` is `@Published`, and every write broadcasts
                // `objectWillChange` to every SwiftUI view observing the VM —
                // triggering a full AttributeGraph invalidation+re-evaluation
                // pass on the SwiftUI update thread. On iPhone 8 this was
                // burning 100% of one CPU core every scroll frame.
                let nb = isNearBottom()
                if vm.isNearBottom != nb {
                    #if DEBUG
                    // Diagnostics: record every isNearBottom TRANSITION with the
                    // scroll position and the user-turn the viewport is in, plus
                    // the resulting up/down-button visibility (!messages.empty &&
                    // !isNearBottom). Only fires on change, so it stays off the
                    // per-frame hot path. ScrollMetricsRecorder is DEBUG-only.
                    let turn = currentViewportUserTurn()
                    ScrollMetricsRecorder.shared.record(kind: "nbChange",
                        idx: turn.index, a: nb ? 1 : 0, b: Double(turn.total),
                        pos: "buttonsVisible=\(!vm.messages.isEmpty && !nb)",
                        offset: Double(scrollView.contentOffset.y),
                        note: Self.nbDump(viewController?.collectionView))
                    #endif
                    vm.isNearBottom = nb
                }
                let atTop = isAtContentTop()
                if vm.isAtFirstTurn != atTop { vm.isAtFirstTurn = atTop }
                vm.contentOffsetYSignal.send(scrollView.contentOffset.y)
            }
            // Detect offset jumps right after settle
            if settleJustFinished {
                let delta = scrollView.contentOffset.y - lastLoggedOffset
                if abs(delta) > 2 {
                    AppLogger(category: "Settle").debug("[Settle] POST-SETTLE JUMP offset \(String(format: "%.1f→%.1f", lastLoggedOffset, scrollView.contentOffset.y)) delta=\(String(format: "%.1f", delta)) tracking=\(scrollView.isTracking) decel=\(scrollView.isDecelerating) contentSize=\(String(format: "%.1f", scrollView.contentSize.height))")
                    settleJustFinished = false
                }
            }
            // [ScrollStall] Per-second scroll trajectory: offset, distance moved
            // since last flush, mode, tracking/decel state. Helps correlate
            // hitches with offset bursts.
            scrollSamples += 1
            let now = CACurrentMediaTime()
            if now - lastScrollFlush > 1.0 {
                let off = scrollView.contentOffset.y
                let dist = abs(off - lastScrollFlushOffset)
                AppLogger(category: "ScrollStall").debug("[SCR] last1s samples=\(scrollSamples) offset=\(String(format: "%.0f", off)) Δdist=\(String(format: "%.0f", dist)) cs=\(String(format: "%.0f", scrollView.contentSize.height)) mode=\(self.scrollMode == .autoScrolling ? "auto" : "browse") tracking=\(scrollView.isTracking ? 1 : 0) decel=\(scrollView.isDecelerating ? 1 : 0) deferred=\((self.viewController?.messageListLayout?.deferSelfSizing ?? false) ? 1 : 0)")
                scrollSamples = 0
                lastScrollFlushOffset = off
                lastScrollFlush = now
            }
        }
        private var scrollSamples = 0
        private var lastScrollFlushOffset: CGFloat = 0
        private var lastScrollFlush: CFTimeInterval = 0

        // [ScrollDecel] Deceleration-phase instrumentation. Lets us pin a
        // dropped frame to "Xms into the decel, at offset Y" so the
        // scroll-jank trace's micro-hangs can be aligned to the exact moment
        // and content region where the costly render started.
        private var decelStartTime: CFTimeInterval = 0
        private var decelStartOffset: CGFloat = 0
        private var decelTargetOffset: CGFloat = 0
        private var decelLastFrameTime: CFTimeInterval = 0
        private var decelFrameCount = 0
        private var decelSlowFrameCount = 0
        /// A frame gap above this (seconds) during deceleration is a dropped
        /// frame worth logging. ~32ms ≈ two missed frames at 60Hz / several at
        /// 120Hz — low enough to catch the jitter, high enough to stay quiet
        /// on smooth scrolls.
        private let decelSlowFrameThreshold: CFTimeInterval = 0.032

        func scrollViewDidEndScrollingAnimation(_ scrollView: UIScrollView) {
            isAnimatingScrollToBottom = false
            // Final clamp: ensure offset doesn't exceed actual content bounds
            // after the animation completes (contentSize may have changed mid-flight).
            guard let cv = viewController?.collectionView else { return }
            let maxOff = max(0, cv.contentSize.height - cv.bounds.height + cv.adjustedContentInset.bottom)
            if cv.contentOffset.y > maxOff {
                cv.contentOffset.y = maxOff
            }
        }

        func scrollViewDidScrollToTop(_ scrollView: UIScrollView) {
            scrollMode = .userBrowsing
        }

        /// [T-ios-defer-retry-never-consumed] Recursively walks a cell's subview
        /// tree and applies `body` to every hosted `SelectableMarkdownTextView`.
        /// Mirrors `invalidateTableAttachmentsInSubviews` in
        /// MessageListInfrastructure — the markdown view is nested several
        /// levels inside the UIHostingConfiguration's view tree, so there is no
        /// direct handle on it from the cell.
        private static func forEachMarkdownTextView(in view: UIView,
                                                    _ body: (SelectableMarkdownTextView) -> Void) {
            if let tv = view as? SelectableMarkdownTextView { body(tv) }
            for sub in view.subviews { forEachMarkdownTextView(in: sub, body) }
        }

        /// [T-scroll-resume-no-touch] 松手/惯性结束后，用一个短定时器把这次欠下的
        /// 重排补掉。原来这笔账只在"下一次开始滑动"时才还，用户不碰屏幕就一直
        /// 欠着：内容不再更新，收起的思考卡也停在展开高度（那一块空白）。
        /// [T-sheet-close-no-jump] 释放内边距后，把内容位置钉回原处。
        /// 连续三次（同轮 / 下一轮 / 约 0.08s）覆盖 UIKit 的内边距调整窗口。
        private func pinContentOffset(_ target: CGFloat) {
            var attempt = 0
            func pin() {
                guard let cv = self.viewController?.collectionView else { return }
                attempt += 1
                if !cv.isTracking, !cv.isDragging, !cv.isDecelerating {
                    let dy = cv.contentOffset.y - target
                    if abs(dy) > 0.5, abs(dy) < 200 {
                        cv.setContentOffset(CGPoint(x: cv.contentOffset.x, y: target), animated: false)
                        AppLogger(category: "ScrollDiag").info("[ScrollDiag][sheetCloseRestore] attempt=\(attempt) Δ=\(String(format: "%.1f", dy))")
                    }
                }
                if attempt < 3 {
                    DispatchQueue.main.asyncAfter(deadline: .now() + (attempt == 1 ? 0 : 0.06)) { pin() }
                }
            }
            pin()
        }

        private func scheduleSettleFallback() {
            settleFallbackWork?.cancel()
            let work = DispatchWorkItem { [weak self] in
                guard let self, let cv = self.viewController?.collectionView,
                      !cv.isTracking, !cv.isDragging, !cv.isDecelerating else { return }
                // 收起的思考卡欠着的那次"变矮"先还掉，再补重排。
                if !self.thinkingHeightState.pendingItems.isEmpty {
                    self.flushThinkingShapeChanges()
                }
                guard self.pendingSettleFlush else { return }
                self.pendingSettleFlush = false
                self.settleAfterInteraction(cv)
            }
            settleFallbackWork = work
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.3, execute: work)
        }

        private func settleAfterInteraction(_ scrollView: UIScrollView) {
            // Re-acquire auto-scroll only when the user settled essentially at
            // the bottom (tight threshold), not merely "near" it. This stops
            // small trackpad scrolls on iPad from snapping back to the bottom
            // and jittering. [T-ios-trackpad-scroll-jitter]
            let atBottom = isWithinBottom(reacquireAutoScrollThreshold)
            let nearBottom = isNearBottom()
            if atBottom {
                scrollMode = .autoScrolling
            }
            guard let layout = viewController?.messageListLayout,
                  let cv = viewController?.collectionView else { return }

            let deferredCount = layout.deferredHeightCount
            AppLogger(category: "Settle").debug("[Settle] BEGIN mode=\(scrollMode == .autoScrolling ? "auto" : "browse") nearBottom=\(nearBottom) offset=\(String(format: "%.1f", cv.contentOffset.y)) contentSize=\(String(format: "%.1f", cv.contentSize.height)) deferredHeights=\(deferredCount) hasPendingSnapshot=\(hasPendingSnapshot)")

            // Capture BEFORE any correction, using identity rather than a row
            // number. Numeric offset restoration cannot preserve visible content
            // when deferred cells above the viewport shrink.
            let anchorIP = cv.indexPathsForVisibleItems.min()
            let anchorItem = anchorIP.flatMap { dataSource?.itemIdentifier(for: $0) }
            let anchorPreY = anchorIP.flatMap { layout.layoutAttributesForItem(at: $0)?.frame.minY }
            let savedOffset = cv.contentOffset.y
            isFlushing = true
            layout.suppressContentOffsetAdjustment = true
            defer {
                layout.suppressContentOffsetAdjustment = false
                isFlushing = false
            }

            // Re-enable self-sizing so future layout passes use real heights.
            layout.deferSelfSizing = false
            // Shape debt bypasses the text throttle and shares this settle's
            // anchor owner; suspended streaming is allowed only inside isFlushing.
            flushThinkingShapeChanges()

            // Consume only pending host evidence. No global cache reset and no
            // TextKit dependency: tool and thinking cards follow this path too.
            func consumeHostShrink(in view: UIView) {
                (view as? IOS15HostingHeightResettable)?.consumeIOS15PendingStableShrink()
                for child in view.subviews { consumeHostShrink(in: child) }
            }
            for cell in cv.visibleCells { consumeHostShrink(in: cell) }

            // [T-ios-defer-retry-never-consumed] Now that the defer window is
            // genuinely closed, let every visible markdown view apply a
            // correction it had to skip while the window was open.
            //
            // `SelectableMarkdownTextView.invalidateCellSizeIfNeeded` bails out
            // when `deferSelfSizing` is true, logging "will retry" and arming a
            // 0.6s timer. That timer is not a reliable consumer: it can fire
            // while the user is still dragging (landing back in the same bail),
            // and once the stream stops mutating the text storage the
            // fingerprint early-exit swallows the re-measure entirely — the
            // correction is then lost until the session is re-entered. Field
            // repro 2026-08-09: three skips in one session, none consumed; the
            // 11:01:27 one left a ~197pt error on screen for the remaining 38s
            // of the log, which is why the user could screenshot the overlap.
            //
            // Only views that actually owe a correction do any work — the call
            // is an early `guard` on a Bool for everyone else, so this adds no
            // measurement to the normal settle path.
            for cell in cv.visibleCells {
                Self.forEachMarkdownTextView(in: cell) { $0.consumeDeferredCorrectionIfNeeded() }
            }

            // [SettleJitter] Evidence capture (H1): the flush below re-flows
            // frames from corrected heights but restores only the numeric
            // offset — if cells ABOVE the viewport changed height, the same
            // offset now shows different content. Anchor on the top visible
            // cell's screen-relative y before/after to quantify the jump the
            // user actually sees at decel end.
            layout.applyDeferredHeights()
            layout.invalidateLayout()
            cv.layoutIfNeeded()

            // [SeedHeal] A seeded height is only a guess from a prior appearance.
            // If the content render state changed while the seed still matched,
            // live measurement never runs (`seeded=N live=0` in field logs) and
            // the too-short row lets text overflow into the next one. Now that
            // scrolling has actually stopped, spend one real measure on the
            // visible rows that used a seed. Off-screen rows keep the cheap path.
            let seededVisible = cv.visibleCells.compactMap { $0 as? SelfSizingCell }
                .filter { $0.usedSeedForMeasurement }
            if !seededVisible.isEmpty {
                for cell in seededVisible { cell.clearCachedHeight() }
                layout.invalidateLayout()
                UIView.performWithoutAnimation { cv.layoutIfNeeded() }
                AppLogger(category: "CellSizing").info("[SeedHeal] re-measured \(seededVisible.count) seeded visible row(s) after settle")
            }

            if scrollMode == .userBrowsing {
                let currentIP = anchorItem.flatMap { dataSource?.indexPath(for: $0) }
                let postY = currentIP.flatMap { layout.layoutAttributesForItem(at: $0)?.frame.minY }
                let desired = savedOffset + ((postY ?? anchorPreY ?? 0) - (anchorPreY ?? postY ?? 0))
                let minOffset = -cv.adjustedContentInset.top
                let maxOffset = max(minOffset, cv.contentSize.height - cv.bounds.height + cv.adjustedContentInset.bottom)
                cv.contentOffset.y = min(max(desired, minOffset), maxOffset)
            }

            // [SettleJitter] Post-flush: same anchor item, new frame. screenΔ
            // is the on-screen displacement of the content the user is looking
            // at (0 = no visible jitter from the settle flush).
            if let item = anchorItem, let ip = dataSource?.indexPath(for: item), let preY = anchorPreY {
                cv.layoutIfNeeded()
                let postY = layout.layoutAttributesForItem(at: ip)?.frame.minY ?? preY
                let screenDelta = (postY - cv.contentOffset.y) - (preY - savedOffset)
                #if DEBUG
                // [T-ios-scroll-metrics-ring]
                ScrollMetricsRecorder.shared.record(
                    kind: "settle", idx: ip.item, a: screenDelta, b: postY - preY,
                    offset: Double(cv.contentOffset.y),
                    note: String(format: "savedOff=%.0f", savedOffset))
                #endif
                if abs(screenDelta) > 0.5 {
                    AppLogger(category: "SettleJitter").info("[SettleJitter][settle-shift] anchor=idx\(ip.item) screenΔ=\(String(format: "%+.1f", screenDelta)) frameY \(String(format: "%.0f", preY))→\(String(format: "%.0f", postY)) offset \(String(format: "%.0f", savedOffset))→\(String(format: "%.0f", cv.contentOffset.y))")
                }
            }

            vm?.setStreamingUIUpdatesSuspended(false)

            if hasPendingSnapshot {
                DispatchQueue.main.async { [weak self] in
                    self?.flushPendingSnapshotIfNeeded(caller: "settle")
                }
            }

            lastLoggedOffset = cv.contentOffset.y
            settleJustFinished = true
            // Auto-clear after 500ms
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
                self?.settleJustFinished = false
            }
            AppLogger(category: "Settle").debug("[Settle] END offset=\(String(format: "%.1f", cv.contentOffset.y)) contentSize=\(String(format: "%.1f", cv.contentSize.height))")
        }

    }
}

// MARK: - Tool Detail Sheet Presenter

/// Holds the state for the tool detail sheet, presented from a transparent overlay
/// on MessageListViewController — outside the UIHostingConfiguration cell tree.
/// This avoids the cell's `.transaction { disablesAnimations = true }` which would
/// suppress the sheet's slide-up animation, and prevents the double-present crash
/// caused by multiple cell bindings re-evaluating on shared state changes.
private final class ToolSheetPresenter: ObservableObject {
    struct SheetData: Identifiable {
        let id: UUID
        let block: AssistantBlock
        let toolBlocks: [AssistantBlock]
        let toolSnapshots: [ToolSnapshotItem]
        let browserPool: BrowserTabPool?
    }

    @Published var sheetData: SheetData?
    var onDismiss: (() -> Void)?
    var onBrowserTakeover: (() -> Void)?
    var onTakeoverDone: (() -> Void)?
}

// MARK: - Compact Summary Sheet Presenter

/// Same overlay pattern as ToolSheetPresenter — presents the compact summary
/// sheet outside the cell tree so `.transaction { disablesAnimations }` does
/// not suppress the sheet's slide-up animation.
private final class CompactSummaryPresenter: ObservableObject {
    @Published var summary: String?
    /// Forwarded into CompactSummarySheet so its "Revert Compact" button can
    /// invoke the view-model's revertCompact() without the sheet importing it.
    var onRevert: (() -> Void)?
}

/// Transparent SwiftUI view that owns the .sheet() modifier.
/// Installed as a child UIHostingController on MessageListViewController,
/// outside any UIHostingConfiguration cell tree.
private struct SheetOverlayView: View {
    @ObservedObject var toolPresenter: ToolSheetPresenter
    @ObservedObject var filePresenter: FileAttachmentPresenter
    @ObservedObject var compactPresenter: CompactSummaryPresenter
    let currentNoticeSummary: () -> CompactMarker?

    private func dismissFilePreview() {
        filePresenter.sheet = nil
    }

    var body: some View {
        Color.clear
            .frame(width: 0, height: 0)
            // [T-agent-transcript-navbar-lost] This host is a child VC inside
            // whatever navigation controller contains the message list, so
            // SwiftUI bridges ITS navigation-bar state to that controller. Its
            // root has no title and no toolbar, so that state computes as
            // "automatic -> hidden", and it is re-applied on presentation
            // events -- i.e. exactly when the tool sheet dismisses. When the
            // containing page is a NavigationStack ROOT (the agent transcript
            // page) that hides the page's bar for good. Pin visible so the
            // bridged state can never be "hidden"; a no-op where the bar is
            // already shown.
            .sheet(item: $filePresenter.sheet) { sheet in
                switch sheet {
                case .preview(let group):
                    FileAttachmentGroupPreview(group: group, onClose: dismissFilePreview)
                case .share(_, let url):
                    MinisShareSheet(url: url)
                }
            }
            // Videos get a real player, never the share sheet. Presented as a
            // full-screen cover because MinisVideoFullscreenPlayer draws its
            // own black chrome and hides the status bar.
            .fullScreenCover(item: $filePresenter.videoSheet) { video in
                MinisVideoFullscreenPlayer(fileURL: video.url)
                    // Capture the payload (and lease) through player teardown;
                    // reset/session change may already have cleared videoSheet.
                    .onDisappear {
                        withExtendedLifetime(video.queuedLease) {
                            filePresenter.queuedVideoDidDisappear(id: video.id)
                        }
                    }
            }
            .alert(
                AppLocalized("File Not Found"),
                isPresented: Binding(
                    get: { filePresenter.unavailableName != nil },
                    set: { if !$0 { filePresenter.unavailableName = nil } }
                ),
                presenting: filePresenter.unavailableName
            ) { _ in
                Button(AppLocalized("OK"), role: .cancel) {
                    filePresenter.unavailableName = nil
                }
            } message: { name in
                Text(String(format: AppLocalized("%@ is unavailable. It may have been deleted or not yet synced from iCloud."), name))
            }
            .sheet(item: $toolPresenter.sheetData) { data in
                if data.block.turnContinuation != nil {
                    TurnContinuationNoticeDetailView(block: data.block, latestSummary: currentNoticeSummary())
                } else {
                // [T-agent-tool-sheet-unified] Every tool block — the agent
                // block included — opens the same live sheet (this is the
                // path a tap in the collection view actually takes), with
                // human takeover wired through.
                ToolLiveSheet(
                    toolBlocks: data.toolBlocks,
                    initialIdx: data.toolBlocks.firstIndex(where: { $0.id == data.block.id }) ?? 0,
                    toolSnapshots: data.toolSnapshots,
                    browserPool: data.browserPool,
                    onBrowserTakeover: toolPresenter.onBrowserTakeover,
                    onTakeoverDone: toolPresenter.onTakeoverDone
                )
                }
            }
            .onChange(of: toolPresenter.sheetData?.id) { newVal in
                if newVal == nil {
                    toolPresenter.onDismiss?()
                }
            }
            .sheet(isPresented: Binding(
                get: { compactPresenter.summary != nil },
                set: { if !$0 { compactPresenter.summary = nil } }
            )) {
                CompactSummarySheet(
                    summary: compactPresenter.summary ?? "",
                    onRevert: compactPresenter.onRevert
                )
            }
    }
}

// OpenMinis 91901db. The old branch does not have the preview-tuck subsystem.
private extension Notification.Name {
    static let toolGroupToggled = Notification.Name("toolGroupToggled")
}

// MARK: - Tool Group Row (folded run of tool calls)

/// [T-fold-consecutive-tools] The one line that stands in for a folded run of
/// tool calls: "› Ran 5 tools", then a red "1 failed" / grey "1 cancelled"
/// when any member ended that way. Deliberately light — no fill, border or
/// icons — so it reads as a quiet summary between two replies rather than
/// another capsule. Type breakdown and durations live on the member capsules,
/// visible once the row is expanded.
///
/// Tapping posts `.toolGroupToggled` (object: `firstBlockId`) instead of
/// calling back into the list: the list owns the expanded state and the
/// height invalidation, the same split the thinking block uses.
struct ToolGroupRowView: View {
    let firstBlockId: UUID
    let toolCount: Int
    let failedCount: Int
    let cancelledCount: Int
    /// [T-fold-tool-duration] Summed execution time of the folded calls.
    var duration: TimeInterval? = nil
    let isExpanded: Bool

    /// Fixed so the list can estimate the row exactly (see
    /// `estimateItemHeight`), with no first-measure correction.
    static let rowHeight: CGFloat = 28

    private var title: String { AppLocalizedFormat("Ran %lld tools", Int64(toolCount)) }
    private var failedText: String { AppLocalizedFormat("%lld failed", Int64(failedCount)) }
    private var cancelledText: String { AppLocalizedFormat("%lld cancelled", Int64(cancelledCount)) }
    private var durationText: String? { duration.map(Self.durationText) }

    /// The tool capsule's own duration format ("0.4s", "45s", "2m 10s"), so
    /// the total reads like the per-call times it adds up.
    static func durationText(_ dur: TimeInterval) -> String {
        if dur < 1 { return String(format: "%.1fs", dur) }
        if dur < 60 { return String(format: "%.0fs", dur) }
        let mins = Int(dur) / 60
        let secs = Int(dur) % 60
        return "\(mins)m \(secs)s"
    }

    private var accessibilityText: String {
        var parts = [title]
        if let durationText { parts.append(durationText) }
        if failedCount > 0 { parts.append(failedText) }
        if cancelledCount > 0 { parts.append(cancelledText) }
        return parts.joined(separator: ", ")
    }

    var body: some View {
        HStack(spacing: 0) {
            HStack(spacing: 5) {
                Image(systemName: "chevron.right")
                    .font(.system(size: 10, weight: .semibold))
                    .rotationEffect(.degrees(isExpanded ? 90 : 0))
                Text(title)
                if let durationText {
                    Text(verbatim: "·")
                    Text(verbatim: durationText).monospacedDigit()
                }
                if failedCount > 0 {
                    Text(verbatim: "·")
                    Text(failedText).foregroundStyle(.red)
                }
                if cancelledCount > 0 {
                    Text(verbatim: "·")
                    Text(cancelledText)
                }
            }
            .font(.system(size: 13))
            .foregroundStyle(ChatColors.secondaryText)
            .lineLimit(1)
            .padding(.horizontal, 4)
            .frame(height: Self.rowHeight)
            .contentShape(Rectangle())
            .onTapGesture {
                NotificationCenter.default.post(name: .toolGroupToggled, object: firstBlockId)
            }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(accessibilityText)
            .accessibilityHint(isExpanded ? AppLocalized("Hides the tool calls") : AppLocalized("Shows each tool call"))
            .accessibilityAddTraits(.isButton)
            Spacer(minLength: 0)
        }
    }
}

/// [T-fold-consecutive-tools] Cell content for a `.toolGroup` row: the
/// folded-run summary line, laid out with the same width cap and gutter as
/// the block cells so it lines up with the capsules it stands in for.
struct BridgedToolGroupV3: View {
    @ObservedObject var message: ChatMessage
    let firstBlockId: UUID
    let group: ToolFoldPlanner.Group
    let duration: TimeInterval?
    let isExpanded: Bool
    var maxWidth: CGFloat

    var body: some View {
        ToolGroupRowView(
            firstBlockId: firstBlockId,
            toolCount: group.toolCount,
            failedCount: group.failedCount,
            cancelledCount: group.cancelledCount,
            duration: duration,
            isExpanded: isExpanded
        )
        .frame(maxWidth: maxWidth > 0 ? maxWidth : nil, alignment: .leading)
        .frame(maxWidth: .infinity)
        .padding(.horizontal, 16)
        .opacity(message.isCompactedHistory ? 0.5 : 1.0)
        .accessibilityIdentifier("assistantToolGroup")
    }
}
