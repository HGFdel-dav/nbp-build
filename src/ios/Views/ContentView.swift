import Combine
import PhotosUI
import SwiftUI
import UIKit
import Darwin
import UniformTypeIdentifiers

private let shareLog = AppLogger(category: "Share")
private let draftLog = AppLogger(category: "DraftSession")
// [T-stack-probe] 会话导航探针。用户报「列表里点会话没反应，但设置/返回/新建都能点」，
// 五六次都只能重启 App 才好。根因尚未证实，先埋点取证：每次点击、每次前后台切换
// 都记录 路径深度 / 已挂载的会话 / 当前目标，一旦「点了但 1.2 秒还没挂上」或者
// 「前台回来自检发现路径非空却什么都没挂」，就在日志里留一条 [StackProbe] 证据。
// 看日志：scripts 或技能 openminis-stack-probe。
private let stackLog = AppLogger(category: "StackProbe")

// MARK: - Session context-menu action channel

/// [T-ios-crash-contextmenu-uaf] Action relay for the sidebar session context
/// menu. Stored as @State in ContentView (stable lifetime); the concrete
/// SessionContextMenu view holds a reference to it but Equatable ignores it,
/// so SwiftUI's attribute-graph copy/release of the view struct only
/// retains/releases this single class reference — no closure captures that
/// could dangle.
@MainActor
private final class SessionMenuActionChannel {
    var handler: ((SessionMenuAction) -> Void)?
    func send(_ action: SessionMenuAction) { handler?(action) }
}

/// [T-ios-crash-objectdestroy-fab-uaf] Action relay for the draggable FABs,
/// mirroring SessionMenuActionChannel above and for the same reason.
///
/// `DraggableFAB` stores an `onTap` closure, and both call sites' closures
/// capture `self` (`openSession`, `fabDidDrag`, `showSearchBar`, …). That drags
/// a whole ContentView copy into a heap closure context; when SwiftUI's graph
/// teardown releases it, the stale copy is destroyed field-by-field after its
/// `@State` boxes are already gone — the `objectdestroy.NNTm` use-after-free.
///
/// Routing the action through a class with a stable lifetime means the stored
/// closure captures only this one reference, never the view struct.
@MainActor
private final class FABActionChannel {
    enum Action { case newChat, newChatInGroup(String), openSearch }
    var handler: ((Action) -> Void)?
    func send(_ action: Action) { handler?(action) }
}

/// One sidebar section: a date bucket (folderId == nil) or a folder section.
/// Equatable and cheap on purpose — the sidebar ForEach diffs this on every
/// transaction flush, so it must stay a [String] + small scalars, never a
/// [ChatSession] ([T-ios-session-list-equatable-jank]).
struct SidebarGroup: Equatable, Identifiable {
    /// [T-ios-sidebar-foreach-index-id] Stable identity for the section ForEach.
    ///
    /// The list was keyed by `\.offset` — the array INDEX. Group order is not
    /// stable: `groupedSessionIDs` emits "Pinned" only when a pinned session
    /// exists, folder groups sort by pin state and newest member, and date
    /// buckets appear and disappear as sessions age. Pinning one chat, or a
    /// background sync bumping a folder's newest `updatedAt`, renumbers every
    /// group after it, so SwiftUI sees the sections it already has under new
    /// identities and rebuilds them as remove+insert rather than an update.
    ///
    /// That is the churn the 2026-08-26 crash lands in: EXC_BAD_ACCESS in
    /// `assignWithTake for ForEachState.LazyEdits` inside a graph transaction,
    /// i.e. a double release while ForEach applied its edit list. The
    /// folderId/label pair is what actually names a group, and it survives
    /// reordering — an update stays an update.
    var id: String { folderId.map { "f:\($0)" } ?? "b:\(label)" }

    var label: String            // English key for date buckets; folder name otherwise

    /// Member session ids, in display order. Emptied when the folder is
    /// collapsed.
    ///
    /// [T-ios-foreach-lazyedits-dup-guard] DEFENSIVE: writes are de-duplicated,
    /// first occurrence wins. This is NOT a diagnosed fix — see the property's
    /// full rationale on `dedupedPreservingOrder` below.
    ///
    /// The invariant lives here, on the property, rather than at the two
    /// construction sites, so a third site added later cannot bypass it and so
    /// the `g.ids = []` collapse write is covered by the same rule.
    var ids: [String] {
        get { _ids }
        set { _ids = Self.dedupedPreservingOrder(newValue) }
    }
    private var _ids: [String] = []

    /// First occurrence wins, order otherwise untouched.
    ///
    /// Why this guard exists: the sidebar renders members with
    /// `ForEach(group.ids, id: \.self)`, i.e. keyed by the session id itself.
    /// A repeated id would hand SwiftUI two rows with the SAME identity inside
    /// one ForEach, which is a documented trigger for the double release this
    /// app has already crashed on twice —
    /// `assignWithTake for ForEachState.LazyEdits` →
    /// `_swift_release_dealloc`, EXC_BAD_ACCESS / KERN_PROTECTION_FAILURE at
    /// 0x24 (2026-08-26 on iOS 26.6.1, again 2026-09-17 on iOS 27.0, both
    /// iPhone18,1).
    ///
    /// Honest status: an audit on 2026-09-17 could NOT find a way to reach a
    /// duplicate. `groupedSessions` partitions with `continue`/`else if`,
    /// `filteredSessions` is a filter, both writes to `sessions` are
    /// @MainActor from `listSessions()`, and ChatStore's incremental
    /// `patchedSessionList` appends at most one row per cached entry. The
    /// crashing stack carries no app frames at all (frames 0-39 are
    /// libswiftCore / SwiftUICore / AttributeGraph / UIKitCore), so the .ips
    /// cannot name the offending view either. This is therefore a cheap
    /// backstop against one specific, known-fatal input shape — not a claim
    /// about the cause.
    ///
    /// If the crash STOPS after this ships, duplicates were reachable and the
    /// real bug is whatever produced them (a merge/restore path appending
    /// without deduping is the likeliest candidate); the `#if DEBUG` report in
    /// `computeGroupedSessionIDs` is what would name it. If the crash
    /// CONTINUES, duplicate identity was not the trigger and this guard should
    /// stay only as belt-and-braces while the search moves elsewhere.
    /// Explicit memberwise-equivalent init. Needed because the private `_ids`
    /// backing store suppresses the synthesised one, and required anyway so
    /// every construction path goes through the de-duplicating setter.
    init(label: String, ids: [String], folderId: String? = nil) {
        self.label = label
        self.folderId = folderId
        self.ids = ids          // via the setter — dedup applies here too
    }

    static func dedupedPreservingOrder(_ input: [String]) -> [String] {
        // Fast path: the overwhelmingly common case is already unique, and
        // this runs inside a hot AttributeGraph aggregation pass.
        var seen = Set<String>(minimumCapacity: input.count)
        var hasDuplicate = false
        for id in input where !seen.insert(id).inserted {
            hasDuplicate = true
            break
        }
        guard hasDuplicate else { return input }

        seen.removeAll(keepingCapacity: true)
        var out: [String] = []
        out.reserveCapacity(input.count)
        for id in input where seen.insert(id).inserted {
            out.append(id)
        }
        return out
    }
    var folderId: String? = nil
    var totalCount: Int = 0      // member count incl. hidden-by-collapse rows
    var hiddenByPage = 0
    var pagesShown = 1
    var glyphs: [FolderGlyph] = []   // top-3 distinct member category glyphs
    // Retain the ids before the collapsed projection erases the rows.
    var askMemberIds: [String] = []
    var anyUnread = false
    var anyActive = false
    var anyPaused = false
    var isCollapsed = false
    /// Sessions the user individually tucked away INSIDE this group
    /// ([T-sidebar-session-collapse]). Rendered as ONE strip row right under
    /// the group card; they re-enter `ids` only while that strip is expanded.
    /// Empty for date buckets (the feature is group-scoped).
    var collapsedIds: [String] = []
    /// Whether the collapsed strip is currently expanded (in-place peek).
    var collapseStripExpanded = false
    /// Aggregates over `collapsedIds` ONLY — the strip carries the running /
    /// unread / paused signals its hidden members would otherwise show.
    var collapsedAnyUnread = false
    var collapsedAnyActive = false
    var collapsedAnyPaused = false
    var isFolderPinned = false
    var latestDate: Date? = nil      // newest member updatedAt (nil = empty folder)
    var summarySessionId: String? = nil
    var summaryTitle: String? = nil  // newest member's title, for the subtitle line
    /// True on the FIRST folder group only: renders the "Groups" divider
    /// label (styled like the date-bucket headers) above the folder block.
    var showsGroupsHeader = false

    /// True when an EXPANDED group has at least one row to paint — a shown
    /// member or the tuck strip. Drives the card's corner segmentation: with
    /// every member tucked, the strip IS the bottom segment, so the card must
    /// stop drawing its own bottom arc ([T-sidebar-session-collapse]).
    var hasMemberRows: Bool { !ids.isEmpty || !collapsedIds.isEmpty }
}

/// A single composed-icon glyph. Small struct instead of a tuple because
/// tuples can't satisfy Equatable inside SidebarGroup's array.
struct FolderGlyph: Equatable {
    var systemName: String
    var color: Color
}

/// Projection of EXACTLY the per-session fields the sidebar grouping reads —
/// the memo key's session component. Deliberately excludes `lastMessage`
/// (the expensive field at the heart of [T-ios-session-list-equatable-jank]);
/// comparing N of these is a handful of short-string compares per element,
/// far cheaper than re-running the grouping.
private struct SidebarSessionKey: Equatable {
    let id: String
    let updatedAt: Date
    let pinnedAt: Date?
    let isPinned: Bool
    let folderId: String?
    let category: String?
    let title: String?
}

/// Every input `groupedSessionIDs` depends on. Compared (not hashed) so a
/// hit is provably identical input — no collision risk. The badge/activity
/// sets are IN the key on purpose: they're both the aggregation inputs and
/// the invalidation signal (a badge aging past the 24h window changes the
/// freshly-built set, which misses the memo — same "next ambient refresh"
/// timing the unmemoized per-member query had). `dayStamp` invalidates the
/// date buckets when the calendar day flips.
private struct SidebarGroupsMemoKey: Equatable {
    let sessions: [SidebarSessionKey]
    let folders: [ChatFolder]
    let collapsedFolderIds: Set<String>
    /// [T-sidebar-session-collapse] Per-session collapse state plus which
    /// strips are open. BOTH belong in the key: they change the produced
    /// `ids` / strip text, so a memo hit on stale values would render the
    /// previous arrangement.
    let collapsedSessionIds: Set<String>
    let expandedCollapseStrips: Set<String>
    let pendingDraftId: String?
    let pendingDraftFolderId: String?
    let isSearching: Bool
    let searchMatchedFolderIds: Set<String>
    let searchFolderPages: [String: Int]
    let folderPages: [String: Int]
    let selecting: Bool
    let revealIds: Set<String>
    let unreadIds: Set<String>
    let freshCornerIds: Set<String>
    let activeIds: Set<String>
    let dayStamp: Date
}

/// Reference-type memo box held in @State: mutating its contents during a
/// body evaluation is legal (no observed value changes, so no re-entrant
/// invalidation), and identity survives ContentView struct re-inits. A memo
/// hit returns the SAME [SidebarGroup] array instance, so the downstream
/// ForEach diff takes the identical-storage fast path instead of comparing
/// element-wise.
private final class SidebarGroupsMemo {
    var key: SidebarGroupsMemoKey?
    var groups: [SidebarGroup] = []
}

/// List-selection opt-out with an availability floor. The folder card row
/// must never become the List(selection:)'s selected value — its "tap" is
/// collapse/expand, not navigation — but .selectionDisabled is iOS 17+ and
/// the app floors at 16 (where the plain Button row doesn't self-select).
private struct SelectionDisabledIfAvailable: ViewModifier {
    func body(content: Content) -> some View {
        if #available(iOS 17.0, *) {
            content.selectionDisabled()
        } else {
            content
        }
    }
}

/// Tracks whether an expanded folder's header card has scrolled out above
/// the list's visible top, reporting only on TRANSITIONS (Bool onChange) so
/// scroll frames don't churn ContentView state. Lives in the header row's
/// background — geometry is read in .global and compared against the
/// threshold the mini-bar overlay measured, which sidesteps the known-flaky
/// preference propagation across List cell hosting boundaries entirely.
///
/// `lastMaxY` exists for the CULLING edge: when the List recycles the header
/// cell far offscreen, onDisappear is the only signal left, and it alone
/// can't tell "culled above" from "culled below". The last observed frame
/// disambiguates. onDisappear also fires on collapse and on entering select
/// mode (the header row unmounts) — those reports are harmless because the
/// mini-bar's display guard independently requires an expanded folder
/// outside select mode.
private struct FolderHeaderVisibilityProbe: View {
    let folderId: String
    let thresholdY: CGFloat
    let onVisibilityChange: (String, Bool) -> Void

    @State private var lastMaxY: CGFloat = .infinity

    var body: some View {
        GeometryReader { geo in
            let maxY = geo.frame(in: .global).maxY
            let hidden = maxY < thresholdY
            Color.clear
                .onAppear {
                    lastMaxY = maxY
                    onVisibilityChange(folderId, hidden)
                }
                .onChange(of: maxY) { newValue in
                    lastMaxY = newValue
                }
                .onChange(of: hidden) { newValue in
                    onVisibilityChange(folderId, newValue)
                }
                .onDisappear {
                    onVisibilityChange(folderId, lastMaxY < thresholdY)
                }
        }
    }
}

/// Folder card container: what visually separates a folder from the flat
/// session rows around it. On iOS 26+ this is the system Liquid Glass
/// material (`glassEffect`) in a continuous rounded rect; on earlier systems
/// it degrades to a deliberately plain filled card with a hairline stroke —
/// no custom blur, since `.blur` is an offscreen pass and this list is the
/// site of two archived scroll-perf incidents. The drop-target state draws an
/// accent tint + stroke ON TOP of either material, so drag feedback reads the
/// same on both OS generations.
/// One row's share of the expanded container's OUTER border. The top kind
/// draws the top arc + upper side walls, middle draws side walls only, and
/// bottom draws the lower walls + bottom arc — tiled across the group's rows
/// they form one continuous rounded-rect highlight, with no horizontal lines
/// at the row boundaries (which a per-segment full stroke would create).
private struct FolderSegmentBorder: Shape {
    enum Kind { case top, middle, bottom }
    let kind: Kind
    var radius: CGFloat = 16

    func path(in rect: CGRect) -> Path {
        var p = Path()
        switch kind {
        case .top:
            p.move(to: CGPoint(x: rect.minX, y: rect.maxY))
            p.addLine(to: CGPoint(x: rect.minX, y: rect.minY + radius))
            p.addArc(center: CGPoint(x: rect.minX + radius, y: rect.minY + radius),
                     radius: radius, startAngle: .degrees(180), endAngle: .degrees(270), clockwise: false)
            p.addLine(to: CGPoint(x: rect.maxX - radius, y: rect.minY))
            p.addArc(center: CGPoint(x: rect.maxX - radius, y: rect.minY + radius),
                     radius: radius, startAngle: .degrees(270), endAngle: .degrees(0), clockwise: false)
            p.addLine(to: CGPoint(x: rect.maxX, y: rect.maxY))
        case .middle:
            p.move(to: CGPoint(x: rect.minX, y: rect.minY))
            p.addLine(to: CGPoint(x: rect.minX, y: rect.maxY))
            p.move(to: CGPoint(x: rect.maxX, y: rect.minY))
            p.addLine(to: CGPoint(x: rect.maxX, y: rect.maxY))
        case .bottom:
            p.move(to: CGPoint(x: rect.minX, y: rect.minY))
            p.addLine(to: CGPoint(x: rect.minX, y: rect.maxY - radius))
            p.addArc(center: CGPoint(x: rect.minX + radius, y: rect.maxY - radius),
                     radius: radius, startAngle: .degrees(180), endAngle: .degrees(90), clockwise: true)
            p.addLine(to: CGPoint(x: rect.maxX - radius, y: rect.maxY))
            p.addArc(center: CGPoint(x: rect.maxX - radius, y: rect.maxY - radius),
                     radius: radius, startAngle: .degrees(90), endAngle: .degrees(0), clockwise: true)
            p.addLine(to: CGPoint(x: rect.maxX, y: rect.minY))
        }
        return p
    }
}

/// Edge highlight for the simulated glass: bright hairline in dark mode
/// (the reference system-folder look), a subtle dark line in light mode
/// (white would vanish on the light page).
private let folderEdgeHighlight = Color(UIColor { traits in
    traits.userInterfaceStyle == .dark
        ? UIColor(white: 1, alpha: 0.30)
        : UIColor(white: 0, alpha: 0.08)
})

/// Background for the expanded FAB search bar. Liquid Glass capsule on iOS 26+,
/// the original opaque capsule + hand-rolled shadow below it.
///
/// A modifier rather than a background view because the bar's content has to sit
/// INSIDE the glass: `.glassEffect` styles the view it is applied to, so the
/// text field and its icons ride within the material instead of being composited
/// over a separately-drawn shape.
private struct SearchBarSurface: ViewModifier {
    func body(content: Content) -> some View {
        if #available(iOS 26.0, *) {
            // No .clipShape needed — glassEffect(in:) already clips to the
            // capsule, and no .shadow: the material carries its own.
            content.glassEffect(.regular, in: .capsule)
        } else {
            content
                .background(Color(UIColor.secondarySystemBackground))
                .clipShape(Capsule())
                .shadow(color: .black.opacity(0.1), radius: 6, x: 0, y: 2)
        }
    }
}

/// Tags the search FAB and the expanded search bar with ONE shared
/// `glassEffectID`.
///
/// Currently INERT: `glassEffectID` only does anything inside a
/// `GlassEffectContainer`, and the FAB row no longer has one — that container
/// suppressed the new-chat FAB's context menu, see the note on `fabRow`. The
/// modifier is kept (harmless, and it costs nothing) so that if the container
/// is ever reinstated with the menu problem solved, the morph works again
/// without re-deriving the id plumbing. The row's scale+opacity transition is
/// what actually animates the swap today.
private struct FABGlassMorphID: ViewModifier {
    let namespace: Namespace.ID

    func body(content: Content) -> some View {
        if #available(iOS 26.0, *) {
            content.glassEffectID("fabSearch", in: namespace)
        } else {
            content
        }
    }
}

/// THE single source of truth for a folder surface's background — used
/// identically by the collapsed lone card and by every row of an expanded
/// group. Per the user's directive after several rounds of expanded-only
/// material tuning: there is NO expanded-specific material/tint/opacity
/// definition anymore. The only thing that varies by position is the SHAPE
/// (lone / top / middle / bottom corner segmentation) and how the border is
/// tiled; the fill comes from one place.
private struct FolderSurface: ViewModifier {
    enum Kind { case lone, top, middle, bottom }
    let kind: Kind

    /// The collapsed card's ACTUAL rendered color, eyedropper-sampled from
    /// device screenshots. Dark: RGB 18/18/18 — re-sampled with a probe
    /// build rendering REAL glass over a pure-black list with no pinned rows
    /// behind it (24 points, zero variance). The earlier 57/57/60 was
    /// contaminated: that screenshot's card had blurred colorful content
    /// showing through the glass, and the too-light constant is what read as
    /// a heavy solid slab against the black page. True glass sits nearly on
    /// the background and lets the edge hairline do the lifting — that IS
    /// the lightweight look. Light: RGB 252/252/252 (sampled over a clean
    /// light background, unaffected).
    /// Used for the expanded segments on iOS 26 instead of per-row
    /// glassEffect: glass pieces cannot merge across List rows (edge lines
    /// between every segment — twice rejected), and in THIS context glass
    /// has nothing to blur behind it (the container sits on the flat list
    /// background), so its rendered output IS effectively this constant
    /// color. Sampling it gives pixel-level brightness parity with the
    /// collapsed card, perfectly seamless tiling, and zero perf risk —
    /// chosen by the user over a preference-propagation spike.
    static let sampledGlassColor = Color(UIColor { traits in
        traits.userInterfaceStyle == .dark
            ? UIColor(red: 18/255.0, green: 18/255.0, blue: 18/255.0, alpha: 1)
            : UIColor(red: 252/255.0, green: 252/255.0, blue: 252/255.0, alpha: 1)
    })

    private var shape: AnyShape {
        switch kind {
        case .lone:
            return AnyShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
        case .top:
            return AnyShape(UnevenRoundedRectangle(
                topLeadingRadius: 16, bottomLeadingRadius: 0,
                bottomTrailingRadius: 0, topTrailingRadius: 16, style: .continuous))
        case .middle:
            return AnyShape(Rectangle())
        case .bottom:
            return AnyShape(UnevenRoundedRectangle(
                topLeadingRadius: 0, bottomLeadingRadius: 16,
                bottomTrailingRadius: 16, topTrailingRadius: 0, style: .continuous))
        }
    }

    func body(content: Content) -> some View {
        Group {
            // Two states, two deliberate treatments (user decision):
            // - COLLAPSED lone card: the sampled constant. glassEffect is a
            //   live material and a collapsed card scrolls past heterogeneous
            //   content (blurred colorful pinned rows), so live glass
            //   flickered frame to frame; the constant is what that glass
            //   rendered over the flat background anyway.
            // - EXPANDED segments: a real material for translucency. Member
            //   rows sit over the STABLE list background only — nothing
            //   colorful ever passes behind them — so the flicker mechanism
            //   doesn't apply, and the material keeps the container from
            //   reading as a dull solid slab. regularMaterial (the brighter
            //   tier; ultraThin ran too dark here before).
            if kind == .lone {
                if #available(iOS 26.0, *) {
                    content.background(shape.fill(Self.sampledGlassColor))
                } else {
                    content.background(shape.fill(Color(UIColor.secondarySystemBackground)))
                }
            } else {
                if #available(iOS 26.0, *) {
                    content.background(shape.fill(Color(UIColor.secondarySystemBackground)))
                } else {
                    content.background(shape.fill(Color(UIColor.secondarySystemBackground)))
                }
            }
        }
        .overlay {
            // Border: full hairline on the lone card (its existing look, sub-26
            // only — glass carries its own edge); tiled outer-perimeter
            // segments on expanded rows so the pieces read as one outline
            // without horizontal lines at the row boundaries.
            switch kind {
            case .lone:
                // With glass gone the card needs an explicit edge for
                // definition — the same highlight the expanded segments tile,
                // as a full perimeter here.
                if #available(iOS 26.0, *) {
                    RoundedRectangle(cornerRadius: 16, style: .continuous)
                        .stroke(folderEdgeHighlight, lineWidth: 0.75)
                } else {
                    RoundedRectangle(cornerRadius: 16, style: .continuous)
                        .stroke(Color(UIColor.separator).opacity(0.5), lineWidth: 0.5)
                }
            case .top:
                FolderSegmentBorder(kind: .top)
                    .stroke(folderEdgeHighlight, lineWidth: 0.75)
            case .middle:
                FolderSegmentBorder(kind: .middle)
                    .stroke(folderEdgeHighlight, lineWidth: 0.75)
            case .bottom:
                FolderSegmentBorder(kind: .bottom)
                    .stroke(folderEdgeHighlight, lineWidth: 0.75)
            }
        }
    }
}

private struct FolderCardBackground: ViewModifier {
    let isDropTarget: Bool
    let isExpanded: Bool

    private var dropShape: AnyShape {
        isExpanded
            ? AnyShape(UnevenRoundedRectangle(
                topLeadingRadius: 16, bottomLeadingRadius: 0,
                bottomTrailingRadius: 0, topTrailingRadius: 16, style: .continuous))
            : AnyShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
    }

    func body(content: Content) -> some View {
        content
            .modifier(FolderSurface(kind: isExpanded ? .top : .lone))
            .overlay {
                if isDropTarget {
                    ZStack {
                        dropShape.fill(Color.accentColor.opacity(0.15))
                        dropShape.stroke(Color.accentColor, lineWidth: 1.5)
                    }
                }
            }
    }
}

/// Middle/bottom rows of an expanded group: the SAME FolderSurface as the
/// collapsed card, with the corner segmentation and border tiling that
/// multi-row composition needs.
private struct FolderMemberRowBackground: View {
    let isLast: Bool

    var body: some View {
        Color.clear
            .modifier(FolderSurface(kind: isLast ? .bottom : .middle))
            .padding(.horizontal, 6)
            .padding(.bottom, isLast ? 4 : 0)
    }
}

/// Rename + dissolve alerts for the folder-header menu, extracted into a
/// modifier so their inline Binding(get:set:) expressions don't count against

// MARK: - [T-ios-foreach-lazyedits-dup-guard] Sidebar identity tracer

#if DEBUG
/// Records the sidebar's ForEach IDENTITY SEQUENCE on every body evaluation, so
/// the last line before a crash is the actual state SwiftUI was diffing.
///
/// Why this exists: the `ForEachState.LazyEdits` crash
/// (EXC_BAD_ACCESS / KERN_PROTECTION_FAILURE at 0x24, CODESIGNING/Invalid Page)
/// has been seen three times — 2026-08-26, and twice on 2026-09-17 — and its
/// stack carries **zero app frames**: frames 0-39 are libswiftCore /
/// SwiftUICore / AttributeGraph / UIKitCore, with only `MinisApp.$main()` and
/// `main` at the bottom. A .ips therefore cannot name the offending view, and
/// the one structural guess already tried (duplicate session ids) was falsified
/// when the crash recurred on a build that contained the dedup guard.
///
/// So instead of guessing again, record what ForEach was actually handed. A
/// LazyEdits fault is an edit-list fault: it happens while SwiftUI applies
/// inserts/removes/moves computed from the identity sequence. Logging that
/// sequence's TRANSITIONS gives the crash a cause to point at.
///
/// Deliberately DEBUG-only and transition-gated:
///  * the sidebar body re-evaluates on every activity tick and, in the
///    2026-09-17 report, under a display-link driven render — logging every
///    pass would be both a flood and a measurable drag on the very path being
///    diagnosed;
///  * it logs only when the identity sequence CHANGES, which is exactly when an
///    edit list is produced, i.e. the only passes that can crash this way.
///
/// This is instrumentation, not a fix. It must not alter what the body returns:
/// `note(...)` is a plain function called from the `let groups = …` binding
/// site, and its result is discarded — no extra view is inserted into the
/// ViewBuilder, so the view tree's shape is unchanged.
enum SidebarIdentityTracer {
    private static let logger = AppLogger(category: "SidebarIdentity")
    /// Per-list previous state, keyed by call site ("sidebar" / "selection").
    nonisolated(unsafe) private static var previous: [String: (sections: [String], rows: [String])] = [:]

    /// - Parameter site: which of the two sidebar lists is reporting.
    static func note(_ groups: [SidebarGroup], site: String) {
        let sections = groups.map(\.id)
        // Flattened row identities, in the order ForEach receives them. The
        // inner `ForEach(group.ids, id: \.self)` keys rows by the session id,
        // so this IS the identity sequence SwiftUI diffs.
        let rows = groups.flatMap(\.ids)

        guard let old = previous[site] else {
            previous[site] = (sections, rows)
            logger.debug("[\(site)] first pass — sections=\(sections.count) rows=\(rows.count)")
            return
        }
        guard old.sections != sections || old.rows != rows else { return }
        previous[site] = (sections, rows)

        // Describe the transition the way an edit list would: what left, what
        // arrived, and whether anything merely moved. A pure reorder is the
        // shape that historically crashed here (c86add406 was an index-keyed
        // reorder), so it is called out explicitly.
        let oldSectionSet = Set(old.sections), newSectionSet = Set(sections)
        let oldRowSet = Set(old.rows), newRowSet = Set(rows)
        let sectionsRemoved = oldSectionSet.subtracting(newSectionSet)
        let sectionsInserted = newSectionSet.subtracting(oldSectionSet)
        let rowsRemoved = oldRowSet.subtracting(newRowSet)
        let rowsInserted = newRowSet.subtracting(oldRowSet)
        let sectionsReordered = sectionsRemoved.isEmpty && sectionsInserted.isEmpty
            && old.sections != sections
        let rowsReordered = rowsRemoved.isEmpty && rowsInserted.isEmpty && old.rows != rows

        func brief(_ ids: Set<String>) -> String {
            ids.isEmpty ? "-" : ids.prefix(6).map { String($0.prefix(8)) }.joined(separator: ",")
                + (ids.count > 6 ? "+\(ids.count - 6)" : "")
        }

        logger.debug(
            "[\(site)] sections \(old.sections.count)->\(sections.count)"
            + " (-\(brief(sectionsRemoved)) +\(brief(sectionsInserted))"
            + "\(sectionsReordered ? " REORDER" : ""))"
            + " rows \(old.rows.count)->\(rows.count)"
            + " (-\(brief(rowsRemoved)) +\(brief(rowsInserted))"
            + "\(rowsReordered ? " REORDER" : ""))"
            + " sectionOrder=[\(sections.map { String($0.prefix(10)) }.joined(separator: "|"))]")

        // A duplicate here would mean SidebarGroup.ids' guard was bypassed —
        // impossible through the setter, but if it ever shows up it is the
        // whole answer, so check rather than assume.
        if rows.count != newRowSet.count {
            logger.error(
                "[\(site)] DUPLICATE ROW IDENTITY reached ForEach — "
                + "rows=\(rows.count) unique=\(newRowSet.count). "
                + "SidebarGroup.ids' dedup was bypassed; this is the crash shape.")
        }
    }
}
#endif

/// ContentView.body's type-check budget (adding them inline tipped the
/// compiler into "unable to type-check in reasonable time").
private struct FolderAlertsModifier: ViewModifier {
    @Binding var folderToRename: ChatFolder?
    @Binding var renameFolderText: String
    @Binding var renameFolderDesc: String
    @Binding var folderToDissolve: ChatFolder?
    /// [T-folder-duplicate-name] Every existing group, so a rename can detect a
    /// name collision before writing.
    let allFolders: [ChatFolder]
    let memberCount: (String) -> Int
    let onRename: (ChatFolder, String, String) -> Void
    let onDissolve: (ChatFolder) -> Void
    /// Offer to merge `source` into the existing same-named `target`.
    let onMergeInto: (_ source: ChatFolder, _ target: ChatFolder) -> Void

    /// The rename was blocked because the typed name is already taken; holds
    /// the (renamed folder, existing folder) pair for the follow-up alert.
    @State private var renameCollision: (source: ChatFolder, target: ChatFolder)?

    /// [T-folder-duplicate-name] An OTHER group already carrying `name`.
    /// Excludes the folder being renamed so re-saving its own name (e.g. a
    /// description-only edit) is never treated as a collision.
    private func duplicate(of name: String, excluding id: String) -> ChatFolder? {
        let key = name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !key.isEmpty else { return nil }
        return allFolders.first {
            $0.id != id
                && $0.name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == key
        }
    }

    func body(content: Content) -> some View {
        content
            .alert(
                "Edit Group",
                isPresented: Binding(
                    get: { folderToRename != nil },
                    set: { if !$0 { folderToRename = nil } }
                )
            ) {
                TextField("Group Name", text: $renameFolderText)
                // The one-sentence auto-grouping context — hidden in the
                // list, surfaced for editing exactly here as requested.
                TextField("Description (optional)", text: $renameFolderDesc)
                Button("Cancel", role: .cancel) { folderToRename = nil }
                Button("Rename") {
                    let name = renameFolderText.trimmingCharacters(in: .whitespacesAndNewlines)
                    if let folder = folderToRename, !name.isEmpty {
                        // [T-folder-duplicate-name] Renaming onto an existing
                        // name would leave two groups the picker cannot tell
                        // apart. Stop and offer the merge instead of writing.
                        if let clash = duplicate(of: name, excluding: folder.id) {
                            renameCollision = (source: folder, target: clash)
                        } else {
                            onRename(folder, name, renameFolderDesc)
                        }
                    }
                    folderToRename = nil
                }
            }
            // [T-folder-duplicate-name] Follow-up for a blocked rename. A plain
            // `.alert` cannot host a picker, so the choice is spelled out: go
            // back and pick another name, or move this group's chats into the
            // existing one (which is what "use the existing group" means when
            // the group already has members).
            .alert(
                "Group Already Exists",
                isPresented: Binding(
                    get: { renameCollision != nil },
                    set: { if !$0 { renameCollision = nil } }
                ),
                presenting: renameCollision
            ) { pair in
                Button("Change Name") {
                    // Reopen the rename dialog with the text still in place so
                    // the user edits rather than retypes.
                    folderToRename = pair.source
                    renameCollision = nil
                }
                Button("Move Chats There") {
                    onMergeInto(pair.source, pair.target)
                    renameCollision = nil
                }
                Button("Cancel", role: .cancel) { renameCollision = nil }
            } message: { pair in
                Text("A group named “\(pair.target.name)” already exists. Choose a different name, or move this group's chats into it.")
            }
            .alert(
                "Dissolve Group?",
                isPresented: Binding(
                    get: { folderToDissolve != nil },
                    set: { if !$0 { folderToDissolve = nil } }
                ),
                presenting: folderToDissolve
            ) { folder in
                Button("Cancel", role: .cancel) { folderToDissolve = nil }
                Button("Dissolve") {
                    onDissolve(folder)
                    folderToDissolve = nil
                }
            } message: { folder in
                // Spell out that no session is deleted — this action sits one
                // menu away from the one that deletes everything, and the
                // wording is what keeps them apart.
                Text("\(memberCount(folder.id)) sessions will move back to the main list. No session will be deleted.")
            }
    }
}

/// Phase-1 configuration editor, newly implemented here to reuse the existing
/// compiled ContentView source (no project-file churn). Skills are enumerated
/// from SkillStore; SoulStore supplies the same body limit as global SOUL.
/// This saves LOCAL configuration only, not runtime isolation or prompt changes.
@MainActor
private struct ChatFolderSettingsSheet: View {
    let folder: ChatFolder
    let onSaved: () -> Void
    @Environment(\.dismiss) private var dismiss
    @ObservedObject private var skills = SkillStore.shared
    @ObservedObject private var personaStore = PersonaStore.shared
    @State private var original: ChatFolderConfiguration?
    @State private var draft = ChatFolderConfiguration.default
    @State private var isLoading = true
    @State private var isSaving = false
    @State private var failure: String?

    var body: some View {
        NavigationView {
            Form {
                Section {
                    Text(folder.name).font(.headline)
                    Text("候选功能，需独立测试。本页仅在本机保存分组配置；技能、灵魂提示词及记忆策略的实际生效由聊天运行时负责。启用记忆选项不等于安全沙箱或隔离保证。")
                        .font(.footnote).foregroundColor(.secondary)
                }
                if isLoading {
                    ProgressView()
                } else if original != nil {
                    skillSection.disabled(isSaving)
                    personaSection.disabled(isSaving)
                    soulSection.disabled(isSaving)
                    policySection.disabled(isSaving)
                }
                if let failure {
                    Section {
                        Text(failure).foregroundColor(.red)
                        Button("重新载入（丢弃本页草稿）") { Task { await load() } }
                            .disabled(isSaving)
                    }
                }
            }
            .navigationTitle("分组配置")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }.disabled(isSaving)
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(isSaving ? "保存中…" : "保存配置") { Task { await save() } }
                        .disabled(!canSave)
                }
            }
        }
        .navigationViewStyle(.stack)
        .interactiveDismissDisabled(isSaving)
        .task { await load() }
    }

    private var canSave: Bool {
        guard let original, !isLoading, !isSaving else { return false }
        return draft != original && !SoulStore.isOverLimit(draft.soulPrompt ?? "").isOverLimit
    }

    private var skillSection: some View {
        Section {
            if skills.skills.isEmpty {
                Text("尚未安装技能，请先在全局技能管理中添加。")
                    .foregroundColor(.secondary)
            }
            ForEach(skills.skills) { skill in
                Picker(selection: skillSelection(skill.id)) {
                    Text(skill.isEnabled ? "继承全局（启用）" : "继承全局（禁用）").tag(-1)
                    Text("分组启用").tag(1)
                    Text("分组禁用").tag(0)
                } label: {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(skill.name)
                        if !skill.description.isEmpty {
                            Text(skill.description).font(.caption).foregroundColor(.secondary).lineLimit(2)
                        }
                    }
                }
            }
            Button("所有技能恢复继承全局") { draft.skillDefaults.removeAll() }
                .disabled(draft.skillDefaults.isEmpty)
        } header: {
            Text("分组技能默认")
        } footer: {
            Text("未设置的技能继承全局；显式禁用不等于继承。运行时优先级约定：会话覆盖 > 分组默认 > 全局默认。暂未安装的技能配置会保留；本页不修改全局或会话开关。")
        }
    }

    private func skillSelection(_ id: String) -> Binding<Int> {
        Binding(
            get: { draft.skillDefaults[id].map { $0 ? 1 : 0 } ?? -1 },
            set: { value in
                if value == -1 { draft.skillDefaults.removeValue(forKey: id) }
                else { draft.skillDefaults[id] = value == 1 }
            }
        )
    }

    private var soulSection: some View {
        Section {
            Picker("灵魂模式", selection: Binding(
                get: { draft.soulMode ?? (draft.soulPrompt == nil ? "inherit" : "replace") },
                set: { draft.soulMode = $0 }
            )) {
                Text("继承全局").tag("inherit")
                Text("替换人格正文").tag("replace")
                Text("附加到全局正文").tag("append")
                Text("清空人格正文").tag("clear")
            }
            TextEditor(text: Binding(
                get: { draft.soulPrompt ?? "" },
                set: { draft.soulPrompt = $0 }
            ))
            .frame(minHeight: 140)
            .accessibilityLabel("分组灵魂提示词")
            Text("\(SoulStore.tokenCount(draft.soulPrompt ?? "")) / \(SoulStore.bodyTokenLimit)")
                .font(.caption)
                .foregroundColor(SoulStore.isOverLimit(draft.soulPrompt ?? "").isOverLimit ? .red : .secondary)
            Button("清空并继承全局灵魂") { draft.soulPrompt = nil; draft.soulMode = "inherit" }
                .disabled(draft.soulPrompt == nil)
        } header: {
            Text("分组灵魂提示词")
        } footer: {
            Text("留空继承全局 SOUL；非空配置用于替换人格正文，不改全局名称、图标或 SOUL.md。长度校验复用 SoulStore；实际提示词组装需单独验证。")
        }
    }

    private var personaSection: some View {
        Section {
            Picker("分组人格", selection: Binding(
                get: { draft.personaId ?? "__inherit__" },
                set: { value in
                    switch value {
                    case "__inherit__": draft.personaId = nil
                    case "__blank__": draft.personaId = ""
                    default: draft.personaId = value
                    }
                }
            )) {
                Text("跟随全局").tag("__inherit__")
                Text("无（空白）").tag("__blank__")
                ForEach(personaStore.personas) { persona in
                    Text(persona.name).tag(persona.id)
                }
            }
        } header: {
            Text("分组人格")
        } footer: {
            Text("只影响这个分组里没有单独选人格的会话；选“无（空白）”就不继承任何人格。分组记忆是下面的独立开关。")
        }
    }

    private var policySection: some View {
        Section {
            Picker("记忆策略（候选）", selection: $draft.memoryPolicy) {
                Text("沿用全局记忆").tag(ChatFolderMemoryPolicy.global)
                Text("分组独立记忆").tag(ChatFolderMemoryPolicy.folder)
            }
            Toggle("读取全局记忆（只读）", isOn: $draft.readsGlobalMemory)
                .disabled(draft.memoryPolicy != .folder)
        } header: {
            Text("记忆策略配置")
        } footer: {
            Text("默认沿用全局；独立记忆的全局只读开关默认关闭，仅对独立模式有意义。保存配置本身不创建、迁移、复制或删除记忆；运行时应将新增记忆仅写本组，全局读取不授予全局写入。目录、工具、提示词及 shell 作用域尚需完整测试；此功能不是安全沙箱。")
        }
    }

    private func load() async {
        isLoading = true
        failure = nil
        original = nil
        do {
            let value = try await ChatStore.shared.getFolderConfiguration(folder.id)
            draft = value
            original = value
            skills.reload()
        } catch {
            failure = error.localizedDescription
        }
        isLoading = false
    }

    private func save() async {
        guard let original, !isSaving else { return }
        isSaving = true
        failure = nil
        do {
            _ = try await ChatStore.shared.saveFolderConfiguration(folder.id, configuration: draft, expected: original)
            NotificationCenter.default.post(name: .personaDidChange, object: nil)
            onSaved()
            dismiss()
        } catch {
            failure = error.localizedDescription
        }
        isSaving = false
    }
}

/// A pending "move sessions to folder" interaction, presented as a sheet.
private struct FolderPickerRequest: Identifiable {
    let id = UUID()
    let sessionIds: Set<String>
    let fromMultiSelect: Bool
    let anyFiled: Bool
}

/// Shared folder picker: existing folders, inline "new folder" creation, and
/// (when a target is already filed) "remove from folder". One sheet serves the
/// multi-select toolbar, the row context menu, and later entry points, so the
/// flows can't drift apart.
private struct FolderPickerSheet: View {
    enum Choice {
        case existing(String)                    // folder id
        case create(name: String, desc: String?) // new group name + optional description
        case removeFromFolder
    }

    /// One pickable folder with the display aggregates the row needs — the
    /// same composed icon and "N chats · context" subtitle the home group
    /// card shows, so the picker and the list describe a group identically.
    /// Computed by the presenter (which owns sessions), not here.
    struct FolderItem: Identifiable {
        let folder: ChatFolder
        let glyphs: [FolderGlyph]   // top-3 distinct member category glyphs
        let count: Int
        let subtitle: String?       // desc if set, else newest member title
        var id: String { folder.id }
    }

    let items: [FolderItem]
    let sessionIds: [String]
    let anyFiled: Bool
    let onChoose: (Choice) -> Void

    @State private var newFolderName = ""
    @State private var newFolderDesc = ""
    @FocusState private var nameFieldFocused: Bool
    @Environment(\.dismiss) private var dismiss
    @State private var suggesting = false
    @State private var suggestedMerge: (folderId: String, folderName: String)?
    @State private var suggestFailed = false

    private var sessionCount: Int { sessionIds.count }

    var body: some View {
        NavigationStack {
            List {
                Section {
                    HStack {
                        Image(systemName: "folder.badge.plus")
                            .foregroundStyle(Color.accentColor)
                        TextField("New Group Name", text: $newFolderName)
                            .focused($nameFieldFocused)
                            .submitLabel(.next)
                    }
                    // One-sentence auto-grouping context (≤100 chars). Typed
                    // here or prefilled by AI Suggest; never shown in the
                    // list, editable later from Rename Group.
                    TextField("Description (optional, guides auto-grouping)", text: $newFolderDesc)
                        .lineLimit(2)
                        .font(.subheadline)
                        .onChange(of: newFolderDesc) { v in
                            if v.count > 100 { newFolderDesc = String(v.prefix(100)) }
                        }
                    // ✨ AI suggest — nothing auto-applies. A merge suggestion
                    // renders as its own confirm row below; a create
                    // suggestion prefills the name field and waits for the
                    // user's Create tap. Failure degrades silently to the
                    // manual flow (the sheet is already the manual flow).
                    // Bottom row of the create area: AI Suggest leading,
                    // Create trailing. Two independent tap targets in one
                    // List row need .borderless — a plain Button row would
                    // swallow the whole-row tap.
                    HStack {
                        Button {
                            runSuggest()
                        } label: {
                            HStack {
                                if suggesting {
                                    ProgressView().controlSize(.small)
                                } else {
                                    Image(systemName: "sparkles")
                                        .foregroundStyle(Color.accentColor)
                                }
                                Text(suggestFailed ? "AI Suggest (failed — try again)" : "AI Suggest")
                            }
                        }
                        .buttonStyle(.borderless)
                        .disabled(suggesting)
                        Spacer()
                        Button("Create", action: createIfNamed)
                            .buttonStyle(.borderless)
                            .disabled(trimmedName.isEmpty || duplicateFolder != nil)
                    }
                    // [T-folder-duplicate-name] Name already taken. Says so, and
                    // offers the one-tap way out — filing into the existing group
                    // is almost always what was meant. Create is disabled above,
                    // so this is a real choice rather than a warning to ignore.
                    if let dup = duplicateFolder {
                        Button {
                            onChoose(.existing(dup.id))
                        } label: {
                            Label {
                                VStack(alignment: .leading, spacing: 2) {
                                    // Folder name is user data — interpolated, not a key.
                                    Text("“\(dup.name)” already exists")
                                        .font(.subheadline)
                                    Text("Rename to something else, or tap to use it")
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                }
                            } icon: {
                                Image(systemName: "exclamationmark.triangle.fill")
                                    .foregroundStyle(.orange)
                            }
                        }
                    }
                    if let merge = suggestedMerge {
                        Button {
                            onChoose(.existing(merge.folderId))
                        } label: {
                            Label {
                                // Folder name is user data — interpolated, not a key.
                                Text("Move into “\(merge.folderName)”?")
                            } icon: {
                                Image(systemName: "sparkles")
                                    .foregroundStyle(Color.accentColor)
                            }
                        }
                    }
                }

                // Rendered when there is anything to put in it: existing groups to
                // pick from, or a membership the "No Group" row can clear. Both
                // empty (no folders and the target is unfiled) means no section at
                // all, rather than a bare "Groups" header over nothing.
                if !items.isEmpty || anyFiled {
                    Section("Groups") {
                    // "No Group" — the explicit way to end up ungrouped.
                    //
                    // FIRST row of the Groups section, not a trailing section, for
                    // two reasons. (1) Reachability: measured on an iPhone 11, a
                    // trailing section put this row at y≈940 while the .medium
                    // detent ends at 896 — the accessibility tree reported
                    // `hittable: false`, i.e. the option existed but could not be
                    // tapped without first scrolling or expanding the sheet.
                    // (2) Semantics: it is a peer choice among "where does this
                    // chat live", so it belongs with the destinations rather than
                    // formatted like a destructive afterthought.
                    //
                    // Gated on `anyFiled`: for an already-ungrouped session it
                    // would be a no-op row, which reads as a broken control.
                    if anyFiled {
                        Button {
                            onChoose(.removeFromFolder)
                        } label: {
                            HStack(spacing: 8) {
                                // Sized to match FolderComposedIcon below so the
                                // row's text baseline lines up with the group rows.
                                ZStack {
                                    Circle()
                                        .fill(Color(UIColor.tertiarySystemFill))
                                        .frame(width: 40, height: 40)
                                    Image(systemName: "folder.badge.minus")
                                        .foregroundStyle(.secondary)
                                }
                                VStack(alignment: .leading, spacing: 2) {
                                    Text("No Group")
                                        .foregroundStyle(Color(UIColor.label))
                                        .lineLimit(1)
                                    Text("Remove from its current group")
                                        .font(.system(size: 13))
                                        .foregroundStyle(Color(UIColor.secondaryLabel))
                                        .lineLimit(1)
                                }
                                Spacer()
                            }
                        }
                        // VoiceOver reads label + hint as ONE action; without this
                        // the two stacked Texts are announced as unrelated elements.
                        .accessibilityElement(children: .combine)
                        .accessibilityLabel(Text("No Group"))
                        .accessibilityHint(Text("Remove from its current group"))
                    }
                    ForEach(items) { item in
                            Button {
                                onChoose(.existing(item.folder.id))
                            } label: {
                                // Mirrors the home group card's identity row:
                                // same composed circle icon, same
                                // "N chats · context" subtitle (and thus the
                                // same localization keys).
                                HStack(spacing: 8) {
                                    FolderPhotoIcon(folderId: item.folder.id, glyphs: item.glyphs, diameter: 40)
                                    VStack(alignment: .leading, spacing: 2) {
                                        // Folder names are user data — verbatim.
                                        Text(item.folder.name)
                                            .foregroundStyle(Color(UIColor.label))
                                            .lineLimit(1)
                                        Group {
                                            if let sub = item.subtitle {
                                                Text("\(item.count) chats · \(sub)")
                                            } else if item.count > 0 {
                                                Text("\(item.count) chats")
                                            } else {
                                                Text("Empty group")
                                            }
                                        }
                                        .font(.system(size: 13))
                                        .foregroundStyle(Color(UIColor.secondaryLabel))
                                        .lineLimit(1)
                                    }
                                    Spacer()
                                }
                            }
                        }
                    }
                }
            }
            // Explicitly typed: a bare ternary of two literals infers `String`,
            // which would pick the non-localizing navigationTitle overload and
            // ship the English source text to every locale. As
            // `LocalizedStringKey` both branches keep their `%lld` interpolation
            // and resolve through Localizable.xcstrings.
            .navigationTitle(anyFiled
                             ? LocalizedStringKey("Change Group for \(sessionCount)")
                             : LocalizedStringKey("Move \(sessionCount) to Group"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Cancel") { dismiss() }
                }
            }
        }
    }

    private var trimmedName: String {
        newFolderName.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// [T-folder-duplicate-name] The existing group whose name matches what the
    /// user is typing, if any.
    ///
    /// Case- and whitespace-insensitive because "Work" / "work " are the same
    /// group to a person, and silently creating a second one is how a list ends
    /// up with two identically-labelled folders that are impossible to tell
    /// apart in the picker.
    private var duplicateFolder: ChatFolder? {
        let key = trimmedName.lowercased()
        guard !key.isEmpty else { return nil }
        return items.first { $0.folder.name.trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased() == key }?.folder
    }

    private func createIfNamed() {
        guard !trimmedName.isEmpty else { return }
        // Never silently create a second group with an existing name — the
        // inline notice below offers the existing one instead.
        guard duplicateFolder == nil else { return }
        let d = newFolderDesc.trimmingCharacters(in: .whitespacesAndNewlines)
        onChoose(.create(name: trimmedName, desc: d.isEmpty ? nil : d))
    }

    private func runSuggest() {
        suggesting = true
        suggestFailed = false
        suggestedMerge = nil
        let ids = sessionIds
        Task { @MainActor in
            defer { suggesting = false }
            do {
                switch try await AIChatViewModel.suggestFolder(forSessionIds: ids) {
                case .merge(let folderId, let folderName):
                    suggestedMerge = (folderId, folderName)
                case .create(let name, let desc):
                    newFolderName = name
                    if let desc { newFolderDesc = desc }
                    nameFieldFocused = true
                }
            } catch {
                // [T-ios-folder-suggest-retry] This catch used to swallow the
                // error entirely — the user saw "failed — try again" and the
                // log had nothing. Keep the UI flag, but record why.
                AppLogger(category: "AIChatVM").error("[FolderSuggest] UI caught error=\(error)")
                suggestFailed = true
            }
        }
    }
}

/// [T-sidebar-icon-menu] The target is a value captured when the user opens
/// the picker. A folder is NEVER converted to (or represented by) a session.
private enum SidebarIconTarget: Hashable {
    case session(String)
    case folder(String)

    // Per-target tickets: an old asynchronous load must not overwrite a newer
    // pick or a restore-default action, including across the ChatStore await.
    @MainActor private static var requests: [SidebarIconTarget: UUID] = [:]

    @MainActor
    func beginRequest() -> UUID {
        let ticket = UUID()
        Self.requests[self] = ticket
        return ticket
    }

    @MainActor
    func restoreDefault() {
        _ = beginRequest()
        switch self {
        case .session(let id): SessionIconStore.shared.setIcon(nil, for: id)
        case .folder(let id): FolderIconStore.shared.setIcon(nil, for: id)
        }
    }

    /// The picker can finish after the row was deleted. Do not retain an
    /// orphan photo, and never create a chat/folder just to save an icon.
    @MainActor
    func save(_ dataURI: String, request: UUID) async {
        guard Self.requests[self] == request else { return }
        switch self {
        case .session(let id):
            guard await ChatStore.shared.getSession(id) != nil else { return }
            guard Self.requests[self] == request else { return }
            SessionIconStore.shared.setIcon(dataURI, for: id)
        case .folder(let id):
            guard await ChatStore.shared.getFolder(id) != nil else { return }
            guard Self.requests[self] == request else { return }
            FolderIconStore.shared.setIcon(dataURI, for: id)
        }
    }
}

private enum SessionMenuAction {
    case changeIcon(SidebarIconTarget)
    case restoreIcon(SidebarIconTarget)
    /// [T-sidebar-session-collapse] Tuck this session into (or pull it out of)
    /// its group's strip. A UI-state action, never a data mutation.
    case toggleSessionCollapse(String)
    case markRead(String)
    case markUnread(String)
    case togglePin(String)
    case exportJSON(String)
    case exportText(String)
    case editTitle(String)
    case regenerateTitle(String)
    case lockSession(String)
    case unlockSession(String)
    case duplicate(String)
    case forceSync(String)
    case forcePull(String)
    case select(String)
    case moveToFolder(String)
    case removeAutoFiling(String, String)
    case delete(String)
}

#if DEBUG
// TEMPORARY: SessionRow height probe to confirm List cell-height estimation
// jitter. Logs each distinct measured row height once (deduped) so we know
// the true height distribution before pinning a fixed .frame. Remove after.
private struct RowHeightKey: PreferenceKey {
    static var defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) { value = nextValue() }
}
private let rowHeightLog = AppLogger(category: "RowHeight")
#endif

// [T-macos27-liquid-glass-navbar] NOTE: everything from here to the matching
// `#if DEBUG` below is SHIPPING code and must stay OUTSIDE that block. It was
// originally added inside the temporary SessionRow height probe's `#if DEBUG`,
// which compiled `MacOS27GlassWorkaround` and `MacOS27OpaqueNavigationBar` out
// of Release while their two call sites (ContentView.swift and
// AIChatView.swift) stayed unconditional -- Debug built fine and only the
// Release archive failed with "cannot find 'MacOS27OpaqueNavigationBar' in
// scope". Do not merge these blocks back together.
/// [T-macos27-liquid-glass-navbar] Two regressions in the iOS 26-style
/// navigation bar on macOS 27 (iOS app on Mac).
///
/// An iOS 26+ navigation bar draws no background of its own; the backdrop comes
/// from the top scroll edge effect of the scroll view beneath it (liquid glass
/// sampled by a CABackdropLayer). On macOS 27 that chain breaks in two places.
/// macOS 26 and every iOS version are fine (verified under LLDB, view trees
/// compared line by line):
///
/// 1. Sidebar (`.plain` List with sticky date headers): the edge effect's
///    height runs away — it measures 416x883 while the list sits at the top
///    (contentOffset=-74), where 75 is correct. Scrolling up re-pins a header
///    and triggers it, and it never recovers, so a broad band of rows at the
///    top of the sidebar renders blurred. Controls: the detail column (no
///    sections) is a steady 997x75; switching to `.listStyle(.sidebar)` (which
///    does not pin headers on Mac) returns it to 416x75.
///    `.scrollEdgeEffectHidden(top)` removes the blur — but then the bar has no
///    backdrop at all.
/// 2. Detail column: the effect is sized correctly (75), yet while the window
///    is in the FOREGROUND the glass does not render at all — the bar is fully
///    transparent and body text shows through the title. It looks right once
///    the window loses focus. The foreground and background view trees are
///    identical line by line (hidden, alpha, z-order included); the difference
///    is one layer down, in the compositor — backdrop sampling fails in an
///    active window.
///
/// Conclusion: on this system the bar's backdrop cannot rely on the edge effect
/// / backdrop path. The workaround is to switch the top edge effect off and give
/// the bar an explicit background. The List style is untouched, so the sticky
/// date headers stay.
///
/// Already ruled out, do not retry: `.scrollEdgeEffectStyle(.hard)` (the style
/// applies but the height is unchanged, and it does not cover sticky headers —
/// same report in Apple forums thread/795159); an opaque `.background` plus
/// sampled); mutating the effect view's hidden/alpha/frame at runtime (the
/// system rebuilds and restores it on every layout, so the experiment shows
/// nothing).
///
/// Once Apple fixes this: delete this enum, `MacOS27OpaqueNavigationBar` and the
/// two `.modifier(...)` call sites.
enum MacOS27GlassWorkaround {
    /// Scope: running on a Mac, on system 27.
    ///
    /// This app runs on the Mac as "Designed for iPad" (the iOS binary run
    /// as-is, `Wrapper/Minis.app`, `LSRequiresIPhoneOS=true`) — it is NOT a Mac
    /// Catalyst build, so `#if targetEnvironment(macCatalyst)` is always false
    /// here and gating on it compiles the whole workaround out as dead code
    /// (already tried once). The only reliable test is the runtime
    /// `isiOSAppOnMac`; the Catalyst branch is kept as well so this still holds
    /// if the build form ever changes.
    ///
    /// System version: for iOS-on-Mac, `UIDevice.systemVersion` reports the HOST
    /// macOS major version (measured: 27.0), so `#available(iOS 27.0, *)`
    /// excludes macOS 26 exactly as intended.
    static let isActive: Bool = {
        guard #available(iOS 27.0, *) else { return false }
        #if targetEnvironment(macCatalyst)
        return true
        #else
        return ProcessInfo.processInfo.isiOSAppOnMac
        #endif
    }()
}

/// See MacOS27GlassWorkaround. The choice of `background` matters:
/// - The detail column MUST use an opaque colour (`ChatColors.background`) —
///   its backdrop does not render in an active window, so any Material would
///   fail the same way.
/// - The sidebar uses `Material.bar`: the sidebar column's backdrop DOES render
///   in the foreground (the runaway blur is itself the proof), and the material
///   blends with the Mac sidebar's system grey without leaving a colour seam.
struct MacOS27OpaqueNavigationBar<S: ShapeStyle>: ViewModifier {
    let background: S

    func body(content: Content) -> some View {
        if #available(iOS 26.0, *), MacOS27GlassWorkaround.isActive {
            content
                .scrollEdgeEffectHidden(true, for: .top)
        } else {
            content
        }
    }
}

#if DEBUG
// Availability-gated scroll-phase probe (onScrollPhaseChange is iOS 18+).
// Its only call site is DEBUG-gated too (see `.modifier(ScrollPhaseProbe())`).
private struct ScrollPhaseProbe: ViewModifier {
    func body(content: Content) -> some View {
        if #available(iOS 18.0, *) {
            content.onScrollPhaseChange { old, new in
                rowHeightLog.info("[SCROLL] \(old) -> \(new)")
            }
        } else {
            content
        }
    }
}

private let rowHeightSeenLock = NSLock()
nonisolated(unsafe) private var rowHeightSeen = Set<Int>()
private func probeRowHeight(_ h: CGFloat, _ tag: String) {
    // Ignore the pre-layout zero/garbage pass — only real measured heights.
    guard h > 1, h.isFinite else { return }
    let key = Int((h * 2).rounded())  // 0.5pt buckets
    rowHeightSeenLock.lock()
    let isNew = rowHeightSeen.insert(key).inserted
    rowHeightSeenLock.unlock()
    if isNew {
        rowHeightLog.info("[ROWH] \(tag) height=\(String(format: "%.1f", h))pt")
    }
}
#endif

/// Sheets triggered from the toolbar menu, consolidated into a single `.sheet(item:)`.
enum ToolSheet: String, Identifiable {
    case settings
    case rootfsManagement
    case browser
    case browserManagement
    case syncMigrationDetail
    var id: String { rawValue }
}

struct ContentView: View {
    /// Prefix for draft session IDs. Each new chat gets a unique suffix
    /// so SwiftUI's `.id()` correctly destroys old views and creates new ones.
    private static let newSessionPrefix = "__new__"

    /// Whether a session ID represents an unsaved draft session.
    private static func isNewSessionId(_ id: String?) -> Bool {
        id?.hasPrefix(newSessionPrefix) == true
    }

    /// Generate a unique draft session ID.
    private static func makeNewSessionId() -> String {
        "\(newSessionPrefix)\(UUID().uuidString)"
    }

    private static let groupSeparator = "__grp__"

    /// Generate a draft session ID that also carries a model group selection.
    private static func makeNewSessionId(groupId: String) -> String {
        "\(newSessionPrefix)\(UUID().uuidString)\(groupSeparator)\(groupId)"
    }

    /// Extract the group ID embedded in a draft session ID, if present.
    private static func extractGroupId(from id: String) -> String? {
        guard let range = id.range(of: groupSeparator) else { return nil }
        let groupId = String(id[range.upperBound...])
        return groupId.isEmpty ? nil : groupId
    }

    @Environment(\.scenePhase) private var scenePhase
    @EnvironmentObject var shareCoordinator: ShareCoordinator
    @ObservedObject private var deepLink = DeepLinkCoordinator.shared
    /// Subscribe to the router so changes to its `@Published` fields are
    /// observed by SwiftUI — without this, `onChange(of: router.newChatTrigger)`
    /// reads a static value and never fires after the view mounts. Quick
    /// Actions that arrive before this view's `.onReceive(.newChatRequested)`
    /// publisher is attached (typical cold-launch race) would otherwise be
    /// dropped.
    @ObservedObject private var quickActionRouter = QuickActionRouter.shared
    // [T-ios-ipad-sidebar-running-indicator-stale] Observe the activity /
    // concurrency trackers AT THE LIST LEVEL too (SessionRow already observes
    // them, but the #584 id-list ForEach reuses an already-materialized cell
    // for the running session and swallows the row's @ObservedObject change
    // when only the running flag flips — id list & resolved ChatSession value
    // are unchanged). Observing here re-evaluates the list body when
    // activeSessions / suspended flips, which regenerates each row's composite
    // diff key (see sessionRowKeys) so the ForEach can't skip re-materializing
    // the row whose running state changed.
    @ObservedObject private var sidebarActivityTracker = SessionActivityTracker.shared
    // Folder-header aggregates (anyUnread / anyPaused) read the badge store
    // during sidebarGroups; observing it here is what re-derives those
    // aggregates when a badge flips. Row-level observation alone would only
    // refresh the rows, not the header pass.
    @ObservedObject private var sidebarBadgeStore = SessionBadgeStore.shared
    @ObservedObject private var recentSection = UnreadSectionModel.shared
    // Snapshot per-session icon revisions into Equatable rows/menu keys. No
    // List identity changes or database refresh is needed after a photo pick.
    @ObservedObject private var sidebarIcons = SessionIconStore.shared
    @StateObject private var sidebarPhotoPicker = SessionIconPhotoPicker()
    @ObservedObject private var sidebarConcurrencyManager = SessionConcurrencyManager.shared
    // [T-sidebar-subagent-running] The registry too: a conversation whose only
    // remaining work is a delegated sub agent is still running, and nothing in
    // the trackers above knows that.
    @ObservedObject private var sidebarJobRegistry = AgentJobRegistry.shared
    /// [T-sidebar-subagent-running] Is this conversation busy, by the same
    /// rule the composer uses (`AIChatView.isBusy`)?
    ///
    /// `SessionActivityTracker` only knows about a session's OWN agent loop.
    /// When a turn delegates to background sub agents the parent's loop ends
    /// while they work, so the row went back to looking idle even though the
    /// composer still showed Stop and results were still on their way. The two
    /// surfaces have to answer this the same way.
    /// [T-ios-listsessions-perf] Every session id currently running work, as
    /// ONE set built per body pass.
    ///
    /// This used to be two calls per row per body pass —
    /// `SessionActivityTracker.isActive(id)` plus
    /// `AgentJobRegistry.hasActiveChildren(parent: id)`, the latter of which
    /// scans the job registry for a matching parent. The CPU Profiler trace
    /// measured 8.4 G cycles in that pair alone (inside 28.6 G of total
    /// `erasedSessionRow` work), because the cost is O(rows x registry) on a
    /// path that re-runs whenever ANY tracked activity ticks.
    ///
    /// Both underlying properties are already materialised sets — the folder
    /// header aggregate in `sidebarGroups` computes exactly this union — so
    /// gathering them once per pass and letting each row do a hash lookup
    /// makes the row side O(1) and the pass O(rows + registry).
    ///
    /// Held as @State rather than recomputed per row: the two ForEach bodies
    /// that build rows would each pay the union again, which is the cost this
    /// removes. `sidebarGroups` already builds the same union for its folder
    /// aggregates and publishes it here (see `noteRunningSessionIds`), so the
    /// set costs nothing extra to maintain.
    @State private var runningSessionIds: Set<String> = []

    /// Publish the running-id set computed by the groups pass. Assigns only on
    /// a real change: Set == is O(n) but the sets are small, and an
    /// unconditional write would invalidate the sidebar on every activity tick
    /// even when nothing started or stopped.
    private func noteRunningSessionIds(_ ids: Set<String>) {
        guard ids != runningSessionIds else { return }
        let changed = ids.symmetricDifference(runningSessionIds)
        DispatchQueue.main.async {
            runningSessionIds = ids
            for id in changed { SessionBadgeStore.shared.recordLocalActivity(for: id) }
        }
    }

    private func sessionIsRunning(_ id: String) -> Bool {
        runningSessionIds.contains(id)
    }

    @State private var sessions: [ChatSession] = []
    @State private var folders: [ChatFolder] = []
    /// Collapsed folder sections. Pure UI view-state: persisted locally, never
    /// synced (like SessionBadgeStore's .unread — cross-device expand state is
    /// noise, not signal).
    @State private var collapsedFolderIds: Set<String> =
        Set(UserDefaults.standard.stringArray(forKey: "collapsedFolderIds") ?? [])
    /// [T-sidebar-session-collapse] Sessions the user individually collapsed
    /// inside their group. Same contract as collapsedFolderIds: local view
    /// state, persisted on this device, never synced.
    @State private var collapsedSessionIds: Set<String> =
        Set(UserDefaults.standard.stringArray(forKey: "collapsedSessionIds") ?? [])
    /// Groups whose collapsed strip is currently open. Deliberately TRANSIENT
    /// (not persisted): peeking is a momentary act, so a relaunch starts with
    /// every group tidy.
    @State private var expandedCollapseStripGroupIds: Set<String> = []
    /// Folder ids whose EXPANDED header card is currently scrolled out above
    /// the list's visible top — drives the floating mini-bar. A Set (not a
    /// single id) because "expanded" is the DEFAULT folder state: before the
    /// accordion ever runs, several folders can be expanded at once, so more
    /// than one header can be offscreen. Display picks one deterministically.
    @State private var offscreenFolderHeaderIds: Set<String> = []
    /// Global Y of the list's visible top edge (under the nav bar), measured
    /// by the mini-bar overlay. The header probe compares its own global
    /// frame against this to decide "scrolled out". Changes on rotation only.
    @State private var folderMiniBarTopY: CGFloat = 0
    /// [T-ios-folder-accordion-scroll-anchor] Last observed global minY of each
    /// folder header row, keyed by folder id. Written by a lightweight probe on
    /// every header (collapsed ones included — the accordion needs the position
    /// of the header ABOUT to expand, which by definition is still collapsed
    /// when the tap lands). Read once per toggle to decide whether a scroll
    /// correction is needed at all; never drives layout, so the per-frame writes
    /// cost nothing but a dictionary store.
    @State private var folderHeaderTopY: [String: CGFloat] = [:]
    /// The list's visible BOTTOM edge in global coords, the lower bound of the
    /// "still on screen" test. Paired with `folderMiniBarTopY` (the top edge).
    @State private var folderListBottomY: CGFloat = 0
    /// Memo for the sidebar grouping — see SidebarGroupsMemo. Keeps the
    /// O(N) partition + per-folder aggregation off every AttributeGraph
    /// flush (activity ticks during streaming re-eval this body at high
    /// frequency, including mid-scroll).
    @State private var sidebarGroupsMemo = SidebarGroupsMemo()
    /// Pending "move to folder" — non-nil presents the picker sheet. Shared by
    /// the multi-select toolbar and the row context menu (single-selection is a
    /// one-element set).
    @State private var folderPickerRequest: FolderPickerRequest?
    /// Set when the picker applied a move that originated from multi-select;
    /// selection mode is exited in the sheet's onDismiss (not in the apply
    /// callback) to avoid the documented animation conflict.
    @State private var folderMoveApplied = false
    // Folder-header context-menu state (rename / dissolve / delete-all / new chat).
    @State private var folderToRename: ChatFolder?
    @State private var folderToConfigure: ChatFolder?
    @State private var renameFolderText = ""
    @State private var renameFolderDesc = ""
    @State private var folderToDissolve: ChatFolder?
    /// When delete-all runs for a folder, the (by then empty) folder row is
    /// dropped after the sessions are gone. Cleared on cancel in onDismiss.
    @State private var pendingDeleteFolderId: String?
    /// "New chat in folder": the folder intent rides with the DRAFT ID, not a
    /// bare flag — a draft is promoted to a real row only on first message, so
    /// folder_id can't be written at draft time, and keying on the draft id
    /// means an abandoned draft never mis-files a later unrelated session.
    @State private var pendingFolderDraft: (draftId: String, folderId: String)?
    /// Folder id currently hovered by a drag (empty string = the "ungroup"
    /// target on a date-bucket header). Drives the drop highlight.
    @State private var dropTargetFolderId: String?
    @StateObject private var dragTickets = SidebarDragTickets()
    @StateObject private var folderInbox = SidebarFileInbox()
    /// [T-ios-session-list-equatable-jank] id → ChatSession lookup backing the
    /// sidebar rows. Held in @State (not a per-body-eval computed `[String:
    /// ChatSession]`) on purpose: a plain `let byId = computedDict` inside the
    /// List builder was captured as an AttributeGraph node input, so EVERY
    /// transaction flush deep-compared the whole dictionary
    /// (Dictionary.== → ChatSession.== × N) — the dominant scroll-deceleration
    /// CPU cost (HangDetector: flushTransactions → AGGraphSetOutputValue →
    /// Dictionary.== → ChatSession.==; Instruments: app-update phase 60–587ms
    /// spikes). @State is diffed by storage-box identity, not by deep value, so
    /// reading it from the row closure costs nothing per frame. Rebuilt only
    /// when a list snapshot is applied (see applySessions).
    @State private var sessionsByIdCache: [String: ChatSession] = [:]
    /// Soul name shown as the sidebar title. Sourced from SOUL.md, falls
    /// back to "Minis". Refreshed whenever SoulStore posts .soulMdChanged.
    @State private var soulName: String = SoulStore.cachedMetadata.name.isEmpty
        ? "Minis" : SoulStore.cachedMetadata.name
    /// Subtitle state shown under the "Minis" sidebar title. nil hides the
    /// row; otherwise it renders as small capsules per type or a single
    /// status string. Refreshed by a 5s timer.
    @State private var migrationSubtitle: SyncSubtitleState?

    enum SyncSubtitleState: Equatable {
        case paused
        case migrating(percent: Int, byType: [(label: String, count: Int)])
        case syncing(byType: [(label: String, count: Int)])
        case upToDate
        /// Engine is not running yet (boot delay / transport still
        /// connecting / coming back from background). Title shows a
        /// neutral 'waiting' icon — not an error.
        case waiting

        static func == (a: SyncSubtitleState, b: SyncSubtitleState) -> Bool {
            switch (a, b) {
            case (.paused, .paused): return true
            case (.upToDate, .upToDate): return true
            case (.waiting, .waiting): return true
            case (.migrating(let p1, let t1), .migrating(let p2, let t2)):
                return p1 == p2 && t1.map { $0.label + "\($0.count)" } == t2.map { $0.label + "\($0.count)" }
            case (.syncing(let t1), .syncing(let t2)):
                return t1.map { $0.label + "\($0.count)" } == t2.map { $0.label + "\($0.count)" }
            default: return false
            }
        }
    }
    // [T-ios-migration-timer-sessionlist-uaf-crash] The migration-subtitle
    // refresh cadence used to be a process-lived `Timer.publish(every:5).autoconnect()`
    // subscribed via `.onReceive` on the sidebar Group (see sessionList). A
    // process-lived Combine publisher whose sink attribute AttributeGraph rebuilds
    // on every body transaction is a use-after-free hazard: a 5s tick delivered into
    // the sink while the graph tears down/rebuilds that attribute releases a dangling
    // sink closure (crash below). Replaced with a `.task`-driven async loop whose
    // lifetime SwiftUI owns and cancels deterministically — no graph-bound publisher.
    // See migrationSubtitleRefreshInterval / migrationSubtitleLoop.
    @State private var remoteDeviceSessions: [(device: SyncDevice, sessions: [ChatSession])] = []
    // showSettings consolidated into activeToolSheet (.settings)
    @State private var showTerminal = false
    @State private var showAlarmList = false
    @State private var hasAlarms = false
    @State private var activeToolSheet: ToolSheet?
    #if DEBUG
    // [debug] Keep the screen awake (disable the idle/auto-lock timer) while the
    // app is in the foreground. Memory-only on purpose — NOT persisted, so it
    // resets to off on every app launch. iOS automatically clears
    // `isIdleTimerDisabled` when the app leaves the foreground, so this is
    // re-applied on scenePhase == .active below; "foreground only" falls out for
    // free. Toggled from the DEBUG-only menu item in the sidebar more-menu.
    @State private var keepScreenAwake = false
    #endif
    @StateObject private var browserPool = BrowserTabPool()
    @State private var selectedSessionId: String?
    /// Shadow of the previously-selected session id, used to identify the
    /// outgoing vm in `onChange(selectedSessionId)` so we can suspend it
    /// for the AttributeGraph race window. SwiftUI's iOS 16 onChange API
    /// only delivers `newValue`; we maintain the previous value ourselves.
    @State private var previousSelectedSessionId: String?
    /// [T-ios-session-coldload-listsessions-block] Coalesces the delayed
    /// outgoing-session preview refresh so rapid session switching schedules
    /// one trailing listSessions() (after the incoming load settles) instead
    /// of stacking full scans onto the serialized ChatStore actor.
    @State private var outgoingPreviewRefreshWork: DispatchWorkItem?
    @State private var outgoingRefreshDeferredForSearch = false
    @State private var searchRefocusOnReturn: Bool?
    // [T-ios-listsessions-refresh-coalesce] Serialize session-list refreshes so
    // the ~12 refresh call sites never run listSessions() concurrently. A second
    // request that lands while one is in flight sets `pending` and is served by a
    // single trailing run — instead of each site spawning its own Task and
    // assigning its own array snapshot (the memgraph showed 3 live [ChatSession]
    // arrays from concurrent refreshes). Combined with the ChatStore-side cache
    // (T-ios-listsessions-cache), a clean refresh now returns the same cached
    // array, so this mainly prevents redundant Task churn.
    @State private var sessionRefreshInFlight = false
    @State private var sessionRefreshPending = false
    /// [T-ios-listsessions-perf] When the last refresh FINISHED. The cooldown
    /// is measured from completion, not from the notification that triggered
    /// it — see `SessionRefreshScheduler`.
    @State private var lastRefreshFinishedAt: Date?
    /// When the one outstanding cooldown run is due, or nil if none is
    /// pending; overlapping notifications coalesce onto it rather than
    /// stacking. A `Date` driving `.task(id:)` rather than a stored
    /// `DispatchWorkItem`: a work item held in @State keeps a heap closure
    /// that captures this whole view struct, which is the exact pattern
    /// behind the objectdestroy.NNTm use-after-free cluster (a stale
    /// ContentView copy destroyed during graph teardown — see
    /// [T-ios-crash-contextmenu-uaf]). `.task` is owned by the view graph
    /// and cancelled with it.
    @State private var sessionRefreshCooldownDeadline: Date?
    /// Whether the initial session load has completed (prevents showing the list before we decide to auto-navigate).
    @State private var didInitialLoad = false
    /// Controls sidebar visibility on iPad (automatic handles iPhone collapse).
    @State private var columnVisibility: NavigationSplitViewVisibility = .automatic

    /// Launch screen preference: 0=Auto, 1=Last Session, 2=New Chat.
    @AppStorage("launchScreen") private var launchScreen: Int = 0
    /// FAB position preference: false = right (default), true = left.
    @AppStorage("fabOnLeft") private var fabOnLeft = false
    /// Mirror of `SyncV2Bootstrap.isEnabled` so SwiftUI re-evaluates
    /// the iCloud-gated menu entries (per-session Force Sync / Force
    /// Pull and the multi-select Force Sync) the moment the user
    /// flips the toggle in Settings — without this, calling the
    /// static getter inline would only re-read on the next unrelated
    /// state change. `SyncV2Bootstrap.setEnabled` writes the same key.
    @AppStorage("cloudSync.v2.enabled") private var iCloudSyncEnabled: Bool = false
    /// Current drag offset of the FAB (reset to 0 on drop).
    @State private var fabDragOffset: CGFloat = 0

    // Multi-select
    @State private var isSelecting = false
    @State private var selectedIds: Set<String> = []
    /// Transient banner shown after a Force Sync action runs against
    /// a selection. Cleared after a few seconds via DispatchQueue.
    @State private var forceSyncToast: String? = nil
    @State private var forceSyncInFlight = false
    @State private var scrollToId: String?
    @State private var showDeleteConfirm = false
    @State private var isComputingDelete = false
    @State private var showExportPreview = false
    @State private var isExporting = false
    @State private var exportFileURL: URL?
    /// [T-export-preview-blank] The UNZIPPED payload backing `exportFileURL`, used
    /// only to render the preview. `exportFileURL` is the artifact the user shares
    /// or saves (a .zip), and zip bytes cannot be decoded as text — previewing it
    /// produced a blank page. Nil when there is nothing text-previewable.
    @State private var exportPreviewURL: URL?
    @State private var exportProgress: (done: Int, total: Int)? = nil
    @State private var exportSummary: ExportSummary? = nil
    @State private var deleteInfo: DeleteInfo?

    // Single delete
    @State private var sessionToDelete: ChatSession?
    @State private var singleDeleteInfo: DeleteInfo?

    // Title regeneration
    @State private var regeneratingTitleSessionId: String?

    // Edit session
    @State private var sessionToEdit: ChatSession?

    // [T-ios-crash-contextmenu-uaf] Stable action relay for session context menus.
    @State private var menuActions = SessionMenuActionChannel()

    // [T-ios-crash-objectdestroy-fab-uaf] Same, for the draggable FABs.
    @State private var fabActions = FABActionChannel()

    // Search
    @State private var showSearchBar = false
    @ObservedObject private var searchLocks = SessionLockStore.shared
    private var isSearching: Bool { showSearchBar && !searchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
    @State private var searchCollapsedFolderIds: Set<String> = []
    @State private var searchFolderPages: [String: Int] = [:]
    @State private var folderPages: [String: Int] = [:]
    private var searchMatchedFolderIds: Set<String> {
        guard isSearching, !searchLocks.appIsLocked, !searchLocks.showPrivacyScreen else { return [] }
        let terms = SearchKeywords.terms(searchText)
        return Set(folders.compactMap { SearchKeywords.firstHit(in: $0.name, terms: terms) != nil ? $0.id : nil })
    }
    @State private var searchText = ""
    /// Session IDs that matched the current search query (nil = no active filter).
    @State private var searchMatchedIds: Set<String>?
    /// Per-session matched-content snippet for sessions whose match was on
    /// message body rather than title — surfaced in the row's subtitle slot
    /// in place of the generic `lastMessage` preview. Empty when no active
    /// search or for title-only matches. Mirrors Android
    /// `SessionListViewModel.searchSnippets` (commit 545d585).
    /// T-search-highlight 8edb74f2.
    @State private var searchMatchSnippets: [String: String] = [:]
    @State private var searchTask: Task<Void, Never>?

    /// Width threshold below which the layout collapses to single-column (iPhone-style).
    private let compactThreshold: CGFloat = 700
    /// Whether the device is an iPad (iPhones always use stack layout regardless of width).
    private let isIPad = UIDevice.current.userInterfaceIdiom == .pad
    /// Whether the current window is wide enough for two-column layout.
    @State private var isWideLayout = false
    /// Navigation path for stack (compact) layout.
    @State private var navigationPath = NavigationPath()
    @StateObject private var sessionNavigation = SessionNavigationDriver()
    /// [T-ios15-stack-resync] Which session chat is ACTUALLY mounted in the
    /// stack, as reported by the destination view itself.
    ///
    /// `navigationPath` and `currentStackSessionId` are intent, not reality:
    /// both are written at commit time even if the simulated iOS 15 stack fails
    /// to present the screen. Device log 2026-10-20 18:47 is the failure that
    /// exposes it — a foreground blip suspended the streaming UI, the pushed
    /// chat went away, and from then on EVERY tap (sessions and New Chat alike)
    /// appended to a path whose screen no longer existed: forty openSession
    /// calls, zero stackNav APPEAR, app unusable until relaunch. This state is
    /// the reality half, so the next tap can repair the stack instead of
    /// stacking another dead entry on it.
    @State private var mountedStackChatId: String?
    @State private var askDraftMapping: (draft: String, real: String)?
    private var visibleAskSession: String? {
        if isWideLayout {
            return Self.isNewSessionId(selectedSessionId) ? newSessionRealId : selectedSessionId
        }
        if let mapping = askDraftMapping, mapping.draft == mountedStackChatId { return mapping.real }
        return mountedStackChatId
    }
    /// Tracks the session ID currently visible on the compact navigation stack.
    @State private var currentStackSessionId: String?
    /// [T-ios-stacknav-transition-attributegraph-race] Compact-layout analogue
    /// of `previousSelectedSessionId`: the session that was on the stack before
    /// the most recent `navigationPath` change, so the `onChange` observer can
    /// suspend the OUTGOING vm for the transition.
    ///
    /// A separate property is required — `currentStackSessionId` cannot serve
    /// here. `.onChange` is a view-update observer, so it runs after the state
    /// change is committed, and every navigation helper assigns
    /// `currentStackSessionId = newId` in the same synchronous block that
    /// mutates the path (see `switchToSession` / `handleNewChatRequest` /
    /// `openSession`). By observer time it therefore already holds the INCOMING
    /// id, and reading it would suspend the wrong vm — the one being mounted.
    @State private var previousStackSessionId: String?
    /// The real session ID after a draft session is persisted (iPad only).
    /// While set, the AIChatView for this session stays alive even though
    /// selectedSessionId may still be a draft ID.
    @State private var newSessionRealId: String?
    /// The draft ID that owns the current new-session view (iPad only).
    /// Used to redirect back when the user taps the real session row.
    @State private var activeDraftId: String?

    /// Last `QuickActionRouter.newChatTrigger` value we've already routed.
    /// SwiftUI's `onChange` fires for transitions, not for initial values,
    /// so we use this to decide whether `onAppear` (or `onChange`) still
    /// owes a `handleNewChatRequest()` call.
    @State private var consumedQuickActionTrigger: Int = 0

    /// Set when `handleNewChatRequest()` had to pop the iPhone
    /// NavigationStack before it could open the new draft session.
    /// `onChange(of: navigationPath.count == 0)` watches this and
    /// dispatches the new-draft open once the pop has fully settled.
    @State private var pendingNewChatAfterPop: Bool = false
    /// Pre-computed session id for the pending pop+open dance, so the
    /// id we hand to `QuickActionWorkflow.attachTargetSession` here
    /// matches the one `openSession` will use after the pop commits.
    @State private var pendingNewChatTargetId: String? = nil

    /// [T-ios-bg-nav-push-watchdog] A `navigationPath` write that arrived while
    /// the app was NOT active, held back until it is.
    ///
    /// Four `.ips` reports (1.12(16) 03:58 + 04:09, 1.13(1) 19:28 + 20:04, all
    /// `WatchdogVisibility: Background`) share one main-thread stack:
    ///
    ///     NavigationStackCoordinator.update(to:from:navigationController:…)
    ///     → UIKitNavigationController.pushViewController(_:animated:)
    ///     → -[UINavigationController _immediatelyApplyViewControllers:…]
    ///     → -[UINavigationBar _redisplayItems]
    ///     → -[UIView(Hierarchy) layoutBelowIfNeeded]      ← synchronous, whole tree
    ///
    /// `_immediatelyApplyViewControllers` is the non-animated branch: it runs
    /// the pushed screen's ENTIRE first layout pass inline, with no yield point.
    /// The screen being pushed is always `AIChatView` (the sole
    /// `navigationDestination` below) — the heaviest view in the app — so that
    /// pass costs hundreds of ms even on a good day.
    ///
    /// The reports' CPU statistics show the main thread pinned at ~100% of one
    /// core for the whole window (10.230s of application CPU inside a 10.00s
    /// scene-update allowance; 5.309 / 5.643 / 5.517s inside the 5.0s
    /// terminate allowance — the "17% CPU" line is percent-of-six-cores). No
    /// other thread holds a lock; SwiftUI's AsyncRenderer is itself parked on
    /// `_MovableLockLock` waiting for the ViewGraph lock main holds. So this is
    /// a compute-bound main-thread stall, not a deadlock.
    ///
    /// While the agent loop runs backgrounded (`beginBackgroundTask("AgentLoop")`
    /// + silent-audio keep-alive), notification / deep-link / QuickAction /
    /// share routes can all still write `navigationPath`. Backgrounded, that
    /// push renders nothing a user can see, yet spends its full layout cost
    /// inside the 5s termination or 10s scene-update budget — and the process
    /// gets SIGKILL'd. (The 03:58 report's `procExitAbsTime` lines up exactly
    /// with the 04:09 report's `procLaunch`: killed, relaunched, and killed
    /// again 11 minutes later on the same path.)
    ///
    /// Deferring costs nothing: the destination is offscreen either way, and
    /// on foreground return the same layout runs with a full frame budget
    /// instead of against a watchdog clock.
    ///
    /// Carries the deferral instant so a stale request can be dropped rather
    /// than flushed — see `pendingBackgroundNavigationTTL`.
    @State private var pendingBackgroundNavigation: (path: NavigationPath, deferredAt: Date)?

    /// [T-ios-bg-nav-push-watchdog] How long a deferred push stays valid.
    ///
    /// The gate above answers "don't push while backgrounded"; this answers
    /// "…but for how long is that push still what the user wants?". A push
    /// deferred at 02:00 by a background agent-loop notification is not a
    /// destination the user asked for when they open the app at 09:00 to
    /// glance at the session list — flushing it would yank them into an
    /// unrelated session with no action of theirs behind it. That is a
    /// navigation-semantics bug, not a crash, but it is the direct cost of the
    /// deferral this mechanism introduced, so it belongs here.
    ///
    /// 90s: the case worth honouring is "user taps a notification / deep link,
    /// app foregrounds, push lands" — that round trip is seconds, and even a
    /// slow cold launch with a rootfs warm-up stays well inside a minute.
    /// Anything older is the app having sat suspended, where the reopen is far
    /// more likely to be the user's own intent than a reply to that stale
    /// request. Deliberately much tighter than the 15-minute "latest session is
    /// stale, open a new one instead" heuristic further down: that one picks
    /// between two reasonable destinations, whereas this one decides whether to
    /// override where the user just chose to be.
    private static let pendingBackgroundNavigationTTL: TimeInterval = 90

    /// [T-notification-tap-deferred-flush] Bounded retry budget for a deferred
    /// push that arrives while the app is still `.background`.
    ///
    /// The flush used to be single-shot: if `applicationState` still read
    /// `.background` at that instant it returned, and nothing tried again until
    /// the NEXT foreground transition — which may never come, because the app
    /// has meanwhile become active. Device log 2026-10-20 04:02:04 is exactly
    /// that: the notification tap deferred at `.625`, `didBecomeActive` landed
    /// at `.687`, and no `flushing deferred nav commit` line followed. The user
    /// tapped a completion notice and the app stayed on the session list.
    /// 10 × 200 ms covers the transition with room to spare and still gives up
    /// long before the 90 s TTL.
    private static let pendingFlushRetryDelay: TimeInterval = 0.2
    private static let pendingFlushRetryLimit = 10
    @State private var pendingFlushRetryCount = 0

    var body: some View {
        // Give the type checker shorter expressions without adding view nodes
        // or changing the order of presentation and lifecycle modifiers.
        let rootLayout = GeometryReader { geo in
            let wide = isIPad && geo.size.width >= compactThreshold
            Group {
                if wide {
                    splitLayout
                } else {
                    stackLayout
                }
            }
            .overlay(alignment: .top) {
                if let toast = forceSyncToast {
                    ForceSyncToastBanner(text: toast)
                        .transition(.move(edge: .top).combined(with: .opacity))
                        .padding(.top, 8)
                } else if scenePhase == .active {
                    WaitingAskBanner(visible: visibleAskSession) { id in
                        guard scenePhase == .active, visibleAskSession != id else { return }
                        switchToSession(id)
                    }
                }
            }
            .animation(.easeInOut(duration: 0.25), value: forceSyncToast)
            .onChange(of: wide) { newWide in
                isWideLayout = newWide
                if newWide { sessionNavigation.deactivate() }
            }
            .onAppear {
                isWideLayout = wide
                wireMenuActions()
                wireFABActions()
            }
        }

        let withQuickActions = rootLayout
        .onReceive(
            NotificationCenter.default.publisher(for: .sessionDidCreate),
            perform: handleSessionCreatedForPendingFolder
        )
        .onReceive(NotificationCenter.default.publisher(for: .newChatRequested)) { _ in
            handleNewChatRequest()
        }
        // Cold-launch belt-and-braces: a Home Screen Quick Action that
        // fires before `.onReceive(.newChatRequested)` is attached
        // (WindowGroup still mounting) would otherwise be lost. The
        // router bumps `newChatTrigger` whenever it handles a shortcut.
        //
        // `quickActionRouter` is an `@ObservedObject`, so SwiftUI re-runs
        // body on every bump and `onChange` actually fires. The
        // `consumedQuickActionTrigger` state below tracks the last value
        // we've already routed — on cold launch the router might bump to
        // 1 (or higher, if the user invokes shortcuts multiple times
        // before the WindowGroup mounts) BEFORE our `.onAppear` runs;
        // we therefore also check the initial value on appear and route
        // any unconsumed bumps then.
        .onChange(of: quickActionRouter.newChatTrigger) { newValue in
            guard newValue != consumedQuickActionTrigger else { return }
            consumedQuickActionTrigger = newValue
            handleNewChatRequest()
        }
        .onReceive(QuickActionWorkflow.shared.$state) { newState in
            // Workflow advanced to pendingDispatch (either same-runloop
            // because we were already home, or after markHome fired
            // from a navigation change). Open the new session now.
            if case .pendingDispatch = newState {
                openSessionForPendingQuickAction()
            }
        }
        .onAppear {
            if quickActionRouter.newChatTrigger != consumedQuickActionTrigger {
                consumedQuickActionTrigger = quickActionRouter.newChatTrigger
                // Defer one runloop so the NavigationStack body has a
                // chance to attach `$navigationPath` before we append to
                // it — otherwise the append on a freshly-mounted stack
                // can be lost.
                DispatchQueue.main.async {
                    handleNewChatRequest()
                }
            }
            // The Appearance language picker wrote "pendingSettingsReopen"
            // right before changing appLanguage, which forced the root
            // `.id(appLanguage)` rebuild that just dropped + re-mounted us.
            // Reopen the Settings sheet so the user lands back where they
            // were instead of stranded on the chat list. SettingsSheet's
            // own onAppear pushes the saved destination onto its navPath.
            if UserDefaults.standard.string(forKey: "pendingSettingsReopen") != nil {
                DispatchQueue.main.async {
                    activeToolSheet = .settings
                }
            }
            // [T-ios-bg-nav-push-watchdog] Backstop for the scenePhase flush.
            // `.onChange(of: scenePhase)` only fires on a TRANSITION, so a
            // deferral that happened before this view mounted — a cold launch
            // straight into the background, or a root remount (the
            // `.id(appLanguage)` rebuild above) — would leave the push stranded
            // with no later transition to release it. Deferred one runloop for
            // the same reason the quick-action path above is: the
            // NavigationStack must have attached `$navigationPath` first.
            DispatchQueue.main.async {
                flushPendingBackgroundNavigation()
            }
        }

        let withSessionEvents = withQuickActions
        .onReceive(NotificationCenter.default.publisher(for: .sessionDidCreate)) { note in
            if let real = note.object as? String, let draft = note.userInfo?["draftId"] as? String {
                DispatchQueue.main.async {
                    if mountedStackChatId == draft { askDraftMapping = (draft, real) }
                }
            }
            guard isWideLayout, let newId = note.object as? String else { return }
            let noteDraftId = (note.userInfo as? [String: String])?["draftId"]
            draftLog.info("🔑DRAFT sessionDidCreate realId=\(newId) noteDraftId=\(noteDraftId ?? "nil") selId=\(selectedSessionId ?? "nil") curReal=\(newSessionRealId ?? "nil") curDraft=\(activeDraftId ?? "nil")")
            // Verify this notification came from the currently active draft.
            // A late notification from a previous (now-destroyed) draft must be ignored.
            guard let selId = selectedSessionId, Self.isNewSessionId(selId),
                  noteDraftId == selId else {
                draftLog.info("🔑DRAFT sessionDidCreate IGNORED (draftId mismatch or not a draft)")
                // [T-ios-state-publish-offmain-crash] ChatStore (an actor) posts
                // .sessionDidCreate/.sessionDidUpdate from its background
                // executor; NotificationCenter delivers synchronously on that
                // thread, so this onReceive closure can run off-main. A bare
                // Task{} started here inherits the (background) execution context,
                // so `sessions =` (a @State write) lands off-main → "Publishing
                // changes from background threads" + AttributeGraph corruption of
                // the [ChatSession]/[String:ChatSession] state it deep-compares,
                // crashing in ChatSession.== / deinit during flushTransactions.
                // This onReceive can be delivered off-main, so hop explicitly —
                // refreshSessionList's @State writes must land on the main thread.
                Task { @MainActor in
                    refreshSessionList()
                }
                return
            }
            newSessionRealId = newId
            activeDraftId = selId
            draftLog.info("🔑DRAFT sessionDidCreate ACCEPTED newSessionRealId=\(newId) activeDraftId=\(selId)")
            // [T-ios-state-publish-offmain-crash] force main-thread @State write
            Task { @MainActor in
                refreshSessionList()
            }
        }
        .onReceive(
            // Throttle (not debounce): session-list updates are infrequent (one
            // per agent tool round, seconds apart), but a long multi-tool task
            // emits a steady stream of them. `.debounce` was reset by every new
            // event, so during a continuously-running task the list NEVER
            // refreshed until the task fully stopped — the row stayed on its
            // stale preview ("No messages yet") the whole time. `.throttle`
            // fires the first event right away and then at most once per second,
            // so the preview keeps up with each tool round without thrashing
            // `listSessions`.
            NotificationCenter.default.publisher(for: .sessionDidUpdate)
            // [T-ios-listsessions-perf] This 1 s window is now only a cheap
            // pre-filter on the notification storm; the real floor on refresh
            // frequency is the completion-measured cooldown in
            // refreshSessionList (SessionRefreshScheduler).
                .throttle(for: .seconds(1), scheduler: RunLoop.main, latest: true)
        ) { note in
            handleSessionDidUpdate(note)
        }
        // [T-ios-listsessions-perf] The refresh cooldown timer. See
        // `sessionRefreshCooldownDeadline` for why this is a task keyed on a
        // Date rather than a stored DispatchWorkItem.
        .task(id: sessionRefreshCooldownDeadline) {
            guard let deadline = sessionRefreshCooldownDeadline else { return }
            let delay = deadline.timeIntervalSinceNow
            if delay > 0 {
                try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
            }
            guard !Task.isCancelled else { return }
            sessionRefreshCooldownDeadline = nil
            refreshSessionList()
        }
        .onReceive(NotificationCenter.default.publisher(for: .moveInputToSession)) { note in
            guard let targetId = (note.userInfo as? [String: String])?["targetId"] else { return }
            // Skip navigation if the target session is already visible
            if isWideLayout {
                guard selectedSessionId != targetId && newSessionRealId != targetId else { return }
                // Wide layout replaces selection — no stack to worry about
                openSession(targetId)
            } else {
                // [T-ios-moveto-transfer-race] No early-return when the target
                // already reads as current: a swallowed push leaves
                // `currentStackSessionId` set to a target that never appeared,
                // and bailing here is exactly what made a retry do nothing.
                // switchToSession is idempotent, so re-running it for a target
                // that genuinely is on screen is harmless.
                switchToSession(targetId)
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: Notification.Name("openSessionFromIntent"))) { note in
            guard let sessionId = (note.userInfo as? [String: String])?["sessionId"] else { return }
            // [T-notification-tap-vs-launch-session] Warm path owns this
            // navigation: drop the cold-launch buffer copy and stamp the
            // handling time so an in-flight launch `.task` (the post can land
            // during its `await listSessions()`) doesn't clobber the target
            // session with the Launch Session default afterwards.
            nnsMarkHandled()
            // Skip navigation if the target session is already visible
            if isWideLayout {
                guard selectedSessionId != sessionId && newSessionRealId != sessionId else { return }
                openSession(sessionId)
            } else {
                // [T-ios-moveto-transfer-race] Same atomic replacement as the
                // move path — the old animated-pop-then-delayed-push had the
                // same swallowed-push failure mode here.
                guard currentStackSessionId != sessionId else { return }
                switchToSession(sessionId)
            }
        }

        let withToolSheets = withSessionEvents
        .fullScreenCover(isPresented: $showTerminal) {
            NavigationStack {
                ISHTerminalView(showCloseButton: true)
            }
        }
        .sheet(isPresented: $showAlarmList, onDismiss: { fetchAlarmsIfNeeded() }) {
            AlarmListView()
        }
        .sheet(item: $activeToolSheet) { sheet in
            switch sheet {
            case .settings:
                SettingsSheet(showTerminal: $showTerminal)
            case .rootfsManagement:
                NavigationStack {
                    RootfsManagementView()
                        .toolbar {
                            ToolbarItem(placement: .topBarTrailing) {
                                Button("Done") { activeToolSheet = nil }
                            }
                        }
                }
            case .browser:
                BrowserSheetView(pool: browserPool)
            case .browserManagement:
                NavigationStack {
                    BrowserManagementView(pool: browserPool)
                }
            case .syncMigrationDetail:
                NavigationStack {
                    SyncMigrationDetailView()
                        .toolbar {
                            ToolbarItem(placement: .topBarTrailing) {
                                Button("Done") { activeToolSheet = nil }
                            }
                        }
                }
            }
        }
        // Something else is taking over the screen (an incoming share, a
        // WebApp deep link, a `.minisbak` opened from Files). iOS will not
        // present a second sheet from the same root while one is up, so a tool
        // sheet left open here silently swallows the new presentation — which
        // is exactly how opening a backup while sitting in Settings did
        // nothing at all. Clearing it lets the incoming content surface.
        .onReceive(NotificationCenter.default.publisher(for: .dismissAllImmersivePresentations)) { _ in
            if activeToolSheet != nil { activeToolSheet = nil }
        }

        let withSessionSheets = withToolSheets
        .sheet(item: $sessionToDelete) { session in
            DeleteConfirmSheet(info: $singleDeleteInfo, isLoading: false) {
                print("[DELETE] onDelete called for session: \(session.id)")
                deleteSession(session)
                sessionToDelete = nil
                singleDeleteInfo = nil
            }
            .onAppear {
                print("[DELETE] Sheet appeared. singleDeleteInfo is \(singleDeleteInfo == nil ? "nil" : "non-nil, sessionCount=\(singleDeleteInfo!.sessionCount)")")
            }
        }
        .sheet(item: $sessionToEdit) { session in
            SessionEditSheet(session: session) { newTitle, newCategory in
                // [T-ios-state-publish-offmain-crash] @MainActor so the @State
                // write after the actor-hop await stays on the main thread.
                Task { @MainActor in
                    await ChatStore.shared.updateSessionTitle(session.id, title: newTitle, category: newCategory)
                    refreshSessionList()
                }
                sessionToEdit = nil
            }
        }
        .sheet(isPresented: $showDeleteConfirm, onDismiss: {
            if deleteInfo == nil {
                // Deletion was performed — reset selection mode after sheet is fully dismissed
                isSelecting = false
                selectedIds.removeAll()
            } else {
                // Cancelled — a pending delete-folder-with-sessions must not
                // linger and attach itself to a later unrelated delete.
                pendingDeleteFolderId = nil
            }
        }) {
            DeleteConfirmSheet(info: $deleteInfo, isLoading: isComputingDelete) {
                deleteSelectedSessions()
                showDeleteConfirm = false
            }
        }
        .sheet(isPresented: $showExportPreview) {
            ExportPreviewSheet(fileURL: exportFileURL, previewURL: exportPreviewURL, summary: exportSummary)
        }

        let withFolderActions = withSessionSheets
        .sheet(item: $folderPickerRequest, onDismiss: {
            // Mirror the delete sheet's pattern (see the comment near
            // computeDeleteInfo): selection state is reset only after the
            // sheet is fully dismissed to avoid animation conflicts.
            if folderMoveApplied {
                folderMoveApplied = false
                isSelecting = false
                selectedIds.removeAll()
            }
        }) { req in
            FolderPickerSheet(
                items: folderPickerItems(),
                sessionIds: Array(req.sessionIds),
                anyFiled: req.anyFiled
            ) { choice in
                Task { @MainActor in
                    switch choice {
                    case .existing(let folderId):
                        await ChatStore.shared.setFolder(folderId, forSessions: Array(req.sessionIds))
                    case .create(let name, let desc):
                        let folder = await ChatStore.shared.createFolder(name: name, desc: desc)
                        await ChatStore.shared.setFolder(folder.id, forSessions: Array(req.sessionIds))
                    case .removeFromFolder:
                        await ChatStore.shared.setFolder(nil, forSessions: Array(req.sessionIds))
                    }
                    refreshSessionList()
                }
                if req.fromMultiSelect { folderMoveApplied = true }
                folderPickerRequest = nil
            }
        }
        .sheet(item: $folderToConfigure) { folder in
            ChatFolderSettingsSheet(folder: folder, onSaved: { refreshSessionList() })
        }
        .modifier(FolderAlertsModifier(
            folderToRename: $folderToRename,
            renameFolderText: $renameFolderText,
            renameFolderDesc: $renameFolderDesc,
            folderToDissolve: $folderToDissolve,
            allFolders: folders,
            memberCount: { fid in sessions.filter { $0.folderId == fid }.count },
            onRename: { folder, name, desc in
                Task { @MainActor in
                    // Always pass desc (empty clears): the dialog is seeded with
                    // the stored value when it opens ([T-folder-rename-desc-wipe]),
                    // so whatever is in the field on Rename is the user's
                    // intended state.
                    await ChatStore.shared.renameFolder(folder.id, name: name, desc: desc)
                    refreshSessionList()
                }
            },
            onDissolve: { folder in
                Task { @MainActor in
                    _ = await ChatStore.shared.dissolveFolder(folder.id)
                    refreshSessionList()
                }
            },
            // [T-folder-duplicate-name] Merge the renamed group into the
            // existing same-named one: move its chats over, then dissolve the
            // now-empty source. Dissolve (not delete) is deliberate — it only
            // ever ungroups, so a mistake here can never cost a session.
            onMergeInto: { source, target in
                Task { @MainActor in
                    let memberIds = sessions.filter { $0.folderId == source.id }.map(\.id)
                    if !memberIds.isEmpty {
                        await ChatStore.shared.setFolder(target.id, forSessions: memberIds)
                    }
                    _ = await ChatStore.shared.dissolveFolder(source.id)
                    refreshSessionList()
                }
            }
        ))

        let withExportProgress = withFolderActions
        .overlay {
            if isExporting {
                ZStack {
                    Color.black.opacity(0.3).ignoresSafeArea()
                    VStack(spacing: 12) {
                        // [T-ios-hud-spinner-contrast] Tint the spinner with the
                        // adaptive label colour (GH#333).
                        //
                        // The card behind it is `.ultraThinMaterial`, which is
                        // LIGHT in light mode. An untinted ProgressView takes
                        // the ambient tint rather than the label colour, and
                        // over a pale material that lands close to the
                        // background — the reported "can't tell whether it is
                        // loading". `UIColor.label` is dark on light and light
                        // on dark, so this fixes light mode without touching
                        // how dark mode looks today.
                        ProgressView()
                            .controlSize(.large)
                            .tint(ChatColors.primaryText)
                        if let p = exportProgress, p.total > 0 {
                            Text(AppLocalizedFormat("Exporting… %lld / %lld", Int64(p.done), Int64(p.total)))
                                .font(.subheadline)
                                .foregroundStyle(.secondary)
                        } else {
                            Text(AppLocalized("Exporting…"))
                                .font(.subheadline)
                                .foregroundStyle(.secondary)
                        }
                    }
                    .padding(24)
                    .background(Color(UIColor.tertiarySystemFill), in: RoundedRectangle(cornerRadius: 16))
                }
                .transition(.opacity)
                .animation(.easeInOut(duration: 0.2), value: isExporting)
            }
        }

        let withStartup = withExportProgress
        .task {
            // Give the empty, non-personal shell a frame; publish folders and
            // visible sessions together, before resolving the launch destination.
            let sidebarStart = ProcessInfo.processInfo.systemUptime
            await Task.yield()
            guard !Task.isCancelled else { return }
            let sidebar = await ChatStore.shared.initialSidebar()
            guard !Task.isCancelled else { return }
            folders = sidebar.folders
            applySessions(sidebar.sessions)
            ViewModelCache.noteSessionsLoaded(sessions)
            shareLog.info("[HomeLoad] sidebarReadAndApplyMs=\(Int((ProcessInfo.processInfo.systemUptime - sidebarStart) * 1000))")
            let shareAlreadyHandled = shareCoordinator.bufferVersion > 0
            // A Home Screen Quick Action that fired during launch will
            // open the right session itself via `quickActionRouter.newChatTrigger`.
            // Skip the Launch Session logic so we don't open a second,
            // conflicting session (the "last session" / "new chat"
            // launchScreen branch races the shortcut and the user ends
            // up watching one view replaced by the other).
            // Two signals indicate a quick-action launch is in flight:
            //   1. Router bumped newChatTrigger but ContentView hasn't
            //      consumed it yet (race: .task runs before .onAppear).
            //   2. QuickActionWorkflow is past .idle — router already
            //      called start(), workflow owns the next session to
            //      open. Even if (1) flipped because .onAppear already
            //      ran and consumed the trigger, the workflow is still
            //      mid-flight and the launch session would clobber it.
            let workflowActive: Bool = {
                if case .idle = QuickActionWorkflow.shared.state { return false }
                return true
            }()
            let quickActionPending = quickActionRouter.newChatTrigger != consumedQuickActionTrigger || workflowActive
            shareLog.info("[Share] .task: hasPendingShare=\(shareCoordinator.hasPendingShare) launchScreen=\(launchScreen) sessions=\(sessions.count) bufferVersion=\(shareCoordinator.bufferVersion) shareAlreadyHandled=\(shareAlreadyHandled) quickActionPending=\(quickActionPending) workflowActive=\(workflowActive)")

            // [T-notification-tap-vs-launch-session] A notification tap's
            // explicit target session outranks every launch-screen default.
            // Cold launch: didReceive fired before our .onReceive subscriber
            // existed, so the post was lost — the buffered copy is the only
            // surviving signal. Consume it and navigate. Warm-ish overlap: the
            // post arrived while this .task was awaiting listSessions() and
            // .onReceive already navigated — handledRecently suppresses the
            // launch-screen default so it can't clobber that navigation.
            if let notificationTarget = nnsTakePending() {
                shareLog.info("[Share] .task: notification tap target=\(notificationTarget.prefix(8)) — overriding launchScreen logic")
                var tx = Transaction()
                tx.disablesAnimations = true
                withTransaction(tx) { openSession(notificationTarget) }
            } else if nnsHandledRecently {
                shareLog.info("[Share] .task: notification navigation just handled — skipping launchScreen logic")
            } else if quickActionPending {
                shareLog.info("[Share] .task: quick action pending — deferring launchScreen logic to QuickActionRouter")
            } else if shareAlreadyHandled {
                // onChange(hasPendingShare) already processed the share and
                // opened a new session before .task ran. Skip normal launch
                // screen logic so we don't clobber it with a different session.
                shareLog.info("[Share] .task: share already handled by onChange — skipping launchScreen logic")
            } else if shareCoordinator.hasPendingShare {
                // onChange hasn't fired yet (e.g. onOpenURL arrived during await).
                // Process share here and open a new session for it.
                shareLog.info("[Share] .task: processing pending share")
                processPendingShare()
                shareLog.info("[Share] .task: buffer stored, bufferVersion=\(shareCoordinator.bufferVersion) buffer=\(shareCoordinator.pendingShareBuffer != nil)")
                // [T-share-routes-to-background-session] Cold launch: nothing is
                // on screen yet (this branch runs before any launch-screen
                // navigation), so the "foreground session" the warm path looks
                // for does not exist and a new session IS the right
                // destination. It is still stamped onto the buffer, which is
                // what stops a session restored moments later — e.g. the
                // Launch-Session default, or a chat resuming an agent loop —
                // from mounting first and swallowing the share.
                let target = Self.makeNewSessionId()
                shareCoordinator.setBufferTarget(target)
                shareLog.info("[Share] .task: cold launch — opening new session \(target.prefix(16)) for share")
                var tx = Transaction()
                tx.disablesAnimations = true
                withTransaction(tx) { openSession(target) }
            } else if CrashReporter.shared.shouldBypassSessionRestore {
                // [T-ios-session-crash-loop] The last two launches both died in
                // the foreground within a minute of each other — the signature
                // of a session that faults while loading and is then re-opened
                // automatically on the next launch, which the user cannot
                // escape from inside the app (they can reach neither Settings
                // to change the launch screen nor the list to delete it).
                //
                // Open nothing: fall through to the session list so the app is
                // usable again. Deliberately placed AFTER the notification-tap
                // and share branches — those are explicit, just-expressed user
                // intent, and a stale crash flag must not swallow them.
                CrashReporter.shared.clearCrashLoopFlag()
                shareLog.warning("[Share] .task: crash-loop detected — skipping session restore, landing on the session list")
            } else {
                // No share — normal launch screen behavior
                switch launchScreen {
                case 1:
                    if let latest = sessions.first {
                        var tx = Transaction()
                        tx.disablesAnimations = true
                        withTransaction(tx) { openSession(latest.id) }
                    }
                case 2:
                    var tx = Transaction()
                    tx.disablesAnimations = true
                    withTransaction(tx) { openSession(Self.makeNewSessionId()) }
                case 3:
                    break
                default:
                    if !sessions.isEmpty,
                       let latest = sessions.first,
                       Date().timeIntervalSince(latest.updatedAt) > 15 * 60 {
                        var tx = Transaction()
                        tx.disablesAnimations = true
                        withTransaction(tx) { openSession(Self.makeNewSessionId()) }
                    } else if isWideLayout, let latest = sessions.first {
                        var tx = Transaction()
                        tx.disablesAnimations = true
                        withTransaction(tx) { openSession(latest.id) }
                    }
                }
            }
            // iPad split launch: every launchScreen branch above has resolved
            // by now, so if the restored selection lives inside a collapsed
            // folder, expand that folder (accordion — closes the others) so
            // the selected row is actually visible in the sidebar instead of
            // hidden behind a collapsed card.
            if isWideLayout, let sid = selectedSessionId,
               let fid = sessions.first(where: { $0.id == sid })?.folderId,
               collapsedFolderIds.contains(fid) {
                toggleFolderCollapsed(fid)
            }
            didInitialLoad = true
            fetchAlarmsIfNeeded()
            await refreshRemoteDeviceSessions()
        }
        .onReceive(NotificationCenter.default.publisher(for: .cloudSyncDidFetchChanges)) { _ in
            // [T-ios-state-publish-offmain-crash] cloud-sync fetch fires off-main;
            // force the @State write onto the main thread.
            Task { @MainActor in
                refreshSessionList()
            }
        }

        let withNavigation = withStartup
        .onChange(of: selectedSessionId) { newValue in
            if isWideLayout { folderInbox.navigationChanged(to: newValue) }
            // [T-ios-session-switch-attributegraph-race] Hosting-view race
            // mitigation: when the user switches between two sessions while
            // both vms are mid-stream, the outgoing AIChatView's UIHostingView
            // subgraph is being torn down at the same instant the new
            // session's hosting views are mounting. A concurrent mutation on
            // the outgoing vm (any @Published delta, scroll signal, etc.)
            // races with `AG::Subgraph::NodeCache::~NodeCache` on the same
            // AsyncRenderer thread → EXC_BAD_ACCESS (build-48 crash
            // Minis-2026-06-01-134710.ips). Suspend the outgoing vm here,
            // then schedule a resume on a short delay so when the user comes
            // back to that session everything catches up. Run before the
            // redirect/tracking-clear logic so we always pin the right id.
            // [T-ios-session-coldload-listsessions-block] Were we leaving a real
            // (persisted, non-new) session? Only then can its list-row preview
            // have drifted and need a navigation-time refresh. Captured before
            // previousSelectedSessionId is overwritten below.
            let hadOutgoingRealSession: Bool = {
                guard let outgoing = previousSelectedSessionId, outgoing != newValue else { return false }
                return !Self.isNewSessionId(outgoing)
            }()
            if let outgoingId = previousSelectedSessionId, outgoingId != newValue {
                if let outgoingVm = ViewModelCache.shared.get(for: outgoingId) {
                    outgoingVm.setSuspendedForTransition(true)
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { [weak outgoingVm] in
                        outgoingVm?.setSuspendedForTransition(false)
                    }
                }
            }
            previousSelectedSessionId = newValue
            if let sid = newValue {
                SessionBadgeStore.shared.remove(.unread, for: sid)
                AIChatViewModel.activeSessionId = sid
            } else {
                AIChatViewModel.activeSessionId = nil
            }
            AlwaysOnController.shared.chatSelectionChanged(to: newValue)
            draftLog.info("🔑DRAFT onChange(selectedSessionId) newValue=\(newValue ?? "nil") realId=\(newSessionRealId ?? "nil") draftId=\(activeDraftId ?? "nil")")
            // If user taps the real session row that was created from a draft,
            // redirect back to the draft ID to preserve the AIChatView instance.
            if let realId = newSessionRealId, newValue == realId,
               let draftId = activeDraftId {
                draftLog.info("🔑DRAFT onChange REDIRECT to draftId=\(draftId)")
                selectedSessionId = draftId
                return
            }
            // Clear new-session tracking when navigating to a different session
            if !Self.isNewSessionId(newValue) {
                draftLog.info("🔑DRAFT onChange CLEAR tracking (non-draft)")
                newSessionRealId = nil
                activeDraftId = nil
            }
            // iPad: detail cleared (newValue == nil) — if a quick-action
            // workflow is ensuring-home, advance it now.
            if newValue == nil, case .ensuringHome = QuickActionWorkflow.shared.state {
                QuickActionWorkflow.shared.markHome()
            }
            // [T-ios-search-focus-sticky] iPad split: selecting a session (or
            // new chat) with an empty search drops the sticky search bar.
            if newValue != nil {
                dismissSearchIfEmptyOnNavigate()
            }
            // [T-ios-session-coldload-listsessions-block] Only refresh the list
            // when LEAVING a real session — that outgoing session's preview may
            // have changed while the user was inside it. Entering never changes
            // existing rows. Even so, this listSessions() is a ~1.4s full scan
            // on a large DB and, on the serialized ChatStore actor, is
            // non-preemptible — if it starts before the incoming session's
            // loadSession() reaches its 2nd actor hop (getMemoryEnabled →
            // loadMessages), that hop waits the whole scan out and the spinner
            // hangs ~1.5s. So DELAY the outgoing-preview refresh well past the
            // incoming load (which completes in ~50-150ms) instead of racing it
            // onto the actor. Content changes are already covered by
            // .sessionDidUpdate / .sessionDidCreate / .cloudSyncDidFetchChanges
            // / pin / delete / edit, so this delayed refresh is belt-and-braces.
            if hadOutgoingRealSession {
                scheduleOutgoingPreviewRefresh()
            }
        }
        .onChange(of: searchLocks.appIsLocked || searchLocks.showPrivacyScreen) { masked in
            if masked {
                dragTickets.invalidate()
                folderInbox.invalidate()
                dropTargetFolderId = nil
            }
            // The field itself may be unmounted while a result is open.
            if masked {
                if searchRefocusOnReturn != nil { searchRefocusOnReturn = false }
                searchFocused = false
            }
            if showSearchBar { scheduleSearch() }
        }
        .onChange(of: navigationPath) { _ in
            if !isWideLayout { folderInbox.navigationChanged(to: navigationPath.isEmpty ? nil : currentStackSessionId) }
            // Catch navigation links that do not come through openSession().
            if !navigationPath.isEmpty { rememberSearchFocusBeforePush() }
            // [T-ios-stacknav-transition-attributegraph-race] The SAME hosting-
            // view teardown race the `selectedSessionId` observer above guards
            // — but that observer only fires in the SPLIT (iPad / wide) layout.
            // iPhone drives navigation through `navigationPath`, so the
            // outgoing chat's vm was NEVER suspended for a push/pop, and the
            // mitigation added for the 2026-06-01 build-48 crash simply did not
            // exist on the compact path.
            //
            // Crash 2026-08-10 19:23 (Minis 1.12(1), iOS 26.5.2, iPhone18,1 —
            // a STACK-layout device): EXC_BAD_ACCESS at 0xffffffff00000000 in
            // AG::Subgraph::~Subgraph → NodeCache::~NodeCache, reached from
            // `NavigationStackCoordinator.navigationController(_:willShow:)` →
            // `ejectDeferred/sanitize` → `replaceRootViewWhenSafe` → a
            // synchronous `ViewGraph.updateOutputs` inside the UIKit
            // transition-completion callback. The device log shows exactly the
            // documented precondition: the agent loop kept streaming straight
            // through the transition and PAST the view's teardown —
            //
            //   19:23:26.731  chat slides offscreen (x=402…804, transition starts)
            //   19:23:26.735  [TOOL:STREAMING] shell_execute …
            //   19:23:27.138  [TOOL:STREAMING] …
            //   19:23:27.213  AIChatView.onDisappear vm.isProcessing=true
            //   19:23:27.349  [TOOL:STREAMING] …   (still mutating after teardown)
            //
            // so @Published deltas were feeding a subgraph while UIKit was
            // invalidating it. Suspend the outgoing vm for the transition,
            // exactly as the split path does, and resume on the same 0.4s
            // delay so the session catches up when the user returns.
            //
            // The outgoing id is tracked separately (`previousStackSessionId`)
            // rather than read from `currentStackSessionId` — see that
            // property's doc-comment for why the latter is already the INCOMING
            // id by the time this observer runs.
            // The incoming id is `currentStackSessionId` only while the path is
            // NON-empty; a pop to the session list leaves it momentarily stale
            // (it is cleared further down in this same handler), so an empty
            // path means "incoming = nothing" and the outgoing vm must still be
            // suspended. Getting this wrong would skip the pop — which is the
            // exact transition the crash log captured.
            let incomingStackId: String? = navigationPath.isEmpty ? nil : currentStackSessionId
            let outgoingStackId = previousStackSessionId
            previousStackSessionId = incomingStackId
            if let outgoingId = outgoingStackId,
               outgoingId != incomingStackId,
               let outgoingVm = ViewModelCache.shared.get(for: outgoingId) {
                outgoingVm.setSuspendedForTransition(true)
                // Unconditional resume on the same 0.4s delay the split path
                // uses. `weak` so a deallocated vm simply drops it, and
                // `setSuspendedForTransition` is guarded on an actual change,
                // so overlapping transitions cannot leave the flag stuck.
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { [weak outgoingVm] in
                    outgoingVm?.setSuspendedForTransition(false)
                }
            }
            // [T-ios-search-focus-sticky] iPhone stack: pushing into a session
            // (or new chat) with an empty search drops the sticky search bar.
            // Only on push (path non-empty) — popping back must NOT clear an
            // active search the user is returning to.
            if !navigationPath.isEmpty {
                dismissSearchIfEmptyOnNavigate()
            }
            if navigationPath.isEmpty {
                currentStackSessionId = nil
                AIChatViewModel.activeSessionId = nil
                AlwaysOnController.shared.chatSelectionChanged(to: nil)
                UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
                // If a quick-action workflow asked us to ensure-home,
                // we're there now — let it advance to pendingDispatch.
                if sessionNavigation.isAtRoot,
                   case .ensuringHome = QuickActionWorkflow.shared.state {
                    QuickActionWorkflow.shared.markHome()
                }
            }
            // [T-ios-session-coldload-listsessions-block] Only refresh when
            // popping back to home (path emptied) — that's when a preview that
            // changed inside the session the user just left needs to show. On
            // PUSH (entering a session, the cold-open hot path) this scan only
            // head-of-line-blocked loadSession on the ChatStore actor. Delayed
            // so it never races the incoming load's actor hops.
            if navigationPath.isEmpty {
                scheduleOutgoingPreviewRefresh()
            }
            fetchAlarmsIfNeeded()
        }

        let withDeepLinks = withNavigation
        .onChange(of: shareCoordinator.hasPendingShare) { hasPending in
            if hasPending {
                folderInbox.invalidate()
                let hadRecord = SharedContainerStore.loadPendingShare() != nil
                processPendingShare()
                // [T-share-double-raise] Only navigate when this raise actually
                // carried content. A duplicate raise finds the record already
                // consumed; opening a second blank session for it would replace
                // the one the first pass just populated.
                //
                // [T-share-routes-to-background-session] Route to the chat the
                // user is LOOKING AT, and only open a new session when there
                // isn't one.
                //
                // The bug this fixes was never "a share reached an open chat" —
                // it was a share reaching a chat the user was NOT looking at.
                // Device log 2026-08-18 23:55:42: the file landed in session
                // 87B79110, mid-agent-run in the BACKGROUND, purely because
                // that view happened to be mounted; nothing checked whether the
                // share was meant for it.
                //
                // So the destination is decided here, explicitly, and stamped
                // onto the buffer — a foreground chat when there is one, a
                // fresh session otherwise — and only that destination's view is
                // allowed to consume it (see injectPendingShareIfNeeded).
                // `navigationPath.isEmpty ? nil : currentStackSessionId` is the
                // same "what is actually on screen" test the outgoing-session
                // tracker at line ~1879 uses.
                if hadRecord {
                    let foreground: String? = navigationPath.isEmpty ? nil : currentStackSessionId
                    if let foreground {
                        // Already on screen — stamp it and navigate nowhere.
                        shareCoordinator.setBufferTarget(foreground)
                        shareLog.info("[Share] onChange: routing share into the foreground session \(foreground.prefix(16)) (no navigation needed)")
                    } else {
                        let target = Self.makeNewSessionId()
                        shareCoordinator.setBufferTarget(target)
                        shareLog.info("[Share] onChange: no session on screen — opening new session \(target.prefix(16)) for share")
                        var tx = Transaction()
                        tx.disablesAnimations = true
                        withTransaction(tx) { openSession(target) }
                    }
                }
            }
        }
        .onChange(of: deepLink.showEnvironmentVariables) { show in
            if show {
                activeToolSheet = .settings
            }
        }
        .onChange(of: deepLink.showPermissions) { show in
            if show {
                activeToolSheet = .settings
            }
        }
        .onChange(of: deepLink.showAlarmList) { show in
            if show {
                showAlarmList = true
                deepLink.showAlarmList = false
            }
        }
        // Open the SettingsSheet whenever a deep link sets a settings
        // target. SettingsSheet itself reads `deepLink.pendingSettingsTarget`
        // in onAppear/onChange to push the right destination, then clears it.
        .onChange(of: deepLink.pendingSettingsTarget) { target in
            guard target != nil else { return }
            if activeToolSheet != .settings {
                activeToolSheet = .settings
            }
        }
        .onChange(of: deepLink.pendingRootfsManagement) { pending in
            if pending {
                activeToolSheet = .rootfsManagement
                deepLink.pendingRootfsManagement = false
            }
        }
        .onChange(of: deepLink.pendingSessionId) { sid in
            guard let sid, !sid.isEmpty else { return }
            // Switch to the requested session if it exists in the loaded
            // list. If not loaded yet (cold launch with deep link), set
            // it now — the session-load path will pick it up once the
            // list refresh completes.
            selectedSessionId = sid
            deepLink.pendingSessionId = nil
        }

        withDeepLinks
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.didBecomeActiveNotification)) { _ in
            if !isWideLayout { sessionNavigation.resume() }
            // [T-notification-tap-deferred-flush] The authoritative release
            // point for a push deferred while backgrounded.
            //
            // `.onChange(of: scenePhase)` is not enough on its own: SwiftUI's
            // scenePhase can flip to `.active` before UIKit's
            // `applicationState` does, so the flush invoked from there can still
            // read `.background` and bail — which is exactly what the device log
            // shows (defer at 04:02:04.625, didBecomeActive at .687, never
            // flushed). This notification is posted AFTER the state has changed,
            // so the guard inside the flush is guaranteed to pass here.
            flushPendingBackgroundNavigation()
        }
        .onChange(of: folders.map(\.id)) { ids in folderInbox.updateAvailable(Set(ids)) }
        .onChange(of: searchLocks.lockedSessionIds) { _ in
            dragTickets.invalidate()
            folderInbox.invalidate()
            dropTargetFolderId = nil
        }
        .onChange(of: isSelecting) { _ in
            dragTickets.invalidate()
            folderInbox.invalidate()
            dropTargetFolderId = nil
        }
        .onChange(of: scenePhase) { phase in
            if phase != .active {
                dragTickets.invalidate()
                folderInbox.invalidate()
                dropTargetFolderId = nil
            }
            // [T-ios-scenephase-active-sigkill] Defer ALL .active work off the
            // synchronous callback. Writing @Published (SyncCore.isAppInBackground)
            // here triggers objectWillChange → SwiftUI view invalidation in the
            // same runloop tick as the foreground view-graph re-evaluation → SIGTRAP.
            if phase == .active {
                Task { @MainActor in
                    await Task.yield()
                    // Guard against rapid bg→fg→bg: if scenePhase already
                    // changed back, skip the stale .active work.
                    guard scenePhase == .active else { return }
                    // [T-ios-bg-nav-push-watchdog] Commit any push that arrived
                    // while backgrounded. Runs here — after the `Task.yield()`
                    // that keeps .active work off the synchronous callback — so
                    // the pushed screen's first layout pass lands on its own
                    // runloop turn with a full frame budget, never inside the
                    // foreground-transition tick.
                    flushPendingBackgroundNavigation()
                    // [T-stack-probe] 前台自检：路径非空但什么都没挂 = 死栈，自动重置。
                    stackProbeCheckAfterForeground()
                    fetchAlarmsIfNeeded()
                    if #available(iOS 17.0, *) {
                        SyncCore.shared.isAppInBackground = false
                    }
                    #if DEBUG
                    IdleTimerLease.set(.debugMenu, held: keepScreenAwake, reason: "debug menu")
                    #endif
                    // [T-home-fab-keyboard-inset] Defense-in-depth behind the
                    // structural .ignoresSafeArea immunity on the session lists:
                    // on foreground return with the HOME screen actually showing
                    // (no pushed chat on compact, no selected session on split —
                    // a split chat column may legitimately hold composer focus)
                    // and the inline search bar not focused, no responder is
                    // legitimate. Resign whatever UIKit resurrected during the
                    // background snapshot pass so its stale keyboard inset can't
                    // inflate the window's bottom safe area.
                    if !searchFocused, navigationPath.isEmpty, selectedSessionId == nil {
                        UIApplication.shared.sendAction(
                            #selector(UIResponder.resignFirstResponder),
                            to: nil, from: nil, for: nil)
                    }
                }
            } else {
                if #available(iOS 17.0, *) {
                    SyncCore.shared.isAppInBackground = (phase != .active)
                }
            }
        }
    }

    // MARK: - Split Layout (iPad / wide window)

    private var splitLayout: some View {
        // [T-ios-gh29-font-scale-split-column] App-base font scale for the iPad
        // split view. `appFontScale()` is environment-based (`.dynamicTypeSize`),
        // and SwiftUI environment does NOT bridge across NavigationSplitView's
        // per-column UIHostingController boundaries — applying it on the
        // container (the previous GH#29 fix) left the column contents unscaled,
        // which is why the font slider still didn't take effect on iPad/Mac.
        // Apply it INSIDE each column instead so the modifier lands on the
        // hosting boundary's inner side and reaches the content. The earlier
        // session-switch / tap lag is a separate issue (ChatSession Array `==`
        // in SwiftUI's transaction flush; an A/B test confirmed the font
        // injection is not its cause), so per-column injection is safe here.
        NavigationSplitView(columnVisibility: $columnVisibility) {
            sessionList(useNavigationLinks: false)
                .appFontScale()
        } detail: {
            detailView
                .appFontScale()
        }
    }

    // MARK: - Stack Layout (iPhone / narrow window)

    private var stackLayout: some View {
        CompactSessionNavigationStack(path: $navigationPath, driver: sessionNavigation,
                                      didReachRoot: Self.sessionNavigationReachedRoot) {
            sessionList(useNavigationLinks: true)
                .navigationDestination(for: String.self) { id in
                    // `.id(id)` mirrors detailView (iPad): navigationDestination
                    // views are identified by stack depth, not path value, so
                    // replacing the top element in place (menu "New Chat" swaps
                    // [current] → [draft]) would otherwise reuse the old view's
                    // @StateObject vm and nothing visibly changes.
                    if id.hasPrefix("remote:") {
                        let parts = id.split(separator: ":", maxSplits: 2)
                        if parts.count == 3 {
                            AIChatView(sessionId: String(parts[2]), remoteDeviceId: String(parts[1]))
                                .id(id)
                        }
                    } else {
                        AIChatView(sessionId: Self.isNewSessionId(id) ? nil : id, draftId: Self.isNewSessionId(id) ? id : nil, initialGroupId: Self.extractGroupId(from: id), initialFolderId: initialFolderId(forDraft: id), folderInbox: folderInbox)
                            .id(id)
                            .onAppear {
                                mountedStackChatId = id
                                if currentStackSessionId != id {
                                    currentStackSessionId = id
                                    // [T-ios-stacknav-transition-attributegraph-race]
                                    // Keep the outgoing-id tracker in lockstep.
                                    // This branch fires exactly when the two
                                    // have DIVERGED — the "swallowed push left
                                    // currentStackSessionId set to a target
                                    // that never appeared" case documented on
                                    // the .moveInputToSession handler — and it
                                    // mounts a chat WITHOUT a navigationPath
                                    // change, so the observer that normally
                                    // maintains previousStackSessionId does not
                                    // run. Left unsynced, the next real
                                    // transition would suspend whichever id the
                                    // last observer pass recorded instead of
                                    // the vm actually on screen: the wrong vm
                                    // stalls and the real outgoing one keeps
                                    // publishing into its teardown.
                                    previousStackSessionId = id
                                }
                                SessionBadgeStore.shared.remove(.unread, for: id)
                                shareLog.info("🔄SESSION stackNav APPEAR id=\(id)")
                            }
                            .onDisappear {
                                if mountedStackChatId == id { mountedStackChatId = nil }
                                shareLog.info("🔄SESSION stackNav DISAPPEAR id=\(id)")
                            }
                    }
                }
        }
    }

    // MARK: - Detail View

    @ViewBuilder
    private var detailView: some View {
        if let id = selectedSessionId {
            // Draft sessions always pass nil — the VM creates a real session internally
            // on first send. The .id() ensures each draft gets its own View lifecycle.
            let isDraft = Self.isNewSessionId(id)
            let effectiveId: String? = isDraft ? nil : id
            AIChatView(sessionId: effectiveId, draftId: isDraft ? id : nil, initialGroupId: Self.extractGroupId(from: id), initialFolderId: initialFolderId(forDraft: id), folderInbox: folderInbox)
                .id(id)
                .onAppear {
                    draftLog.info("🔑DRAFT detailView APPEAR id=\(id) effectiveId=\(effectiveId ?? "nil") isDraft=\(isDraft)")
                }
                .onDisappear {
                    draftLog.info("🔑DRAFT detailView DISAPPEAR id=\(id)")
                }
        } else {
            VStack(spacing: 12) {
                Image(systemName: "bubble.left.and.bubble.right")
                    .font(.system(size: 48))
                    .foregroundStyle(.secondary)
                Text("No Conversation Selected")
                    .font(.title3)
                Text("Select a conversation or start a new one")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    // MARK: - Display Sessions

    /// Sessions filtered by active search query, or all sessions if not searching.
    private var filteredSessions: [ChatSession] {
        guard isSearching else { return sessions }
        guard !searchLocks.appIsLocked, !searchLocks.showPrivacyScreen else { return [] }
        let folderHits = searchMatchedFolderIds
        let matchedIds = searchMatchedIds ?? []
        return sessions.filter { row in
            !row.isChild && (matchedIds.contains(row.id) || row.folderId.map(folderHits.contains) == true)
                && !searchLocks.isVisuallyLocked(row.id)
        }
    }

    /// Group sessions by date period for section display, with pinned sessions at the top.
    private func groupedSessions(_ list: [ChatSession]) -> [(label: String, sessions: [ChatSession])] {
        let calendar = Calendar.current
        let now = Date()
        var buckets: [(label: String, sessions: [ChatSession])] = []
        var pinned: [ChatSession] = []
        var today: [ChatSession] = []
        var yesterday: [ChatSession] = []
        var thisWeek: [ChatSession] = []
        var thisMonth: [ChatSession] = []
        var earlier: [ChatSession] = []

        let weekAgo = calendar.date(byAdding: .day, value: -7, to: now) ?? now
        let monthAgo = calendar.date(byAdding: .month, value: -1, to: now) ?? now

        for session in list {
            if session.isPinned {
                pinned.append(session)
                continue
            }
            let d = session.updatedAt
            if calendar.isDateInToday(d) {
                today.append(session)
            } else if calendar.isDateInYesterday(d) {
                yesterday.append(session)
            } else if d > weekAgo {
                thisWeek.append(session)
            } else if d > monthAgo {
                thisMonth.append(session)
            } else {
                earlier.append(session)
            }
        }

        // Sort pinned by last-modified first, then pin time as tiebreaker
        pinned.sort {
            if $0.updatedAt != $1.updatedAt { return $0.updatedAt > $1.updatedAt }
            return ($0.pinnedAt ?? .distantPast) > ($1.pinnedAt ?? .distantPast)
        }

        if !pinned.isEmpty    { buckets.append(("Pinned", pinned)) }
        if !today.isEmpty     { buckets.append(("Today", today)) }
        if !yesterday.isEmpty { buckets.append(("Yesterday", yesterday)) }
        if !thisWeek.isEmpty  { buckets.append(("This Week", thisWeek)) }
        if !thisMonth.isEmpty { buckets.append(("This Month", thisMonth)) }
        if !earlier.isEmpty   { buckets.append(("Earlier", earlier)) }
        return buckets
    }

    // MARK: - Sidebar diff cost (T-ios-session-list-equatable-jank)
    //
    // The sidebar `ForEach(groups)` fed SwiftUI the full `(label, [ChatSession])`
    // tuples. SwiftUI deep-compares the ForEach data on every transaction flush,
    // so it ran `Array<ChatSession>.==` over the whole list — O(session count) ×
    // a per-element ChatSession compare. On a device with many sessions that
    // pinned the main thread for ~1s (Debug only; Release optimizes the compare
    // away, and a small-library iPad never hit the threshold). Cheapening
    // ChatSession.== helped but didn't remove the O(N) array compare.
    //
    // These two helpers let the ForEach diff a `[String]` id list instead of a
    // `[ChatSession]` value array: the outer ForEach carries only labels + ids,
    // and rows look the session up by id. Grouping/sorting logic is unchanged —
    // groupedSessionIDs() just projects groupedSessions() down to ids.

    /// Grouped sidebar sections carrying only session IDs (cheap to diff),
    /// with folder sections interleaved after Pinned.
    ///
    /// Folder aggregates (glyphs / unread / active / paused) are computed HERE,
    /// in this single pass, and never in the header's body: the header is a
    /// high-frequency recompute path, and deriving "any member active" there
    /// would cost O(members) × folders × every AttributeGraph re-eval.
    private func groupedSessionIDs(_ list: [ChatSession]) -> [SidebarGroup] {
        // Build the store snapshots ONCE per evaluation (each is O(its own
        // small population), replacing per-member store entry + per-member
        // Date allocation), then memo-check: on a hit — the common case for
        // the high-frequency re-eval paths (activity ticks, badge publishes
        // that changed nothing the sidebar shows) — the whole partition +
        // aggregation below is skipped and the previous array instance is
        // returned.
        let unreadIds = sidebarBadgeStore.unreadSessionIds
        let freshCornerIds = sidebarBadgeStore.freshCornerBadgeSessionIds(within: 24 * 3600)
        // Folder-header aggregates use the same rule as the rows, or a folder
        // holding only sub-agent work would read as quiet while its rows spin.
        let activeIds = sidebarActivityTracker.resolvedActiveSessionIds
            .union(sidebarJobRegistry.parentsWithActiveChildren)
        // [T-ios-listsessions-perf] Same set the rows need; publish it so each
        // row is an O(1) lookup instead of two per-row tracker queries.
        noteRunningSessionIds(activeIds)
        let pagesNormalList = !isSearching && !isSelecting
        let revealIds: Set<String> = pagesNormalList
            ? Set([selectedSessionId, currentStackSessionId, pendingFolderDraft?.draftId].compactMap { $0 })
            : []
        let key = SidebarGroupsMemoKey(
            sessions: list.map {
                SidebarSessionKey(
                    id: $0.id, updatedAt: $0.updatedAt, pinnedAt: $0.pinnedAt,
                    isPinned: $0.isPinned, folderId: $0.folderId,
                    category: $0.category, title: $0.title)
            },
            folders: folders,
            collapsedFolderIds: isSearching ? searchCollapsedFolderIds : collapsedFolderIds,
            // Searching is the one mode where collapse must NOT hide results —
            // a tucked session has to stay findable — so the grouping runs
            // with an empty set and every member renders.
            collapsedSessionIds: isSearching ? [] : collapsedSessionIds,
            expandedCollapseStrips: expandedCollapseStripGroupIds,
            pendingDraftId: pendingFolderDraft?.draftId,
            pendingDraftFolderId: pendingFolderDraft?.folderId,
            isSearching: isSearching,
            searchMatchedFolderIds: searchMatchedFolderIds,
            searchFolderPages: isSearching ? searchFolderPages : [:],
            folderPages: pagesNormalList ? folderPages : [:],
            selecting: isSelecting,
            revealIds: revealIds,
            unreadIds: unreadIds,
            freshCornerIds: freshCornerIds,
            activeIds: activeIds,
            dayStamp: Calendar.current.startOfDay(for: Date()))
        if sidebarGroupsMemo.key == key {
            return sidebarGroupsMemo.groups
        }
        let groups = computeGroupedSessionIDs(
            list, unreadIds: unreadIds, freshCornerIds: freshCornerIds, activeIds: activeIds,
            collapsedSessionIds: isSearching ? [] : collapsedSessionIds,
            expandedCollapseStrips: expandedCollapseStripGroupIds, revealIds: revealIds)
        sidebarGroupsMemo.key = key
        sidebarGroupsMemo.groups = groups
        #if DEBUG
        // [T-ios-badge-diag] Why the group card decided to light (or not).
        //
        // Placed AFTER the memo check on purpose: this is the miss path, which
        // only runs when something the sidebar actually shows has changed, so
        // it cannot spam. It is further gated to groups that have at least one
        // paused member, and to DEBUG — the aggregation itself is a hot
        // AttributeGraph path and must not pay for logging in Release.
        //
        // `paused` vs `fresh` is the whole diagnosis in one line: a group with
        // paused=3 fresh=0 badge=false is the window working; paused=3 fresh=3
        // on days-old sessions is the bug returning.
        // `g.ids` is emptied for a COLLAPSED folder — the very case the badge is
        // about — so member ids come from the source list by folderId instead.
        for g in groups {
            guard let fid = g.folderId else { continue }
            let members = list.filter { $0.folderId == fid }.map(\.id)
            let pausedCount = members.filter {
                sidebarBadgeStore.topCornerBadge(for: $0) == .paused
            }.count
            guard pausedCount > 0 else { continue }
            let freshCount = members.filter { freshCornerIds.contains($0) }.count
            AppLogger(category: "SessionBadgeStore").debug(
                "[BadgeGroup] folder=\(fid.prefix(8)) members=\(members.count) " +
                "paused=\(pausedCount) freshWithin24h=\(freshCount) collapsed=\(g.isCollapsed) " +
                "badgeLit=\(g.isCollapsed && g.anyPaused)")
        }
        #endif
        return groups
    }

    private func computeGroupedSessionIDs(
        _ list: [ChatSession],
        unreadIds: Set<String>,
        freshCornerIds: Set<String>,
        activeIds: Set<String>,
        collapsedSessionIds: Set<String> = [],
        expandedCollapseStrips: Set<String> = [],
        revealIds: Set<String>
    ) -> [SidebarGroup] {
        let folderById = Dictionary(folders.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })

        var filed: [(fid: String, session: ChatSession)] = []
        var unfiled: [ChatSession] = []
        for s in list {
            // Folder membership outranks pin FOR PLACEMENT: a filed session
            // renders inside its group even when pinned. (The original
            // pin-wins rule made "file a pinned session" look like a no-op —
            // the write succeeded but the session stayed in Pinned and the
            // group showed empty, reported as a bug.) The pin itself is NOT
            // touched: pinned members sort first within their group and keep
            // the row's pin glyph — filing must never silently unpin.
            //
            // A folder_id pointing at a folder we don't have locally (record
            // not yet synced in, or folder deleted on a peer) renders as
            // ungrouped rather than vanishing — the orphan-reference rule
            // from the design doc's sync section.
            //
            // A "New Chat in Group" DRAFT has no sessions row yet (folder_id
            // is written at promotion), so it rides pendingFolderDraft: the
            // draft renders inside its target group from the first moment
            // instead of popping into Today until the first message lands.
            let effectiveFid: String? = s.folderId
                ?? (pendingFolderDraft?.draftId == s.id ? pendingFolderDraft?.folderId : nil)
            if let fid = effectiveFid, folderById[fid] != nil {
                filed.append((fid: fid, session: s))
            } else {
                unfiled.append(s)
            }
        }

        // [T-ios-foreach-lazyedits-dup-guard] If a duplicate id ever reaches
        // the sidebar, SidebarGroup.ids silently drops it (see
        // dedupedPreservingOrder) — which keeps the app alive but hides WHERE
        // it came from. Report it here, where the source list is still intact,
        // so the real producer can be named instead of guessed at. DEBUG-only:
        // this runs inside a hot AttributeGraph aggregation pass, and the
        // dedup itself is what protects Release.
        #if DEBUG
        var seenSessionIds = Set<String>(minimumCapacity: list.count)
        let duplicateIds = list.map(\.id).filter { !seenSessionIds.insert($0).inserted }
        if !duplicateIds.isEmpty {
            AppLogger(category: "SidebarDupGuard").error(
                "duplicate session id(s) in the sidebar source list: "
                + "\(Set(duplicateIds).map { $0.prefix(8) }.joined(separator: ",")) "
                + "— total=\(list.count) unique=\(seenSessionIds.count). "
                + "This is the input shape that can crash ForEachState.LazyEdits; "
                + "find the path that appended without deduping.")
        }
        #endif

        let dateGroups = groupedSessions(unfiled).map {
            SidebarGroup(label: $0.label, ids: $0.sessions.map(\.id))
        }

        // `list` arrives updated_at DESC, so first-encounter order over the
        // filed sessions IS the folders' activity order (max member updatedAt
        // descending) — no separate sort needed.
        var folderOrder: [String] = []
        var members: [String: [ChatSession]] = [:]
        for entry in filed {
            if members[entry.fid] == nil { folderOrder.append(entry.fid) }
            members[entry.fid, default: []].append(entry.session)
        }
        // Folders with no (visible) members still render — a folder that
        // disappears whenever its sessions are filtered out reads as data
        // loss. EXCEPT during an active search: there the list is a result
        // set, and padding it with every non-matching folder as an empty card
        // is noise (found in review — search for a message and every folder
        // you own would tag along).
        let folderHits = searchMatchedFolderIds
        for f in folders.sorted(by: { $0.updatedAt > $1.updatedAt })
            where members[f.id] == nil && (!isSearching || folderHits.contains(f.id)) {
            folderOrder.append(f.id)
            members[f.id] = []
        }

        var folderGroups: [SidebarGroup] = []
        for fid in folderOrder {
            guard let folder = folderById[fid] else { continue }
            let m = members[fid] ?? []
            // Display order: pinned members first (stable partition), the
            // rest by recency. Aggregates below deliberately keep using the
            // recency-ordered `m` — latestDate/summary mean "newest activity",
            // not "first displayed row".
            let displayOrdered = m.filter(\.isPinned) + m.filter { !$0.isPinned }
            // [T-sidebar-session-collapse] Split the group's members into the
            // rows the user tucked away and the ones still on show. Collapse is
            // GROUP-SCOPED and purely presentational: nothing leaves the folder,
            // `totalCount` still counts everyone, and a collapsed member keeps
            // whatever position it would have had once the strip is opened
            // (displayOrdered is already in final row order).
            let tuckedMembers = displayOrdered.filter { collapsedSessionIds.contains($0.id) }
            let shownMembers = displayOrdered.filter { !collapsedSessionIds.contains($0.id) }
            var g = SidebarGroup(label: folder.name, ids: shownMembers.map(\.id), folderId: fid)
            g.totalCount = m.count
            g.askMemberIds = m.map(\.id)
            g.collapsedIds = tuckedMembers.map(\.id)
            g.collapseStripExpanded = expandedCollapseStrips.contains(fid)
            // Top-3 DISTINCT category glyphs by recency (m is recency-sorted).
            // Distinct because three code sessions rendering three identical
            // terminal glyphs carries no information.
            var seenCategories = Set<String>()
            for s in m where seenCategories.insert(s.category ?? "").inserted {
                let icon = sessionCategoryIcon(for: s.category)
                g.glyphs.append(FolderGlyph(systemName: icon.systemName, color: icon.color))
                if g.glyphs.count == 3 { break }
            }
            // Status passthrough as ONE early-exiting pass of hash lookups
            // (was three `contains` passes entering the observed stores per
            // member). anyPaused carries only FRESH corner badges (entered in
            // the last 24h; covers paused and every future non-unread kind) —
            // rows keep rendering their badges unfiltered; the window only
            // stops long-stale states from flagging the whole group forever.
            if !unreadIds.isEmpty || !activeIds.isEmpty || !freshCornerIds.isEmpty {
                for s in m {
                    if !g.anyUnread, unreadIds.contains(s.id) { g.anyUnread = true }
                    if !g.anyActive, activeIds.contains(s.id) { g.anyActive = true }
                    if !g.anyPaused, freshCornerIds.contains(s.id) { g.anyPaused = true }
                    if g.anyUnread, g.anyActive, g.anyPaused { break }
                }
            }
            // Same passthrough for the TUCKED members only: while they're
            // hidden, the strip is the only place their running/unread state can
            // surface, so it must not go dark. Separate loop, because the one
            // above early-exits once the group-level flags are all lit and would
            // otherwise stop before reaching everyone.
            if !g.collapsedIds.isEmpty,
               !unreadIds.isEmpty || !activeIds.isEmpty || !freshCornerIds.isEmpty {
                for s in tuckedMembers {
                    if !g.collapsedAnyUnread, unreadIds.contains(s.id) { g.collapsedAnyUnread = true }
                    if !g.collapsedAnyActive, activeIds.contains(s.id) { g.collapsedAnyActive = true }
                    if !g.collapsedAnyPaused, freshCornerIds.contains(s.id) { g.collapsedAnyPaused = true }
                    if g.collapsedAnyUnread, g.collapsedAnyActive, g.collapsedAnyPaused { break }
                }
            }
            g.isCollapsed = (isSearching ? searchCollapsedFolderIds : collapsedFolderIds).contains(fid)
            // Do not count the separately folded rows as another page. The
            // real member count, status badges and bulk operations stay whole.
            if !g.isCollapsed, !isSelecting {
                let stored = isSearching ? searchFolderPages[fid] : folderPages[fid]
                let reveal = revealIds.isEmpty ? nil : g.ids.lastIndex { revealIds.contains($0) }
                let visiblePages = max(stored ?? 1, (reveal ?? 0) / 20 + 1)
                let shown = min(g.ids.count, visiblePages * 20)
                g.pagesShown = visiblePages
                g.hiddenByPage = g.ids.count - shown
                if g.hiddenByPage > 0 { g.ids = Array(g.ids.prefix(shown)) }
            }
            g.isFolderPinned = folder.isPinned
            // m is recency-sorted, so .first is the newest member.
            g.latestDate = m.first?.updatedAt
            g.summarySessionId = m.first?.id
            g.summaryTitle = m.first?.title
            if g.isCollapsed {
                // Whole group shut: no member rows, and no strip either — the
                // card's own badge is what carries state in that mode.
                g.ids = []
            } else if g.collapseStripExpanded {
                // Peek: the tucked rows re-enter ABOVE the shown ones, right
                // under the strip, so nothing below them shifts position
                // between collapsed and expanded states.
                g.ids = g.collapsedIds + g.ids
            }
            folderGroups.append(g)
        }
        // Pinned folders float above unpinned ones. Within each half the
        // activity order (first-encounter over the updated_at-DESC list) is
        // preserved — stable partition, not a re-sort.
        folderGroups = folderGroups.filter(\.isFolderPinned) + folderGroups.filter { !$0.isFolderPinned }
        // "Groups" divider above the folder block, mirroring the Today/
        // Yesterday labels, so the block separates from the pinned sessions
        // above it at a glance.
        if !folderGroups.isEmpty { folderGroups[0].showsGroupsHeader = true }

        // Assembly: Pinned → folders (by activity) → date buckets. This is the
        // design doc's simplified layout — a fixed folder block rather than
        // folders mixed into the date buckets — chosen because interleaving
        // would push cross-bucket decisions into groupedSessions, a function
        // already implicated in [T-ios-session-list-equatable-jank].
        if let first = dateGroups.first, first.label == "Pinned" {
            return [first] + folderGroups + dateGroups.dropFirst()
        }
        return folderGroups + dateGroups
    }

    /// Toggle ONE folder section and persist the set.
    ///
    /// [T-folder-independent-expand] Expansion is INDEPENDENT, not an
    /// accordion. Every group keeps its own state: opening one leaves every
    /// other group exactly as it was, and a group is only ever closed when the
    /// user closes it. The previous accordion (opening a folder collapsed all
    /// the others) is what produced the "分组只能显示一个" report — the list
    /// appeared to throw away a group the user had deliberately opened.
    ///
    /// The scroll correction that used to live at the end of this function is
    /// gone with it: that fix existed because closing the folder ABOVE the
    /// tapped one dragged the tapped header out of the viewport. With no
    /// sibling changing state, nothing above the tapped header moves — a
    /// toggle only inserts or removes rows BELOW it.
    private func toggleFolderCollapsed(_ folderId: String, scrollProxy: ScrollViewProxy? = nil) {
        // `scrollProxy` stays in the signature (the header's call sites pass it
        // through) but is deliberately unused now — see the doc note above.
        _ = scrollProxy
        if isSearching {
            if !searchCollapsedFolderIds.insert(folderId).inserted { searchCollapsedFolderIds.remove(folderId) }
            return
        }

        // Animated again by request — with the jitter history baked into the
        // parameters. The original shaking had two ingredients: per-row glass
        // segments re-rendering every animation frame (that structure is gone;
        // the group is now ONE card, one glass shape), and a springy curve
        // whose oscillation read as continuous wobble. Hence a short plain
        // easeInOut: monotonic (no overshoot to re-measure), brief enough
        // that the List's per-frame self-size pass stays cheap.
        withAnimation(.easeInOut(duration: 0.25)) {
            if collapsedFolderIds.contains(folderId) {
                collapsedFolderIds.remove(folderId)
            } else {
                collapsedFolderIds.insert(folderId)
            }
        }
        UserDefaults.standard.set(Array(collapsedFolderIds), forKey: "collapsedFolderIds")
    }

    /// Probe report sink. Animated so the mini-bar's insertion/removal
    /// transition actually plays; guarded so the (per-frame-capable) probe
    /// only ever mutates state on a real transition.
    private func setFolderHeaderOffscreen(_ folderId: String, _ offscreen: Bool) {
        guard offscreenFolderHeaderIds.contains(folderId) != offscreen else { return }
        withAnimation(.easeInOut(duration: 0.2)) {
            if offscreen {
                offscreenFolderHeaderIds.insert(folderId)
            } else {
                offscreenFolderHeaderIds.remove(folderId)
            }
        }
    }

    /// The folder the mini-bar represents, or nil = no bar. Requires an
    /// EXPANDED folder (collapse may happen while the header is culled, with
    /// no probe alive to retract the offscreen mark — this guard is what
    /// keeps the bar honest) whose header is scrolled out, outside select
    /// mode. Deterministic pick in folder order when several qualify (only
    /// possible before the accordion has ever run).
    private var folderMiniBarFolder: ChatFolder? {
        guard !isSelecting else { return nil }
        return folders.first {
            offscreenFolderHeaderIds.contains($0.id) && !(isSearching ? searchCollapsedFolderIds : collapsedFolderIds).contains($0.id)
        }
    }

    /// Top-aligned overlay for both list layouts: measures the list's visible
    /// top edge (the probe threshold — the GeometryReader content respects
    /// the safe area, so its global minY IS "just under the nav bar") and
    /// floats the mini-bar when an expanded group's header is scrolled out.
    /// Pure overlay: the List's structure is untouched, and everything but
    /// the bar itself passes touches through.
    private func folderMiniBarOverlay(_ scrollProxy: ScrollViewProxy) -> some View {
        GeometryReader { geo in
            let topY = geo.frame(in: .global).minY
            ZStack(alignment: .top) {
                if let folder = folderMiniBarFolder {
                    folderMiniBar(for: folder, scrollProxy: scrollProxy)
                        .frame(maxWidth: .infinity)
                        .transition(.move(edge: .top).combined(with: .opacity))
                }
            }
            .frame(maxWidth: .infinity, alignment: .top)
            .onAppear {
                folderMiniBarTopY = topY
                folderListBottomY = geo.frame(in: .global).maxY
            }
            .onChange(of: topY) { folderMiniBarTopY = $0 }
            .onChange(of: geo.frame(in: .global).maxY) { folderListBottomY = $0 }
        }
    }

    /// Composed-icon glyphs for the mini-bar, resolved from the memoized
    /// groups (same aggregation that feeds the home card, so the two icons
    /// can't drift). The memo box may briefly hold the PREVIOUS evaluation's
    /// groups mid-update — visually identical for an icon tint, and the next
    /// evaluation converges.
    private func folderMiniBarGlyphs(_ folderId: String) -> [FolderGlyph] {
        sidebarGroupsMemo.groups.first { $0.folderId == folderId }?.glyphs ?? []
    }

    /// The floating mini-bar, 48pt capsule with TWO interaction zones:
    /// icon + name (leading) scrolls the list back to the group's header;
    /// the trailing filled-circle chevron collapses the group. Split per the
    /// redesign — the whole-bar-collapses behavior made "where am I" and
    /// "close this" the same target.
    private func folderMiniBar(for folder: ChatFolder, scrollProxy: ScrollViewProxy) -> some View {
        HStack(spacing: 8) {
            Button {
                withAnimation(.easeInOut(duration: 0.25)) {
                    scrollProxy.scrollTo("folderHeader-\(folder.id)", anchor: .top)
                }
            } label: {
                HStack(spacing: 8) {
                    FolderPhotoIcon(folderId: folder.id, glyphs: folderMiniBarGlyphs(folder.id), diameter: 30)
                    // Folder names are user data — verbatim.
                    Text(folder.name)
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(Color(UIColor.label))
                        .lineLimit(1)
                }
                // Widen the tap zone to everything left of the chevron.
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            Button {
                // Retract the mark ourselves: if the header cell is culled
                // there is no probe alive to do it, and the display guard
                // alone would leave a stale entry pinning the NEXT
                // expansion's bar on.
                withAnimation(.easeInOut(duration: 0.2)) {
                    _ = offscreenFolderHeaderIds.remove(folder.id)
                }
                toggleFolderCollapsed(folder.id)
            } label: {
                Image(systemName: "chevron.up")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(Color(UIColor.secondaryLabel))
                    .frame(width: 32, height: 32)
                    .background(Circle().fill(Color(UIColor.tertiarySystemFill)))
            }
            .buttonStyle(.plain)
            .accessibilityLabel(Text("Collapse Group"))
        }
        .padding(.leading, 10)
        .padding(.trailing, 8)
        .frame(height: 48)
        .frame(maxWidth: 320)
        .background(Color(UIColor.tertiarySystemFill), in: Capsule())
        .overlay(Capsule().stroke(Color(UIColor.separator).opacity(0.5), lineWidth: 0.5))
        .shadow(color: Color.black.opacity(0.15), radius: 8, y: 2)
        .padding(.top, 8)
        .padding(.horizontal, 24)
    }

    /// Publish the rows and their lookup snapshot together, without waiting
    /// for an onChange callback or depending on ChatSession's diff policy.
    /// Keep rebuilding outside body evaluation and leave the grouping memo
    /// keyed on grouping inputs: a new subtitle needs no list regrouping.
    @MainActor
    private func applySessions(_ loaded: [ChatSession]) {
        sessionsByIdCache = Dictionary(loaded.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        sessions = loaded
    }

    /// Resolve a session for a sidebar row by id, reading the @State cache.
    /// `displaySessions` may prepend a transient draft proxy (id ==
    /// selectedSessionId) that isn't in `sessions`; overlay that one case here
    /// so the iPad split list still resolves the New-Chat placeholder row.
    private func sessionForRow(_ id: String) -> ChatSession? {
        if let cached = sessionsByIdCache[id] { return cached }
        // Draft proxy / placeholder rows live only in displaySessions, never in
        // `sessions` — fall back to a linear scan of that (tiny: base + 1).
        return displaySessions.first(where: { $0.id == id })
    }

    /// Sessions to display in the sidebar. Prepends a placeholder entry
    /// in iPad split mode when the user has opened a new (unsaved) session.
    /// The placeholder keeps the draft ID as its tag so `List(selection:)` stays matched.
    private var displaySessions: [ChatSession] {
        let base = filteredSessions
        if isSearching { return base }
        guard isWideLayout, let selId = selectedSessionId, Self.isNewSessionId(selId) else {
            return base
        }
        if let realId = newSessionRealId {
            // Session has been persisted — show it under the draft tag so the selection stays valid.
            // Use the real session's data (title, lastMessage) but with the draft ID.
            if let realSession = sessions.first(where: { $0.id == realId }) {
                let proxy = ChatSession(
                    id: selId,
                    title: realSession.title,
                    category: realSession.category,
                    modelId: realSession.modelId,
                    createdAt: realSession.createdAt,
                    updatedAt: realSession.updatedAt,
                    lastMessage: realSession.lastMessage
                )
                // Replace the real session with the proxy so there's no duplicate
                return [proxy] + base.filter { $0.id != realId }
            }
        }
        // Not yet persisted — show a "New Chat" placeholder
        let placeholder = ChatSession(
            id: selId,
            title: "New Chat",
            category: nil,
            modelId: "",
            createdAt: Date(),
            updatedAt: Date(),
            lastMessage: nil
        )
        return [placeholder] + base
    }

    // MARK: - Session List

    @ViewBuilder
    private func sessionList(useNavigationLinks: Bool) -> some View {
        Group {
            if useNavigationLinks {
                stackList
            } else {
                splitList
            }
        }
        // Hardware ⌘F → focus search, available while the session list is on
        // screen (iPad/Mac keyboards). A zero-opacity button carries the
        // shortcut without affecting layout; it lives in the list's view tree so
        // the command only fires when the list is visible, not inside a chat.
        .background {
            Button(action: focusSearch) { EmptyView() }
                .keyboardShortcut("f", modifiers: .command)
                .opacity(0)
                .accessibilityHidden(true)
        }
        // [T-ios-migration-timer-toolbar-uaf-crash / T-ios-migration-timer-sessionlist-uaf-crash]
        // Own the migration-subtitle refresh driver here, on the stable sidebar list
        // body, instead of on the churny toolbar principal item (see `titleLabel`).
        // This Group has identity-stable lifetime across the sidebar's life — the
        // inner if/else only swaps which List renders, the wrapper itself is never
        // torn down — so the driver isn't rebuilt when the list content changes.
        //
        // The driver is a `.task` async loop, NOT a `Timer.publish().autoconnect()`
        // subscribed via `.onReceive`. The earlier `.onReceive(migrationProgressTimer)`
        // form still crashed (build 1.10(1)): a process-lived publisher's sink is a
        // SwiftUI attribute that AttributeGraph re-creates on every `body` transaction,
        // and a 5s tick delivered while that attribute is being torn down/rebuilt
        // releases the dangling sink closure → use-after-free (KERN_PROTECTION_FAILURE
        // in _AppearanceActionModifier.MergedCallbacks.updateValue → swift_release_dealloc).
        // The `.task` loop has no graph-bound publisher: SwiftUI owns the Task's
        // lifetime by view identity and cancels it deterministically on teardown, so
        // there is no sink to release mid-transaction. The loop also parks while the
        // app is backgrounded (the crash reproduced with the app in the background).
        // refreshMigrationSubtitle is idempotent (Task{@MainActor} + diff-before-assign).
        .task { await migrationSubtitleLoop() }
        // [T-ios-soul-name-sidebar-stale] Refresh the sidebar title from SOUL.md.
        // Moved here off the churny toolbar `titleLabel` Text (which rebuilds on
        // every canOpenSync/soulName/migrationSubtitle/isSelecting change) for the
        // same reason as the migration timer above: this Group's identity is stable
        // across the sidebar's life, so the sink is never torn down mid-transaction
        // and can't drop a .soulMdChanged notification arriving during reconstruction.
        .onReceive(NotificationCenter.default.publisher(for: .soulMdChanged)) { _ in
            let n = SoulStore.cachedMetadata.name
            soulName = n.isEmpty ? "Minis" : n
        }
        .onChange(of: isSearching) { _ in recentSection.resetExpansion() }
    }

    /// Plain List with NavigationLink for stack (iPhone) layout.
    /// ScrollViewReader feeds the mini-bar's "back to header" jump; wrapping
    /// the List is inert otherwise (no layout/behavior change).
    // [T-ios-stacklist-metadata-explosion] Split points for the generic type.
    //
    // Crash 2026-08-25 14:34 (iPhone18,1): a 218,971 ms main-thread hang whose
    // stack is entirely swift_getTypeByMangledName / swift_getTypeByMangledNode
    // under this property. That is the runtime INSTANTIATING TYPE METADATA, not
    // evaluating a body — and the type it was decoding is this one: a single
    // 2,146-character mangled name with 32 nested `QOy` modifier wrappers and
    // 13 generic requirements, because every modifier from `.listRowInsets` out
    // to `.toolbar` folds into one recursive generic. Resolving it walks the
    // whole nest, and the cost explodes with depth.
    //
    // The fix is the same one AIChatView.inputFieldOrWaveform already uses for
    // the identical failure (crash 2026-04-17, `AIChatView.inputBar.getter` via
    // __swift_instantiateConcreteTypeFromMangledNameV2): erase at a few chosen
    // seams so the runtime decodes several shallow types instead of one deep
    // one. `AnyView` costs an allocation and drops static-diff information for
    // that subtree — acceptable here precisely because these are the rows and
    // chrome the List already re-identifies by id, and a 219-second hang is not.
    //
    // Do NOT re-inline these. If you add modifiers to the row or the outer
    // chain, add them INSIDE an existing erased helper rather than lengthening
    // the top-level chain, or the nesting depth grows straight back.

    /// One session row with its full modifier stack, erased.
    ///
    /// This is the deepest sub-chain in the list (equatable → draggable →
    /// overlay → background → listRowInsets → listRowSeparator →
    /// listRowBackground → contextMenu). Erasing here removes the largest
    /// single contributor to the mangled name, and it is also the chain that
    /// gets instantiated once per visible row.
    private func erasedSessionRow(_ session: ChatSession, group: SidebarGroup) -> AnyView {
        AnyView(
            SessionRow(
                session: session,
                // [T-ios-ipad-sidebar-running-indicator-stale]
                // Pass running/suspended as VALUES so a flip
                // changes the SessionRow value → body re-evals
                // in place (same identity, no cell rebuild).
                isActive: sessionIsRunning(session.id),
                isSuspended: sidebarConcurrencyManager.isSuspended(session.id),
                highlightQuery: isSearching ? searchText : nil,
                matchSnippet: isSearching ? searchMatchSnippets[session.id] : nil,
                iconRevision: sidebarIcons.revision(for: session.id)
            )
            // [T-ios-session-list-equatable-jank] Gate
            // parent-driven re-eval on SessionRow's cheap
            // custom == (rendered fields only), so a
            // transaction flush from unrelated ContentView
            // state churn doesn't deep-compare ChatSession.
            .equatable()
            // Entry D: long-press then move = drag the
            // session id (never the ChatSession value —
            // same id-only discipline as the list
            // projection and the menu's value-semantics
            // constraint). The SYSTEM arbitrates against
            // .contextMenu on the same press: hold still →
            // menu, hold then move → drag. Do not replace
            // with a hand-rolled gesture sequence — the
            // gesture layer is where system gestures are
            // beaten (see the WebView sheet-dismiss fix).
            .overlay {
                if regeneratingTitleSessionId == session.id {
                    ZStack {
                        Color(.systemBackground).opacity(0.7)
                        ProgressView()
                    }
                }
            }
            .background(
                NavigationLink(value: session.id) { EmptyView() }
                    .opacity(0)
            )
            .listRowInsets(EdgeInsets())
            .listRowSeparator(.hidden)
            .listRowBackground(Group {
                if group.folderId != nil {
                    FolderMemberRowBackground(isLast: session.id == group.ids.last)
                } else {
                    Color(.systemBackground)
                }
            })
            .contextMenu (menuItems: {
                // [T-ios-crash-contextmenu-uaf] Value-only menu view,
                // no closure captures — see SessionContextMenu.
                SessionContextMenu(
                    key: MenuKey(sid: session.id, pinned: session.isPinned, title: session.title, filed: session.isFiled, collapsed: session.isFiled && collapsedSessionIds.contains(session.id), unread: menuUnread(for: session.id), automaticFolder: automaticMenuFolder(for: session.id), hasCustomIcon: sidebarIcons.icon(for: session.id) != nil),
                    actions: menuActions
                )
                .equatable()
            })
            .onDrag { sidebarDrag(session.id) }
            .onDrop(of: group.folderId == nil ? [] : SidebarDroppedFiles.types,
                    isTargeted: group.folderId.map { sidebarTarget($0) }) { providers in
                guard let fid = group.folderId else { return false }
                return acceptFolderDrop(providers, folder: fid)
            }
        )
    }

    // MARK: - [T-sidebar-session-collapse] Tucked-sessions strip

    /// One row that stands in for every session the user individually tucked
    /// away inside this group.
    ///
    /// Deliberately a LIST ROW (not a section header, not an overlay): it has
    /// to sit inside the expanded card, welded directly under the group card,
    /// and only row-to-row adjacency is 0pt on every platform — the same
    /// reason the folder card itself is a row (see `stackListBody`).
    ///
    /// Position is fixed at the TOP of the group's members, above every shown
    /// row, so collapsing or expanding it never reorders what the user is
    /// looking at below (the compact mockup's whole point).
    private func collapseStrip(_ group: SidebarGroup) -> some View {
        HStack(spacing: 8) {
            Image(systemName: "rectangle.compress.vertical")
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(Color(UIColor.tertiaryLabel))
            // Interpolation form on purpose (`Text("\(count) collapsed chats")`)
            // so the catalog key is the "%lld collapsed chats" entry. A plain
            // String here would bypass localization entirely — the mistake that
            // shipped raw English into the storage settings page.
            Group {
                if group.collapseStripExpanded {
                    Text("Collapse \(group.collapsedIds.count) chats")
                } else {
                    Text("\(group.collapsedIds.count) collapsed chats")
                }
            }
            .font(.system(size: 14))
            .foregroundStyle(Color(UIColor.secondaryLabel))
            .lineLimit(1)

            Spacer(minLength: 4)

            // While tucked, these rows' own badges are off screen — the strip
            // is their ONLY state surface, so it carries the same symbols the
            // rows use. Order: running, paused (fresh corner badge), unread.
            HStack(spacing: 5) {
                if !group.collapseStripExpanded {
                    WaitingAskBadge(members: group.collapsedIds)
                }
                if group.collapsedAnyActive {
                    Circle().fill(Color.green).frame(width: 7, height: 7)
                }
                if group.collapsedAnyPaused {
                    Image(systemName: "exclamationmark.circle.fill")
                        .font(.system(size: 12))
                        .foregroundStyle(.orange)
                }
                if group.collapsedAnyUnread {
                    Circle().fill(Color.red).frame(width: 7, height: 7)
                }
            }

            Image(systemName: "chevron.down")
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(Color(UIColor.tertiaryLabel))
                .rotationEffect(.degrees(group.collapseStripExpanded ? 0 : -90))
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 9)
        .background(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(Color(UIColor.tertiarySystemFill))
        )
        .padding(.horizontal, 12)
        .padding(.vertical, 3)
        .contentShape(Rectangle())
        .onTapGesture { toggleCollapseStrip(group.folderId) }
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.isButton)
    }

    private func erasedCollapseStrip(_ group: SidebarGroup) -> AnyView {
        AnyView(
            collapseStrip(group)
                .listRowInsets(EdgeInsets())
                .listRowSeparator(.hidden)
                // `middle`: the strip is a segment of the expanded card, so it
                // paints the side walls and lets the header/members supply the
                // corners — same tiling the member rows use.
                // `isLast: ids.isEmpty` — when every member is tucked the
                // strip is the card's LAST segment and has to supply the bottom
                // corners; with members below it, it must not.
                .listRowBackground(FolderMemberRowBackground(isLast: group.ids.isEmpty))
                .modifier(SelectionDisabledIfAvailable())
        )
    }

    /// Open/close ONE group's tucked strip. No scroll correction on purpose:
    /// the strip does not move when its members appear (they are inserted
    /// right below it, above the shown rows), so there is nothing to anchor.
    private func toggleCollapseStrip(_ folderId: String?) {
        guard let folderId else { return }
        withAnimation(.easeInOut(duration: 0.22)) {
            if expandedCollapseStripGroupIds.contains(folderId) {
                expandedCollapseStripGroupIds.remove(folderId)
            } else {
                expandedCollapseStripGroupIds.insert(folderId)
            }
        }
    }

    /// Tuck one session into (or pull it back out of) its group's strip.
    /// Persisted immediately: this is arrangement the user made by hand, so a
    /// relaunch must not undo it (unlike the strip's own open state).
    private func toggleSessionCollapse(_ sessionId: String) {
        withAnimation(.easeInOut(duration: 0.22)) {
            if collapsedSessionIds.contains(sessionId) {
                collapsedSessionIds.remove(sessionId)
            } else {
                collapsedSessionIds.insert(sessionId)
            }
        }
        UserDefaults.standard.set(Array(collapsedSessionIds), forKey: "collapsedSessionIds")
    }

    /// The folder card row, erased — four modifiers plus a custom modifier that
    /// would otherwise ride along in the same nest as everything else.
    private func erasedFolderSectionHeader(_ group: SidebarGroup,
                                           scrollProxy: ScrollViewProxy?) -> AnyView {
        AnyView(
            folderSectionHeader(group, scrollProxy: scrollProxy)
                .listRowInsets(EdgeInsets())
                .listRowSeparator(.hidden)
                .listRowBackground(Color.clear)
                .modifier(SelectionDisabledIfAvailable())
        )
    }

    private static func recentMirrorSelection(_ selection: Binding<String?>) -> Binding<String?> {
        Binding(get: { selection.wrappedValue },
                set: { rowId in selection.wrappedValue = rowId.map(UnreadPartition.sessionId(ofRow:)) })
    }

    private func recentSectionOutput(for list: [ChatSession]) -> UnreadPartition.Output {
        let candidates = list.filter { !$0.isChild && !Self.isNewSessionId($0.id) }
        let inputs = candidates.map {
            UnreadPartition.Session(id: $0.id, updatedAt: $0.updatedAt.timeIntervalSince1970,
                                    isPinned: $0.isPinned, folderId: $0.folderId, isChild: $0.isChild)
        }
        let folderInputs = folders.map { UnreadPartition.Folder(id: $0.id, name: $0.name) }
        let unread = recentSection.snapshot.unread.mapValues(\.timeIntervalSince1970)
        let activeAt = recentSection.snapshot.activeAt.mapValues(\.timeIntervalSince1970)
        let running = recentSection.snapshot.running
            .union(runningSessionIds).union(sidebarActivityTracker.resolvedActiveSessionIds)
            .union(sidebarJobRegistry.parentsWithActiveChildren)
        let folderIdsWithSessions = Set(inputs.compactMap(\.folderId))
        let visibleFolders = folderInputs.filter { folderIdsWithSessions.contains($0.id) }
        let groupCardCount = isSearching ? visibleFolders.count : folders.count
        let pinnedCount = inputs.filter { session in
            session.isPinned && !(session.folderId.map(folderIdsWithSessions.contains) ?? false)
        }.count
        if !isSearching && !isSelecting {
            recentSection.reportAboveFold(pinned: pinnedCount, groups: groupCardCount)
        }
        return UnreadPartition.partitionRecent(
            sessions: inputs, folders: folderInputs, unread: unread, activeAt: activeAt,
            running: running, searchActive: isSearching, enabled: recentSection.isEnabled,
            maxVisible: recentSection.maxVisible, collapsed: recentSection.isCollapsed,
            showAll: recentSection.showAll, aboveFoldCount: recentSection.snapshot.aboveFold)
    }

    private func recentMirrorRow(_ session: ChatSession, rowId: String,
                                 source: UnreadPartition.Source, isRead: Bool,
                                 useNavigationLinks: Bool) -> AnyView {
        let row = SessionRow(
            session: session,
            isHighlighted: isSessionHighlighted(session.id),
            isActive: sessionIsRunning(session.id),
            isSuspended: sidebarConcurrencyManager.isSuspended(session.id),
            sidebarSource: source,
            iconRevision: sidebarIcons.revision(for: session.id)).equatable()
            .overlay { UnreadFlashBackground(sessionId: session.id) }
            .opacity(isRead ? 0.55 : 1)
            .contextMenu(menuItems: {
                SessionContextMenu(
                    key: MenuKey(sid: session.id, pinned: session.isPinned, title: session.title,
                                 filed: session.isFiled,
                                 collapsed: session.isFiled && collapsedSessionIds.contains(session.id),
                                 unread: menuUnread(for: session.id), automaticFolder: automaticMenuFolder(for: session.id),
                                 hasCustomIcon: sidebarIcons.icon(for: session.id) != nil),
                    actions: menuActions)
                .equatable()
            })
            .onDrag { sidebarDrag(session.id) }
        if useNavigationLinks {
            return AnyView(
                row.background(NavigationLink(value: session.id) { EmptyView() }.opacity(0))
                    .id(rowId)
                    .tag(rowId)
                    .listRowInsets(EdgeInsets())
                    .listRowSeparator(.hidden)
                    .listRowBackground(Color(.systemBackground))
                    .modifier(SelectionDisabledIfAvailable()))
        }
        return AnyView(
            row.id(rowId)
                .contentShape(Rectangle())
                .onTapGesture { openSession(session.id) }
                .listRowInsets(EdgeInsets())
                .listRowSeparator(.hidden)
                .listRowBackground(Color(.systemBackground)))
    }

    @ViewBuilder
    private func recentSectionRows(for list: [ChatSession], useNavigationLinks: Bool) -> some View {
        let _ = recentSection.setListSuppressed(isSearching || isSelecting)
        let output = recentSectionOutput(for: list)
        Section {
            if !isSelecting, let section = output.section {
                    HStack(spacing: 6) {
                        Button { recentSection.toggleCollapsed() } label: {
                            HStack(spacing: 6) {
                                Text("Recent")
                                    .font(.subheadline.weight(.semibold))
                                    .foregroundStyle(Color(UIColor.secondaryLabel))
                                if section.totalUnread > 0 {
                                    Text("\(section.totalUnread)")
                                        .font(.system(size: 11, weight: .bold).monospacedDigit())
                                        .foregroundStyle(.white)
                                        .padding(.horizontal, 5).frame(minWidth: 16, minHeight: 16)
                                        .background(Capsule().fill(Color.red))
                                }
                                Image(systemName: "chevron.down")
                                    .font(.system(size: 11, weight: .semibold))
                                    .rotationEffect(.degrees(section.collapsed ? -90 : 0))
                                Spacer(minLength: 0)
                            }
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .modifier(SelectionDisabledIfAvailable())
                        if section.totalUnread > 0 {
                            Button("Mark All as Read") {
                                recentSection.markAllRead {
                                    Set([AIChatViewModel.activeSessionId].compactMap { $0 })
                                }
                            }
                            .font(.subheadline.weight(.medium))
                            .buttonStyle(.borderless)
                            .modifier(SelectionDisabledIfAvailable())
                        }
                    }
                    .padding(.horizontal, 16).padding(.top, 10).padding(.bottom, 4)
                    .listRowInsets(EdgeInsets()).listRowSeparator(.hidden).listRowBackground(Color.clear)
                    if !section.collapsed {
                        ForEach(section.rows, id: \.rowId) { mirror in
                            if let session = sessionForRow(mirror.id) {
                                recentMirrorRow(session, rowId: mirror.rowId, source: mirror.source,
                                                isRead: mirror.isRead, useNavigationLinks: useNavigationLinks)
                            }
                        }
                        if section.hiddenCount > 0 {
                            Button {
                                recentSection.expandAll()
                            } label: {
                                Label("Show \(section.hiddenCount) More", systemImage: "chevron.down")
                                    .font(.system(size: 14, weight: .medium))
                                    .foregroundStyle(Color.accentColor)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .padding(.horizontal, 16).padding(.vertical, 10)
                            }
                            .buttonStyle(.plain)
                            .listRowInsets(EdgeInsets()).listRowSeparator(.hidden).listRowBackground(Color.clear)
                            .modifier(SelectionDisabledIfAvailable())
                        }
                    }
                }
        } header: {
            EmptyView()
        }
        .modifier(UnreadSectionAnimation(section: output.section))
    }

    private var stackList: some View {
        ScrollViewReader { scrollProxy in
        stackListBody(scrollProxy: scrollProxy)
    }
    }

    /// The list itself. Split from `stackList` so the outer chrome chain
    /// (`safeAreaInset` → `ignoresSafeArea` → `navigationBarTitleDisplayMode` →
    /// `toolbar`) is instantiated separately from the list's own generic tree
    /// rather than wrapping it.
    private func stackListBody(scrollProxy: ScrollViewProxy) -> AnyView {
        AnyView(
        List {
            // [T-ios-session-list-equatable-jank] id-list projection — see splitList.
            let groups = groupedSessionIDs(filteredSessions)
            recentSectionRows(for: filteredSessions, useNavigationLinks: false)
            // [T-ios-foreach-lazyedits-dup-guard] Record the identity sequence
            // ForEach is about to diff. DEBUG-only, transition-gated, and the
            // result is discarded so the ViewBuilder's shape is unchanged.
            #if DEBUG
            let _ = SidebarIdentityTracer.note(groups, site: "sidebar")
            #endif
            ForEach(Array(groups.enumerated()), id: \.element.id) { index, group in
                Section {
                    // Folder card as the section's FIRST ROW, not its header:
                    // plain-List headers carry platform-specific chrome
                    // (spacing/padding differ between iPhone, iPad sidebar and
                    // Catalyst), which visibly detached the card from its
                    // member rows on iPad/macOS. Row-to-row adjacency is a
                    // guaranteed 0pt on every platform, so the container
                    // segments actually weld. (Cost: the card no longer pins
                    // while its members scroll — acceptable, accordion keeps
                    // sections short.)
                    if group.folderId != nil, !isSelecting {
                        erasedFolderSectionHeader(group, scrollProxy: scrollProxy)
                    }
                    // [T-sidebar-session-collapse] The tucked-sessions strip:
                    // one row directly under the group card, above every member
                    // row. Group-scoped, so date buckets never get one.
                    if !group.collapsedIds.isEmpty, !group.isCollapsed, !isSelecting {
                        erasedCollapseStrip(group)
                    }
                    ForEach(group.ids, id: \.self) { sessionId in
                        // [T-ios-session-list-equatable-jank] Resolve via the
                        // @State cache (sessionForRow), NOT a captured
                        // [String:ChatSession] — see sessionsByIdCache.
                        if let session = sessionForRow(sessionId) {
                        if isSelecting {
                            selectableRow(session)
                                .id("select-\(session.id)")
                                .listRowInsets(EdgeInsets())
                        } else {
                            // [T-ios15-nav-pop] iOS 15: entering a session must
                            // NOT depend on the per-row NavigationLink state —
                            // the iOS 15 NavigationView drops that state whenever
                            // the session list refreshes (any other session
                            // finishing output re-renders the list) and pops the
                            // open chat back to the root. Route the tap into
                            // `openSession` → `commitNavigationPath` instead: the
                            // root-level hidden isActive link (iOS15Compat
                            // NavigationStack) performs the push and is untouched
                            // by list refreshes. The row's background
                            // NavigationLink(value:) stays for split/iPad and
                            // never fires on the compact path (empty label).
                            erasedSessionRow(session, group: group)
                                .contentShape(Rectangle())
                                .onTapGesture { openSession(session.id) }
                        }
                        }  // if let session
                    }
                    if !group.isCollapsed, let fid = group.folderId, group.hiddenByPage > 0 {
                        folderPageButton(fid, showing: group.pagesShown, remaining: group.hiddenByPage)
                    }
                } header: {
                    // Folder groups render their card as the section's first
                    // ROW (above); the header slot serves the date buckets,
                    // the select-mode select-all, and — on the first folder
                    // group only — the "Groups" divider label.
                    if group.folderId == nil || isSelecting {
                        sectionHeader(index: index, group: group)
                    } else if group.showsGroupsHeader {
                        Text("Groups")
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(Color(UIColor.secondaryLabel))
                            .textCase(nil)
                    }
                }
            }

        }
        .listStyle(.plain)
        .background(UnreadListProbe().allowsHitTesting(false))
        #if DEBUG
        // TEMPORARY scroll-phase markers to bracket the jitter window in the
        // log. Pair with the [ROWH] probe: a [ROWH] line appearing during
        // `decelerating`/`idle` = a self-size correction mid/post-scroll =
        // the visible jump. Remove with the probe. (iOS 18+ only.)
        .modifier(ScrollPhaseProbe())
        #endif
        .opacity(didInitialLoad ? 1 : 0)
        .allowsHitTesting(didInitialLoad)
        .accessibilityHidden(!didInitialLoad)
        .overlay {
            if !didInitialLoad {
                ProgressView().progressViewStyle(.circular).padding(20)
            }
        }
        .overlay { if didInitialLoad, filteredSessions.isEmpty, !isSearching { emptyState } }
        .overlay(alignment: .top) { folderMiniBarOverlay(scrollProxy) }
        .safeAreaInset(edge: .bottom) { if isSelecting { selectionToolbar } else { fabRow } }
        // [T-home-fab-keyboard-inset] Mirror of the voice panel's structural
        // immunity (604a9947 / T-voice-bg-fg-gap): with the inline search bar
        // closed, nothing down here accepts text — any keyboard inset reaching
        // this list is a stale/zombie one (stranded responder, interrupted
        // bg-snapshot dismiss) and must not push the New/Search FABs up. With
        // the search bar open its TextField legitimately rises with the
        // keyboard, so normal avoidance is restored.
        .ignoresSafeArea(.keyboard, edges: showSearchBar ? [] : .bottom)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar { sidebarToolbarContent }
        // [T-navbar-no-clip] 放开导航栏裁剪，否则设置键/终端键的投影会被
        // 栏的下边界切掉，断面看起来就是一条很直的横线。
        .background(NavBarNoClipBackground().frame(width: 0, height: 0))
        )
    }

    /// Selection-bound List for split (iPad) layout.
    /// ScrollViewReader: same mini-bar jump wiring as stackList.
    private var splitList: some View {
        ScrollViewReader { scrollProxy in
        List(selection: Self.recentMirrorSelection($selectedSessionId)) {
            // [T-ios-session-list-equatable-jank] Diff a (label, ids) projection
            // so SwiftUI compares a [String] id list, not a [ChatSession] value
            // array. Rows resolve the model via displaySessionsById.
            let groups = groupedSessionIDs(displaySessions)
            recentSectionRows(for: displaySessions, useNavigationLinks: true)
            // [T-ios-foreach-lazyedits-dup-guard] See the sidebar list above.
            #if DEBUG
            let _ = SidebarIdentityTracer.note(groups, site: "selection")
            #endif
            ForEach(Array(groups.enumerated()), id: \.element.id) { index, group in
                Section {
                    // Folder card as first row — see the sidebar list's
                    // comment: plain-List headers carry platform-specific
                    // chrome and detached the card from its members on
                    // iPad/macOS; row adjacency welds on every platform.
                    if group.folderId != nil, !isSelecting {
                        folderSectionHeader(group, scrollProxy: scrollProxy)
                            .listRowInsets(EdgeInsets())
                            .listRowSeparator(.hidden)
                            .listRowBackground(Color.clear)
                            .modifier(SelectionDisabledIfAvailable())
                    }
                    if !group.collapsedIds.isEmpty, !group.isCollapsed, !isSelecting {
                        erasedCollapseStrip(group)
                    }
                    ForEach(group.ids, id: \.self) { sessionId in
                        // [T-ios-session-list-equatable-jank] Resolve via the
                        // @State cache (sessionForRow), NOT a captured
                        // [String:ChatSession] — see sessionsByIdCache.
                        if let session = sessionForRow(sessionId) {
                        if isSelecting {
                            selectableRow(session)
                                .id("select-\(session.id)")
                                .listRowInsets(EdgeInsets())
                        } else {
                            SessionRow(
                                session: session,
                                isHighlighted: isSessionHighlighted(session.id),
                                // [T-ios-ipad-sidebar-running-indicator-stale]
                                // Pass running/suspended as VALUES so a flip
                                // changes the SessionRow value → body re-evals
                                // in place (same identity, no cell rebuild).
                                isActive: sessionIsRunning(session.id),
                                isSuspended: sidebarConcurrencyManager.isSuspended(session.id),
                                highlightQuery: isSearching ? searchText : nil,
                                matchSnippet: isSearching ? searchMatchSnippets[session.id] : nil,
                                iconSessionId: Self.isNewSessionId(session.id) ? newSessionRealId : session.id,
                                iconRevision: sidebarIcons.revision(for: Self.isNewSessionId(session.id) ? (newSessionRealId ?? session.id) : session.id)
                            )
                                // [T-ios-session-list-equatable-jank] Gate
                                // parent-driven re-eval on SessionRow's cheap
                                // custom == (rendered fields only), so a
                                // transaction flush from unrelated ContentView
                                // state churn doesn't deep-compare ChatSession.
                                .equatable()
                                // Entry D: long-press then move = drag the
                                // session id (never the ChatSession value —
                                // same id-only discipline as the list
                                // projection and the menu's value-semantics
                                // constraint). The SYSTEM arbitrates against
                                // .contextMenu on the same press: hold still →
                                // menu, hold then move → drag. Do not replace
                                // with a hand-rolled gesture sequence — the
                                // gesture layer is where system gestures are
                                // beaten (see the WebView sheet-dismiss fix).
                                .overlay {
                                    if regeneratingTitleSessionId == session.id {
                                        ZStack {
                                            Color(.systemBackground).opacity(0.7)
                                            ProgressView()
                                        }
                                    }
                                }
                                // [T-ios-selected-session-contextmenu] Attach the
                                // contextMenu to the row CONTENT, not to the list-row
                                // modifier chain. On iPadOS / macOS this List uses
                                // `List(selection:)` + `.tag()`; the currently-selected
                                // row's selection gesture swallows the long-press (iPad)
                                // / right-click (mac), so a contextMenu placed at the
                                // list-row level never fires for the open session
                                // (GH#30). Binding it to the SessionRow view
                                // itself puts it below the selection layer, so it
                                // triggers on every row regardless of selection state.
                                // iPhone uses `stackList` (no selection:) and is
                                // unaffected.
                                .contextMenu (menuItems: {
                                    // [T-ios-ipad-new-session-contextmenu-broken / GH#30]
                                    // The selected new-chat row keeps the DRAFT id as its
                                    // tag even after the user sends a message and the
                                    // session is persisted (displaySessions swaps in a
                                    // proxy with realSession data under the draft id, so
                                    // List(selection:) stays matched). The old guard
                                    // `if !isNewSessionId(session.id)` then suppressed the
                                    // context menu for that row forever — until the user
                                    // switched away and the id resolved to the real one.
                                    // Fix: a draft row that has already been persisted
                                    // (newSessionRealId != nil) is a real, operable
                                    // session — surface the menu, targeting the REAL id.
                                    // Only a truly empty, never-sent draft (no realId)
                                    // still has no menu.
                                    // [T-ios-crash-contextmenu-uaf] Value-only menu, no closure.
                                    let menuSid = Self.isNewSessionId(session.id)
                                        ? newSessionRealId
                                        : session.id
                                    if let menuSid {
                                        SessionContextMenu(
                                            key: MenuKey(sid: menuSid, pinned: session.isPinned, title: session.title, filed: session.isFiled, collapsed: session.isFiled && collapsedSessionIds.contains(menuSid), unread: menuUnread(for: menuSid), automaticFolder: automaticMenuFolder(for: menuSid), hasCustomIcon: sidebarIcons.icon(for: menuSid) != nil),
                                            actions: menuActions
                                        )
                                        .equatable()
                                    }
                                })
                                .onDrag { sidebarDrag(Self.isNewSessionId(session.id) ? (newSessionRealId ?? "") : session.id) }
                                .onDrop(of: group.folderId == nil ? [] : SidebarDroppedFiles.types,
                                        isTargeted: group.folderId.map { sidebarTarget($0) }) { providers in
                                    guard let fid = group.folderId else { return false }
                                    return acceptFolderDrop(providers, folder: fid)
                                }
                                .tag(session.id)
                                .listRowInsets(EdgeInsets())
                                .listRowSeparator(.hidden)
                                .listRowBackground(
                                    ZStack {
                                        if group.folderId != nil {
                                            let isLast = sessionId == group.ids.last
                                            FolderMemberRowBackground(isLast: isLast)
                                            // Flush selection band inside the group;
                                            // the last member's band takes the
                                            // container's bottom radii so it stays
                                            // wrapped by the corners.
                                            if isSessionHighlighted(session.id) {
                                                UnevenRoundedRectangle(
                                                    topLeadingRadius: 0,
                                                    bottomLeadingRadius: isLast ? 16 : 0,
                                                    bottomTrailingRadius: isLast ? 16 : 0,
                                                    topTrailingRadius: 0,
                                                    style: .continuous
                                                )
                                                .fill(Color(red: 183/255.0, green: 175/255.0, blue: 150/255.0).opacity(0.3))
                                                .padding(.horizontal, 6)
                                                .padding(.bottom, isLast ? 4 : 0)
                                            }
                                        } else {
                                            RoundedRectangle(cornerRadius: 10, style: .continuous)
                                                .fill(isSessionHighlighted(session.id)
                                                      ? Color(red: 183/255.0, green: 175/255.0, blue: 150/255.0).opacity(0.3)
                                                      : Color.clear)
                                                .padding(.horizontal, 6)
                                                .padding(.vertical, 2)
                                        }
                                    }
                                )
                        }
                        }  // if let session
                    }
                    if !group.isCollapsed, let fid = group.folderId, group.hiddenByPage > 0 {
                        folderPageButton(fid, showing: group.pagesShown, remaining: group.hiddenByPage)
                    }
                } header: {
                    // Folder groups render their card as the section's first
                    // ROW (above); the header slot serves the date buckets,
                    // the select-mode select-all, and — on the first folder
                    // group only — the "Groups" divider label.
                    if group.folderId == nil || isSelecting {
                        sectionHeader(index: index, group: group)
                    } else if group.showsGroupsHeader {
                        Text("Groups")
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(Color(UIColor.secondaryLabel))
                            .textCase(nil)
                    }
                }
            }

        }
        .listStyle(.plain)
        .background(UnreadListProbe().allowsHitTesting(false))
        // [T-macos27-liquid-glass-navbar] See MacOS27GlassWorkaround. Applied to
        // the Mac sidebar List only; the iPhone compact list (the other branch
        // of sessionList) is unaffected and does not get it.
        .modifier(MacOS27OpaqueNavigationBar(background: Material.bar))
        .opacity(didInitialLoad ? 1 : 0)
        .allowsHitTesting(didInitialLoad)
        .accessibilityHidden(!didInitialLoad)
        .overlay {
            if !didInitialLoad {
                ProgressView().progressViewStyle(.circular).padding(20)
            }
        }
        .overlay { if didInitialLoad, displaySessions.isEmpty, !isSearching { emptyState } }
        .overlay(alignment: .top) { folderMiniBarOverlay(scrollProxy) }
        .safeAreaInset(edge: .bottom) { if isSelecting { selectionToolbar } else { fabRow } }
        // [T-home-fab-keyboard-inset] Same structural immunity as the compact
        // list above — see that call site for the full rationale. On iPad the
        // sidebar column never hosts a keyboard unless the inline search bar
        // is open (the chat column's composer avoidance is its own subtree).
        .ignoresSafeArea(.keyboard, edges: showSearchBar ? [] : .bottom)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar { sidebarToolbarContent }
        }
    }
    // MARK: - Sidebar Toolbar

    /// Refresh cadence for the sidebar migration subtitle, in seconds.
    private static let migrationSubtitleRefreshInterval: UInt64 = 5

    /// [T-ios-migration-timer-sessionlist-uaf-crash] Self-cancelling refresh loop
    /// for `migrationSubtitle`, driven by `.task` on the identity-stable sidebar
    /// Group. Replaces the process-lived `Timer.publish().autoconnect()` +
    /// `.onReceive` that AttributeGraph could tear down mid-transaction (UAF).
    ///
    /// SwiftUI cancels this Task when the Group's identity ends, so the loop stops
    /// cleanly with no dangling subscription. It parks (no refresh, cheap poll)
    /// while the app is backgrounded — the crash reproduced with the app in the
    /// background, and a hidden sidebar has nothing to display anyway.
    @MainActor
    private func migrationSubtitleLoop() async {
        // Mirror the old `.onAppear { refreshMigrationSubtitle() }`: refresh once
        // immediately so the subtitle is correct as soon as the sidebar appears.
        refreshMigrationSubtitle()
        while !Task.isCancelled {
            do {
                try await Task.sleep(nanoseconds: Self.migrationSubtitleRefreshInterval * 1_000_000_000)
            } catch {
                return  // cancelled during sleep
            }
            // Skip the refresh while backgrounded; keep looping so it resumes on
            // return to foreground without needing a separate scene-phase wake.
            // Read the process-level flag (kept current by the scenePhase observer)
            // rather than the `@Environment(\.scenePhase)` captured in this `.task`
            // closure's `self` snapshot, which would be stale.
            let backgrounded: Bool
            if #available(iOS 17.0, *) {
                backgrounded = SyncCore.shared.isAppInBackground
            } else {
                backgrounded = false
            }
            if !backgrounded {
                refreshMigrationSubtitle()
            }
        }
    }

    private func refreshMigrationSubtitle() {
        guard #available(iOS 17.0, *), SyncV2Bootstrap.isEnabled else {
            if migrationSubtitle != nil { migrationSubtitle = nil }
            return
        }
        Task { @MainActor in
            // Engine reports paused first regardless of dirty queue.
            if SyncCore.shared.pausedUntil != nil {
                if migrationSubtitle != .paused { migrationSubtitle = .paused }
                return
            }
            let counts = await ChatStore.shared.countDirtyRecords()
            let byType = Self.formatV2DirtyByType(counts.byType)
            let engineUp = SyncCore.shared.isRunning
            // Engine down but dirty queue is non-empty → stalled, not
            // syncing. The rotating icon would lie about progress.
            if !engineUp, !byType.isEmpty {
                if migrationSubtitle != .waiting { migrationSubtitle = .waiting }
                return
            }
            if let summary = await MigrationEngine.shared.progressSummary() {
                let pct = summary.pushTotal > 0 ? Int(Double(summary.pushDone) * 100.0 / Double(summary.pushTotal)) : 0
                let next: SyncSubtitleState = engineUp
                    ? .migrating(percent: pct, byType: byType)
                    : .waiting
                if migrationSubtitle != next { migrationSubtitle = next }
                return
            }
            if !byType.isEmpty {
                let next: SyncSubtitleState = engineUp ? .syncing(byType: byType) : .waiting
                if migrationSubtitle != next { migrationSubtitle = next }
            } else {
                // No active sync work — hide the subtitle entirely so the
                // "Minis" title sits at its normal size.
                if migrationSubtitle != nil { migrationSubtitle = nil }
            }
        }
    }

    /// Map v2 dirty-by-type counts → display capsules. Only types with
    /// dirty>0 are returned, sorted by count desc, top 3.
    private static func formatV2DirtyByType(_ byType: [String: Int]) -> [(label: String, count: Int)] {
        let labels: [String: String] = [
            "SessionV2": "Ses",
            "MessageV2": "Msg",
            "SessionFileV2": "Fil",
            "CompactMarkerV2": "Cmp",
            "ProviderConfigV2": "Prv",
            "EnvVarV2": "Env",
            "SyncDeviceV2": "Dev",
            "SkillV2": "Skl",
        ]
        return byType
            .compactMap { (k, v) -> (String, Int)? in
                guard v > 0, let label = labels[k] else { return nil }
                return (label, v)
            }
            .sorted { $0.1 > $1.1 }
            .prefix(3)
            .map { (label: $0.0, count: $0.1) }
    }

    /// Tiny indicator next to the "Minis" title showing the sync state.
    @ViewBuilder
    private func titleSyncIndicator(for state: SyncSubtitleState?) -> some View {
        switch state {
        case .none, .upToDate:
            Image(systemName: "checkmark.circle.fill")
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(.green)
        case .paused:
            Image(systemName: "pause.circle.fill")
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(.orange)
        case .migrating, .syncing:
            PulseRotateIcon()
        case .waiting:
            Image(systemName: "clock")
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(.secondary)
        }
    }

    @ViewBuilder
    private func syncSubtitleView(_ state: SyncSubtitleState) -> some View {
        HStack(spacing: 5) {
            switch state {
            case .paused:
                Image(systemName: "pause.circle.fill")
                    .font(.system(size: 9, weight: .semibold))
                    .foregroundStyle(.secondary)
                Text("Sync paused")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            case .migrating(let pct, let byType):
                Image(systemName: "arrow.triangle.2.circlepath")
                    .font(.system(size: 9, weight: .semibold))
                    .foregroundStyle(.secondary)
                Text("\(pct)%")
                    .font(.caption2.weight(.semibold).monospacedDigit())
                    .foregroundStyle(.secondary)
                ForEach(byType.indices, id: \.self) { i in
                    syncTypeChip(label: byType[i].label, count: byType[i].count)
                }
            case .syncing(let byType):
                Image(systemName: "arrow.triangle.2.circlepath")
                    .font(.system(size: 9, weight: .semibold))
                    .foregroundStyle(.secondary)
                ForEach(byType.indices, id: \.self) { i in
                    syncTypeChip(label: byType[i].label, count: byType[i].count)
                }
            case .upToDate:
                Image(systemName: "checkmark.circle.fill")
                    .font(.system(size: 8, weight: .bold))
                    .foregroundStyle(.green)
                Text("Up to date")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            case .waiting:
                Image(systemName: "clock")
                    .font(.system(size: 9, weight: .semibold))
                    .foregroundStyle(.secondary)
                Text("Waiting")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
        }
        .lineLimit(1)
        .padding(.horizontal, 8)
        .padding(.vertical, 3)
        .background(Color.secondary.opacity(0.12), in: Capsule())
    }

    @ViewBuilder
    private func syncTypeChip(label: String, count: Int) -> some View {
        HStack(spacing: 3) {
            Text(label)
                .font(.system(size: 9, weight: .semibold))
                .foregroundStyle(.secondary)
            Text(formatCompact(count))
                .font(.caption2.monospacedDigit())
                .foregroundStyle(.secondary)
        }
    }

    /// Compact integer formatting: 89,401 → "89k", 1,234 → "1.2k", 740 → "740".
    private func formatCompact(_ n: Int) -> String {
        if n < 1000 { return "\(n)" }
        if n < 10_000 {
            let v = Double(n) / 1000.0
            return String(format: "%.1fk", v)
        }
        return "\(n / 1000)k"
    }

    // [T-floating-circle-toolbar] 位图 TerminalCircle 已停用：导航栏右侧改成
    // 系统符号 + 白底圆钮（见 ToolbarItem 里的注释）。资源文件留在 bundle 里，
    // 不影响体积和渲染；这里原先的 24pt 预缩放 UIImage 一并删除，避免留下
    // 没人引用的私有属性。


    @ToolbarContentBuilder
    private var sidebarToolbarContent: some ToolbarContent {
        ToolbarItem(placement: .principal) {
            if isSelecting {
                // [T-ios-ipad-sidebar-title-offcentre] Same width claim as the
                // idle title below — this label is LONGER ("Select Sessions"
                // vs a short SOUL name) and shares the bar with Cancel and
                // Select All, so the narrow sidebar column squeezes it harder.
                Text(selectedIds.isEmpty ? "Select Sessions" : "\(selectedIds.count) Selected")
                    .font(.headline)
                    .lineLimit(1)
                    .minimumScaleFactor(0.85)
                    .frame(maxWidth: .infinity, alignment: .center)
            } else {
                let canOpenSync: Bool = {
                    if #available(iOS 17.0, *) { return SyncV2Bootstrap.isEnabled }
                    return false
                }()
                // Title text comes from SOUL.md (falls back to "Minis"). The
                // leading sync indicator floats as an overlay so it doesn't
                // take layout space — title stays perfectly centered in the
                // navigation bar regardless of whether the indicator is visible.
                // When iCloud sync isn't enabled the title is a plain Text;
                // wrapping it in a `.disabled` Button would drain SwiftUI's
                // default disabled-button tint into the label and render the
                // SOUL name grey, which read as a styling bug rather than the
                // intended "no sync detail to open" state.
                // [T-ios-soul-name-sidebar-stale] The `.onReceive(soulMdChanged)`
                // that refreshes `soulName` used to live HERE. It was moved to the
                // stable `sessionList(useNavigationLinks:)` body for the SAME reason
                // the migration timer was (see the T-ios-migration-timer note below):
                // this toolbar principal item rebuilds on every canOpenSync /
                // soulName / migrationSubtitle / isSelecting change, so a sink
                // attached here gets torn down and re-created constantly and can
                // drop a .soulMdChanged notification that arrives during the gap.
                // This Text now only READS `soulName`.
                let titleLabel = Text(soulName)
                    .font(.system(size: 18.5, weight: .semibold))
                    .foregroundStyle(.primary)
                    // A custom SOUL name can be long, and the width claim below
                    // hands this label the whole column — without a limit a long
                    // name would wrap to two lines inside an inline bar or push
                    // under the buttons. One line, shrink a little, then ellipse.
                    .lineLimit(1)
                    .minimumScaleFactor(0.85)
                    .overlay(alignment: .leading) {
                        if canOpenSync {
                            Button {
                                activeToolSheet = .syncMigrationDetail
                            } label: {
                                titleSyncIndicator(for: migrationSubtitle)
                                    .contentShape(Rectangle())
                                    .padding(4)
                            }
                            .buttonStyle(.plain)
                            .offset(x: -27)
                        }
                    }
                // [T-ios-migration-timer-toolbar-uaf-crash] The migration-subtitle
                // refresh driver used to live HERE, on this `titleLabel` Text inside
                // the churny toolbar principal item. That item rebuilds whenever
                // canOpenSync / soulName / migrationSubtitle / isSelecting change, so
                // AttributeGraph repeatedly tore down the driver's sink — a
                // use-after-free release in the setBody transaction (EXC_BAD_ACCESS,
                // build 309). The driver now lives on the stable
                // `sessionList(useNavigationLinks:)` body (identity-stable across the
                // sidebar lifetime) as a `.task` async loop, not a Combine timer sink
                // (see migrationSubtitleLoop, T-ios-migration-timer-sessionlist-uaf-crash);
                // this Text only READS the `migrationSubtitle` @State.

                // [T-ios-ipad-sidebar-title-offcentre] Claim the width the bar
                // will give us and centre inside it, instead of letting the
                // item collapse to the title's intrinsic size.
                //
                // Why this is needed on iPad mini portrait specifically: at
                // 744pt the window clears `compactThreshold` (700), so the app
                // uses `splitLayout`. A NavigationSplitView lays each column's
                // bar out independently, so the principal item is centred
                // within the SIDEBAR column — 340pt at its minimum — not the
                // window. That column also carries the gear (leading) plus the
                // alarm and terminal-menu buttons (trailing), roughly 150pt of
                // chrome once margins are counted. UIKit resolves the squeeze
                // by yielding the centre and pinning the shrunken principal
                // item toward the leading side, which is the "title pushed to
                // the left" the report describes.
                //
                // `maxWidth: .infinity` makes the item take the space the bar
                // offers rather than only its text width, so `.center` then has
                // something to centre within; the title sits mid-column and the
                // sync dot keeps riding it as a zero-layout overlay. On wider
                // columns (iPad landscape, larger iPads) this is a no-op — the
                // item was already getting its full width there.
                Group {
                    if canOpenSync {
                        Button {
                            activeToolSheet = .syncMigrationDetail
                        } label: {
                            titleLabel
                        }
                        .buttonStyle(.plain)
                    } else {
                        titleLabel
                    }
                }
                .frame(maxWidth: .infinity, alignment: .center)
            }
        }
        ToolbarItem(placement: .topBarLeading) {
            if isSelecting {
                Button("Cancel") {
                    isSelecting = false
                    selectedIds.removeAll()
                }
            } else {
                Button {
                    activeToolSheet = .settings
                } label: {
                    // [T-floating-circle-toolbar] 和右侧终端、聊天页「…」同一颗
                    // 白底圆钮；图形用主文字色，不再是默认的蓝色 tint。
                    Image(systemName: "gear")
                        .font(.system(size: 16, weight: .medium))
                        .foregroundStyle(.primary)
                        .floatingCircleChrome()
                }
                .buttonStyle(.plain)
            }
        }
        ToolbarItem(placement: .topBarTrailing) {
            if isSelecting {
                Button(selectedIds.count == sessions.count ? "Deselect All" : "Select All") {
                    if selectedIds.count == sessions.count {
                        selectedIds.removeAll()
                    } else {
                        selectedIds = Set(sessions.map(\.id))
                    }
                }
            } else if hasAlarms {
                Button {
                    showAlarmList = true
                } label: {
                    Image(systemName: "alarm")
                        .font(.system(size: 15, weight: .medium))
                }
            }
        }
        ToolbarItem(placement: .topBarTrailing) {
            if !isSelecting {
                Menu {
                    Button {
                        showTerminal = true
                    } label: {
                        Label("Shell Terminal", systemImage: "terminal")
                    }
                    Button {
                        activeToolSheet = .rootfsManagement
                    } label: {
                        Label("Rootfs Management", systemImage: "externaldrive")
                    }
                    Divider()
                    Button {
                        activeToolSheet = .browser
                    } label: {
                        Label("Open Browser", systemImage: "globe")
                    }
                    Button {
                        activeToolSheet = .browserManagement
                    } label: {
                        Label("Browser Settings", systemImage: "globe.badge.chevron.backward")
                    }
                    #if DEBUG
                    Divider()
                    // [debug] Keep Screen Awake — disables auto-lock while the app
                    // is foregrounded. Tap toggles; a checkmark shows the current
                    // state. Memory-only (not persisted). DEBUG builds only.
                    Button {
                        keepScreenAwake.toggle()
                        IdleTimerLease.set(.debugMenu, held: keepScreenAwake, reason: "debug menu")
                    } label: {
                        Label("Keep Screen Awake", systemImage: keepScreenAwake ? "checkmark.circle.fill" : "sun.max")
                    }
                    #endif
                } label: {
                    // [T-toolbar-terminal-sf] 原来是位图 TerminalCircle：比左边
                    // 的齿轮粗一倍，图里还自带一圈黑环，并排放着一个轻一个重
                    // （用户 2026-10-26 反馈「设置图标和笑脸图标不搭」）。
                    // 换成系统符号后，线宽/光学尺寸由导航栏统一处理。
                    // [T-floating-circle-toolbar] 再包成和设置键一样的白底圆钮。
                    Image(systemName: "terminal")
                        .font(.system(size: 16, weight: .medium))
                        .foregroundStyle(.primary)
                        .floatingCircleChrome()
                }
                .buttonStyle(.plain)
            }
        }
    }

    // MARK: - Selection Helpers

    /// Whether a session row should be highlighted as selected.
    private func isSessionHighlighted(_ sessionId: String) -> Bool {
        if selectedSessionId == sessionId { return true }
        // Highlight the real session when a draft is selected and it has been persisted
        if let selId = selectedSessionId, Self.isNewSessionId(selId), sessionId == newSessionRealId { return true }
        return false
    }

    private func fetchAlarmsIfNeeded() {
        // AlarmOffloadBridge references AlarmKit types (AlarmMetadata).
        // On OS versions where AlarmKit doesn't exist (e.g. macOS 14),
        // merely referencing the class triggers Swift runtime type resolution
        // that crashes in swift_getTypeByMangledNameInContextImpl.
        // Use a helper that isolates the reference behind @available.
        //
        // [T-visionos-alarmkit-launch] @available alone is the condition the
        // 1.14(11) xrOS crash passed: visionOS reports a mapped iOS version
        // >= 26, so the check succeeds and the app enters AlarmKit-typed
        // Swift with no AlarmKit present. a52085dc2 added the class probe but
        // only wired it into the apple-alarm shell command; this call runs
        // on every launch, session change and foreground, so it is the more
        // likely origin of the report. Same probe, same order: OS version
        // first, then "does the framework actually exist".
        guard #available(iOS 26.0, *), alarmkit_is_usable() else { return }
        _fetchAlarmsImpl()
    }

    @available(iOS 26.0, *)
    private func _fetchAlarmsImpl() {
        AlarmOffloadBridge.listAlarms { arr, _ in
            DispatchQueue.main.async {
                hasAlarms = (arr?.count ?? 0) > 0
            }
        }
    }

    // MARK: - Navigation Helper

    /// Handle a "new chat" request (notification or Quick Action trigger).
    ///
    /// Contract: "land on a fresh new chat, never hijack an existing one."
    /// Concretely:
    ///
    ///   1. If any chat is currently open (real OR draft, on iPad detail
    ///      OR iPhone navigation stack), unwind back to the session list
    ///      root WITHOUT animation — animated transitions race the
    ///      subsequent `openSession()` and the new chat sometimes never
    ///      appears (push coalesced into the running pop).
    ///   2. Once the unwind has settled (NavigationStack path empty on
    ///      iPhone, `selectedSessionId == nil` on iPad), open the new
    ///      draft session.
    ///   3. AIChatView's onAppear then consumes any
    ///      `QuickActionRouter.pendingChatAction` (.startVoice / .openCamera)
    ///      so voice / camera fires *inside* the new chat — never inside
    ///      the previous one.
    private func handleNewChatRequest() {
        let newId = Self.makeNewSessionId()
        // Clear any stale flags left over from a prior quick-action
        // request that didn't run to completion (user backgrounded the
        // app, the pop-then-push dance got interrupted, etc).
        pendingNewChatAfterPop = false
        pendingNewChatTargetId = nil
        // If a workflow is mid-flight in ensuringHome, ContentView's
        // observers (`onChange(navigationPath)` / `onChange(selectedSessionId)`)
        // drive the home-then-open sequence. Otherwise this call came
        // from a non-quick-action source (in-app menu "New Chat") and
        // we just open directly.
        let workflowEnsuringHome: Bool = {
            if case .ensuringHome = QuickActionWorkflow.shared.state { return true }
            return false
        }()
        if workflowEnsuringHome {
            popToHomeForQuickAction()
            return
        }
        if isWideLayout {
            openSession(newId)
        } else {
            commitNavigationPath(NavigationPath([newId]))
            currentStackSessionId = newId
        }
    }

    /// Drive the quick-action workflow's `ensuringHome → pendingDispatch
    /// → waitingForChatMount` sequence. Pops whatever session is on top
    /// without animation; observers (see below) call `markHome` once
    /// the unwind is observable, and a separate observer for
    /// `pendingDispatch` opens the new session.
    private static func sessionNavigationReachedRoot() {
        // Driver calls only for this compact stack with an empty current path.
        // A static callback cannot retain an obsolete ContentView/StateObject.
        if case .ensuringHome = QuickActionWorkflow.shared.state {
            QuickActionWorkflow.shared.markHome()
        }
    }

    private func popToHomeForQuickAction() {
        // [T-ios-bg-nav-push-watchdog] A pop supersedes any push still held
        // back from the background — flushing it later would resurrect a
        // session the workflow just asked us to leave. Dropped before the
        // `alreadyHome` check so the early return can't strand it either.
        //
        // Popping itself is NOT deferred: it tears a screen down rather than
        // laying a new one out (so it doesn't carry the cost this gate exists
        // to keep out of the watchdog window), and the quick-action state
        // machine advances from the `onChange(of: navigationPath)` observer
        // this write triggers — holding it back would stall `markHome`.
        pendingBackgroundNavigation = nil
        if !isWideLayout { sessionNavigation.requestHome() }
        let alreadyHome = isWideLayout ? (selectedSessionId == nil)
            : (navigationPath.isEmpty && sessionNavigation.isAtRoot)
        if alreadyHome {
            // Same-runloop advance — no SwiftUI commit needed.
            QuickActionWorkflow.shared.markHome()
            return
        }
        var tx = Transaction()
        tx.disablesAnimations = true
        withTransaction(tx) {
            if isWideLayout {
                selectedSessionId = nil
            } else {
                navigationPath = NavigationPath()
                currentStackSessionId = nil
            }
        }
        // `onChange(navigationPath)` / `onChange(selectedSessionId)`
        // will fire next runloop with the empty state and call
        // `markHome` from there.
    }

    /// React to workflow state advancing past ensuringHome. When the
    /// workflow says it's ready for a session, mint a fresh draft id
    /// and open it; attach to the workflow so AIChatView's modifier
    /// can match.
    fileprivate func openSessionForPendingQuickAction() {
        guard case .pendingDispatch = QuickActionWorkflow.shared.state else { return }
        let newId = Self.makeNewSessionId()
        if isWideLayout {
            openSession(newId)
        } else {
            commitNavigationPath(NavigationPath([newId]))
            currentStackSessionId = newId
        }
        QuickActionWorkflow.shared.attachTargetSession(newId)
    }

    /// Switch to `id` as the one and only session on screen, replacing whatever
    /// is currently there.
    ///
    /// [T-ios-moveto-transfer-race] Use this for any "jump straight to session
    /// X" navigation that can fire while another session is already on the
    /// stack (move-to, notification/intent opens). The compact branch must NOT
    /// do "animated pop, then push after a blind delay": the push lands inside
    /// the ~0.35s pop animation and SwiftUI coalesces or drops it, leaving the
    /// user on the session list with `currentStackSessionId` already updated —
    /// which then makes the retry guard swallow a second attempt at the same
    /// target. Replacing the path atomically inside a disabled-animation
    /// transaction is the pattern `handleNewChatRequest` already proved safe,
    /// and it commits in one runloop with no window for the race.
    /// [T-ios-bg-nav-push-watchdog] Commit a compact-layout `navigationPath`
    /// change, or hold it until the app is active again.
    ///
    /// Every compact navigation helper routes its path write through here so
    /// the background gate cannot be bypassed by adding a new caller. See
    /// `pendingBackgroundNavigation` for the crash evidence.
    ///
    /// `currentStackSessionId` is still assigned by the callers, exactly as
    /// before — it is the app's own "which session did we navigate to" record,
    /// read by the quick-action / move-to retry guards, and it must reflect the
    /// requested target immediately even when the UIKit push is deferred.
    /// `previousStackSessionId` stays in lockstep because it is maintained by
    /// the `onChange(of: navigationPath)` observer, which simply runs later —
    /// when the deferred path is actually committed.
    private func commitNavigationPath(_ newPath: NavigationPath) {
        // [T-share-first-tap-no-response] `.inactive` is NOT the state this
        // gate was built for. The watchdog kills it prevents come from a push
        // running AIChatView's whole first layout while the app is genuinely
        // BACKGROUNDED (T-ios-bg-nav-push-watchdog); `.inactive` means the app
        // is on its way to the foreground — the system is about to give it a
        // full frame budget — and iOS delivers `openURL` in exactly that state.
        //
        // Device log 2026-08-18 23:55:31: the share URL arrived at .478 with
        // the app `.inactive`, the navigation was deferred, and `.active` only
        // landed 31ms later. The user saw the app open on the home screen with
        // nothing happening and tapped Share a second time — the reported
        // "first tap does nothing". Deferring here bought no safety: the flush
        // performs the identical push moments later, just after the user has
        // already given up on it.
        let appState = UIApplication.shared.applicationState
        if appState == .background {
            // Coalesce: only the newest requested destination matters. An
            // earlier pending push that never became visible has nothing to
            // preserve. Overwriting also restarts the TTL, which is correct —
            // the newest request is the one whose freshness we care about.
            pendingBackgroundNavigation = (newPath, Date())
            shareLog.info("🔄SESSION deferring nav commit — app backgrounded (count=\(newPath.count))")
            return
        }
        pendingBackgroundNavigation = nil
        var tx = Transaction()
        tx.disablesAnimations = true
        withTransaction(tx) {
            navigationPath = newPath
        }
        // The path is intent. The session-only driver waits for UIKit's
        // actual transition completion and owns the hidden push link.
        sessionNavigation.request(newPath)
    }

    /// Apply a navigation change that was held back while backgrounded.
    /// Called from the `scenePhase == .active` observer.
    private func flushPendingBackgroundNavigation() {
        guard let pending = pendingBackgroundNavigation else {
            pendingFlushRetryCount = 0
            return
        }
        // Re-check rather than trust the caller: the `.onAppear` backstop can
        // run while still backgrounded, and committing there would reinstate
        // exactly the synchronous background push this gate exists to prevent.
        // Keep it pending — a later flush will take it.
        // [T-share-first-tap-no-response] Mirrors commitNavigationPath: only a
        // genuinely BACKGROUNDED app must hold the push back. Blocking on
        // `.inactive` here too would re-deny the flush during the very
        // foreground transition that is supposed to release it.
        //
        // [T-notification-tap-deferred-flush] "Still background" is a TRANSIENT
        // state, not a verdict — so retry instead of burning the only attempt.
        // The retry is what the notification tap needed: `didBecomeActive` lands
        // a few dozen milliseconds after the deferral, and the single-shot
        // version had already returned by then.
        guard UIApplication.shared.applicationState != .background else {
            schedulePendingFlushRetry()
            return
        }
        pendingFlushRetryCount = 0
        // Consume before the staleness check, not after: an expired request is
        // dropped for good. Leaving it parked would let a later foreground —
        // which is even further from the original intent — try again.
        pendingBackgroundNavigation = nil
        let age = Date().timeIntervalSince(pending.deferredAt)
        guard age <= Self.pendingBackgroundNavigationTTL else {
            shareLog.info("🔄SESSION discarding deferred nav commit — stale (age=\(Int(age))s > \(Int(Self.pendingBackgroundNavigationTTL))s, count=\(pending.path.count))")
            return
        }
        shareLog.info("🔄SESSION flushing deferred nav commit (count=\(pending.path.count) age=\(Int(age))s)")
        var tx = Transaction()
        tx.disablesAnimations = true
        withTransaction(tx) {
            navigationPath = pending.path
        }
        sessionNavigation.request(pending.path)
        // The push itself is what the user is waiting for; log it so the next
        // report can be checked against the destination rather than inferred
        // from the absence of a failure line.
        let target = pending.path.isEmpty ? "empty" : String(describing: pending.path.count)
        shareLog.info("🔄SESSION deferred nav commit applied (pathCount=\(target))")
    }

    /// [T-notification-tap-deferred-flush] Re-attempt a flush that arrived while
    /// the app was still `.background`, up to `pendingFlushRetryLimit` times.
    ///
    /// Bounded on purpose: an infinite retry would keep rescheduling itself for
    /// as long as a pending push existed, and the TTL already decides when a
    /// deferred destination is no longer wanted.
    private func schedulePendingFlushRetry() {
        guard pendingFlushRetryCount < Self.pendingFlushRetryLimit else {
            shareLog.info("🔄SESSION deferred nav commit retry budget exhausted (count=\(pendingFlushRetryCount)) — waiting for the next foreground")
            return
        }
        pendingFlushRetryCount += 1
        let attempt = pendingFlushRetryCount
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.pendingFlushRetryDelay) { [self] in
            shareLog.info("🔄SESSION retrying deferred nav commit (attempt=\(attempt))")
            flushPendingBackgroundNavigation()
        }
    }

    // MARK: - [T-stack-probe] 会话导航探针

    /// 点击会话后 1.2 秒回查：目标会话到底挂上了没有。
    ///
    /// 用户报的故障是「列表点会话没反应，别的按钮都正常」，理论上只有两种可能：
    /// ① 点击根本没进到 `openSession`（被某个透明层吃了）；② 进来了，但导航栈
    /// 已经是死的，往一个"说是打开了会话、实际什么都没挂"的路径上再 push 一次
    /// 也没用。这条日志能直接把两者分开：有 `tap` 但紧接着 `STALL` 就是 ②，
    /// 连 `tap` 都没有就是 ①。
    private func scheduleStackProbeMountCheck(_ id: String) {
        guard !isWideLayout else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) { [self] in
            let mounted = mountedStackChatId
            guard mounted != id else { return }
            stackLog.info("[StackProbe] STALL id=\(id.prefix(8)) path=\(navigationPath.count) mounted=\(mounted?.prefix(8) ?? "nil") current=\(currentStackSessionId?.prefix(8) ?? "nil") selecting=\(isSelecting) scene=\(scenePhase == .active ? "active" : "other")")
        }
    }

    /// 前台回来时自检一次栈是否还活着。
    ///
    /// 临床见过的形态：挂起/恢复后 SwiftUI 把已 push 的聊天页丢了，`navigationPath`
    /// 却还留着，"路径说开着会话、屏幕上什么都没有"。这时候再点任何会话都只是往
    /// 死路径上追加，表现就是"点不进去"。这里发现就重置到根，让下一次点击重新走。
    private func stackProbeCheckAfterForeground() {
        guard !isWideLayout else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) { [self] in
            let count = navigationPath.count
            let mounted = mountedStackChatId
            stackLog.info("[StackProbe] active path=\(count) mounted=\(mounted?.prefix(8) ?? "nil") current=\(currentStackSessionId?.prefix(8) ?? "nil")")
            guard count > 0, mounted == nil else { return }
            stackLog.info("[StackProbe] DEAD-STACK path=\(count) → verify UIKit and recover session link")
            // Do not clear a newer queued destination or reset the whole List.
            sessionNavigation.resume()
        }
    }

    private func switchToSession(_ id: String) {
        if isWideLayout {
            openSession(id)
            return
        }
        rememberSearchFocusBeforePush()
        searchFocused = false
        commitNavigationPath(NavigationPath([id]))
        currentStackSessionId = id
    }

    /// Opens a session in the appropriate layout mode.
    private func openSession(_ id: String) {
        draftLog.info("🔑DRAFT openSession id=\(id) isWide=\(isWideLayout) prevSel=\(selectedSessionId ?? "nil") prevReal=\(newSessionRealId ?? "nil") prevDraft=\(activeDraftId ?? "nil")")
        // [T-stack-probe] 记录这次点击的现场，并在 1.2 秒后回查有没有真的挂上。
        // 如果没挂上，日志里会出现 [StackProbe] STALL —— 这就是"点不进去会话"
        // 的直接证据，不用再靠回忆。
        stackLog.info("[StackProbe] tap id=\(id.prefix(8)) path=\(navigationPath.count) mounted=\(mountedStackChatId?.prefix(8) ?? "nil") current=\(currentStackSessionId?.prefix(8) ?? "nil") selecting=\(isSelecting) wide=\(isWideLayout)")
        scheduleStackProbeMountCheck(id)
        // The compact stack dismisses the keyboard before changing the path.
        rememberSearchFocusBeforePush()
        searchFocused = false
        if isWideLayout {
            // Reset new-session tracking when navigating away
            if Self.isNewSessionId(id) {
                newSessionRealId = nil
                activeDraftId = nil
            } else if let current = selectedSessionId, Self.isNewSessionId(current) {
                newSessionRealId = nil
                activeDraftId = nil
            }
            selectedSessionId = id
            draftLog.info("🔑DRAFT openSession DONE selectedSessionId=\(id)")
        } else {
            // [T-ios-bg-nav-push-watchdog] Append onto whatever the path WILL
            // be — a deferred commit is the newer truth, so basing the append
            // on the still-stale live `navigationPath` would drop it.
            // [T-ios15-stack-resync] A path that says "a chat is open" while
            // nothing is mounted means the stack lost its screen (the
            // suspend/resume teardown above). Appending there grows a dead
            // path — every tap is swallowed, sessions and New Chat alike.
            // Replace instead of append: one commit, one screen, no history of
            // screens that never existed.
            if !navigationPath.isEmpty, mountedStackChatId == nil {
                shareLog.info("🔄SESSION stack resync — pathCount=\(navigationPath.count) but nothing mounted; replacing with \(id.prefix(8))")
                switchToSession(id)
                return
            }
            var next = pendingBackgroundNavigation?.path ?? navigationPath
            next.append(id)
            commitNavigationPath(next)
            currentStackSessionId = id
        }
    }

    // MARK: - Session Context Menu

    /// Cached, language-aware "Lock with <biometry>" menu label.
    ///
    /// [T-ios-contextmenu-localized-mainthread-hang] `String(localized:)` is an
    /// EAGER Foundation catalog lookup (unlike `LocalizedStringKey`, which
    /// SwiftUI resolves lazily at render). The lock label is the only eager
    /// `String(localized:)` on the contextMenu body-build path. With ~2000
    /// sessions, every AttributeGraph recompute re-ran this lookup once per
    /// cell on the main thread, accumulating into multi-hundred-second hangs
    /// (measured 226s / 106s). The string depends only on the active app
    /// language and the device biometry name — both fixed for a given render
    /// generation — so we compute it once and reuse it.
    ///
    /// Invalidation: keyed on `appLanguage` (the UserDefaults source of truth
    /// the language picker writes; switching it also re-keys the root via
    /// `.id(appLanguage)`, so the whole tree re-mounts) plus the biometry name.
    /// When the key changes the value is recomputed under the new
    /// `languageBundle`, so a language switch is never locked to the old string.
    private static let lockLabelLock = NSLock()
    private nonisolated(unsafe) static var cachedLockLabel: String?
    private nonisolated(unsafe) static var cachedLockLabelKey: String?

    fileprivate static func lockWithBiometryLabel() -> String {
        let lang = UserDefaults.standard.string(forKey: "appLanguage") ?? ""
        let biometry = BiometricAuth.biometryDisplayName
        let key = "\(lang)\u{1F}\(biometry)"
        lockLabelLock.lock()
        defer { lockLabelLock.unlock() }
        if cachedLockLabelKey == key, let cached = cachedLockLabel {
            return cached
        }
        let value = AppLocalizedFormat("Lock with %@", biometry)
        cachedLockLabel = value
        cachedLockLabelKey = key
        return value
    }

    // MARK: - Menu action wiring

    /// [T-ios-crash-contextmenu-uaf] Connect the stable action channel to
    /// ContentView's instance methods. Called once from onAppear; the closure
    /// captures `self` whose @State backing is stable for the view-graph
    /// lifetime, so the handler remains valid even if body re-evaluates.
    /// [T-ios-crash-objectdestroy-fab-uaf] Same wiring for the FAB channel.
    /// Reading `fabDidDrag` / `searchDidDrag` HERE rather than in the stored
    /// closure is the point: this handler runs against live @State, so the drag
    /// guard behaves exactly as before while the closure the FAB holds captures
    /// no view struct.
    private func wireFABActions() {
        fabActions.handler = { [self] action in
            switch action {
            case .newChat:
                if !fabDidDrag { openSession(Self.makeNewSessionId()) }
            case .newChatInGroup(let groupId):
                openSession(Self.makeNewSessionId(groupId: groupId))
            case .openSearch:
                if !searchDidDrag {
                    withAnimation(.easeInOut(duration: 0.2)) { showSearchBar = true }
                }
            }
        }
    }

    /// [T-sidebar-icon-menu] Both long-press menus go directly to PHPicker,
    /// not an edit sheet. Retain the delegate and capture this immutable target
    /// (not selection, group membership or a whole ContentView value).
    private func presentSidebarIconPicker(for target: SidebarIconTarget) {
        var config = PHPickerConfiguration(photoLibrary: .shared())
        config.filter = .images
        config.selectionLimit = 1
        config.preferredAssetRepresentationMode = .current
        let picker = PHPickerViewController(configuration: config)
        let request = target.beginRequest()
        sidebarPhotoPicker.setCompletion({ image in
            guard case .success(let uri) = SidebarIconImage.encode(image) else { return }
            Task { @MainActor in await target.save(uri, request: request) }
        }, for: picker)
        picker.delegate = sidebarPhotoPicker
        UIKitPickerPresenter.present(picker)
    }

    private func sidebarMovable(_ id: String) -> ChatSession? {
        guard !isSelecting, AppLifecycle.isActive, !Self.isNewSessionId(id), !id.isEmpty,
              !searchLocks.appIsLocked, !searchLocks.showPrivacyScreen,
              !searchLocks.isLocked(id), !searchLocks.isVisuallyLocked(id),
              let row = sessionsByIdCache[id], !row.isChild else { return nil }
        return row
    }

    private func sidebarDrag(_ id: String) -> NSItemProvider {
        dragTickets.invalidate()
        guard let row = sidebarMovable(id) else { return NSItemProvider() }
        return dragTickets.issue(session: id, sourceFolder: row.folderId)
    }

    private func sidebarTarget(_ id: String) -> Binding<Bool> {
        Binding(get: { dropTargetFolderId == id }, set: { over in
            if over, !isSelecting, !id.isEmpty || dragTickets.hasActiveTicket { dropTargetFolderId = id }
            else if dropTargetFolderId == id { dropTargetFolderId = nil }
        })
    }

    private func mayReceiveFolderFiles(_ folder: String) -> Bool {
        guard !isSelecting, !folder.isEmpty, AppLifecycle.isActive,
              !searchLocks.appIsLocked, !searchLocks.showPrivacyScreen,
              !shareCoordinator.hasPendingShare, shareCoordinator.pendingShareBuffer == nil,
              isWideLayout || (navigationPath.isEmpty && sessionNavigation.isAtRoot) else { return false }
        return folders.contains { $0.id == folder }
    }

    private func acceptFolderDrop(_ providers: [NSItemProvider], folder: String) -> Bool {
        dropTargetFolderId = nil
        if providers.contains(where: { $0.hasItemConformingToTypeIdentifier(SidebarDragTickets.typeIdentifier) }) {
            return acceptSidebarMove(providers, to: folder)
        }
        guard mayReceiveFolderFiles(folder) else { return false }
        let files = providers.filter(SidebarDroppedFiles.accepts)
        guard !files.isEmpty else { return false }
        let id = Self.makeNewSessionId()
        folderInbox.begin(files, folder: folder, draft: id, eligible: {
            mayReceiveFolderFiles(folder)
        }, open: {
            newChatInFolder(folder, draftId: id)
            UIImpactFeedbackGenerator(style: .light).impactOccurred()
        })
        return true
    }

    private func acceptSidebarMove(_ items: [NSItemProvider], to target: String?) -> Bool {
        dropTargetFolderId = nil
        let type = SidebarDragTickets.typeIdentifier
        guard !isSelecting, dragTickets.hasActiveTicket, items.count == 1, let first = items.first,
              first.hasItemConformingToTypeIdentifier(type) else { return false }
        first.loadDataRepresentation(forTypeIdentifier: type) { data, error in
            guard error == nil, let data, data.count == 16 else { return }
            Task { @MainActor in
                guard let move = dragTickets.consume(data),
                      let row = sidebarMovable(move.session), row.folderId == move.sourceFolder,
                      move.sourceFolder != target else { return }
                if let target, !folders.contains(where: { $0.id == target }) { return }
                let changed = await ChatStore.shared.moveSidebarChat(move.session, from: move.sourceFolder, to: target)
                if changed {
                    refreshSessionList()
                    UIImpactFeedbackGenerator(style: .light).impactOccurred()
                }
            }
        }
        return true
    }

    // Only an explicit auto attribution is reversible with a single tap.
    // Capture the folder too; membership may change while the menu is open.
    private func automaticMenuFolder(for sid: String) -> String? {
        guard !sid.isEmpty, !Self.isNewSessionId(sid), let row = sessionsByIdCache[sid],
              !row.isChild, row.isAutoFiled, let folder = row.folderId, !folder.isEmpty,
              !searchLocks.appIsLocked, !searchLocks.showPrivacyScreen,
              !searchLocks.isLocked(sid), !searchLocks.isVisuallyLocked(sid) else { return nil }
        return folder
    }

    private func menuUnread(for sid: String) -> Bool? {
        guard !sid.isEmpty, !Self.isNewSessionId(sid), let row = sessionsByIdCache[sid], !row.isChild,
              !searchLocks.appIsLocked, !searchLocks.showPrivacyScreen,
              !searchLocks.isLocked(sid), !searchLocks.isVisuallyLocked(sid) else { return nil }
        return sidebarBadgeStore.hasUnread(for: sid)
    }

    private func setMenuUnread(_ unread: Bool, for sid: String) {
        guard let previous = menuUnread(for: sid), previous != unread else { return }
        Task { @MainActor in
            guard let row = await ChatStore.shared.sessionRow(sid), !row.isChild,
                  menuUnread(for: sid) == previous else { return }
            if unread {
                sidebarBadgeStore.pushFront(.unread, for: sid)
            } else {
                sidebarBadgeStore.remove(.unread, for: sid)
            }
        }
    }

    private func wireMenuActions() {
        menuActions.handler = { [self] action in
            switch action {
            case .changeIcon(let target):
                presentSidebarIconPicker(for: target)
            case .restoreIcon(let target):
                target.restoreDefault()
            case .toggleSessionCollapse(let sid):
                toggleSessionCollapse(sid)
            case .markRead(let sid):
                setMenuUnread(false, for: sid)
            case .markUnread(let sid):
                setMenuUnread(true, for: sid)
            case .togglePin(let sid):
                Task { @MainActor in
                    await ChatStore.shared.toggleSessionPin(sid)
                    refreshSessionList()
                }
            case .exportJSON(let sid):
                exportSessions(ids: [sid], format: .json)
            case .exportText(let sid):
                exportSessions(ids: [sid], format: .plainText)
            case .editTitle(let sid):
                if let current = sessions.first(where: { $0.id == sid }) {
                    sessionToEdit = current
                }
            case .regenerateTitle(let sid):
                regenerateTitle(sessionId: sid)
            case .lockSession(let sid):
                SessionLockStore.shared.lock(sid)
            case .unlockSession(let sid):
                Task {
                    let reason = AppLocalizedFormat("Unlock this session to remove %@ protection", BiometricAuth.biometryDisplayName)
                    let ok = await BiometricAuth.authenticate(reason: reason)
                    if ok { SessionLockStore.shared.unlockPermanently(sid) }
                }
            case .duplicate(let sid):
                Task { @MainActor in
                    if let dup = await SessionForkManager.shared.duplicateSession(sessionId: sid) {
                        refreshSessionList()
                        selectedSessionId = dup.id
                    }
                }
            case .forceSync(let sid):
                runForceSyncOnSelection(singleSession: sid)
            case .forcePull(let sid):
                runForcePullOnSession(sid)
            case .select(let sid):
                isSelecting = true
                selectedIds = [sid]
                scrollToId = sid
            case .removeAutoFiling(let sid, let folder):
                Task { @MainActor in
                    guard !Task.isCancelled, automaticMenuFolder(for: sid) == folder else { return }
                    // The store checks both membership and source in the UPDATE.
                    // A stale operation should refresh the menu, not retry a move.
                    _ = await ChatStore.shared.removeAutomaticFiling(sessionId: sid, expectedFolder: folder)
                    refreshSessionList()
                }
            case .moveToFolder(let sid):
                let filed = sessions.first(where: { $0.id == sid })?.isFiled ?? false
                folderPickerRequest = FolderPickerRequest(
                    sessionIds: [sid], fromMultiSelect: false, anyFiled: filed)
            case .delete(let sid):
                print("[DELETE] Context menu tapped for session: \(sid)")
                Task { @MainActor in
                    let info = await Self.computeDeleteInfoExpanded(for: [sid])
                    print("[DELETE] computeDeleteInfo returned: sessionCount=\(info.sessionCount) children=\(info.childCount), fileCount=\(info.totalFileCount), size=\(info.totalSize)")
                    singleDeleteInfo = info
                    try? await Task.sleep(nanoseconds: 550_000_000)
                    print("[DELETE] singleDeleteInfo set, now setting sessionToDelete")
                    if let current = sessions.first(where: { $0.id == sid }) {
                        sessionToDelete = current
                    }
                    print("[DELETE] sessionToDelete set, sheet should appear")
                }
            }
        }
    }

    // MARK: - Remote Device Sessions

    /// [T-ios-session-list-equatable-jank] id→remote ChatSession lookup, keyed
    /// "deviceId:sessionId". Lets the remote-session rows resolve their model by
    /// id so the ForEach below diffs `[String]`, not `[ChatSession]`.
    private var remoteSessionsById: [String: ChatSession] {
        var d: [String: ChatSession] = [:]
        for entry in remoteDeviceSessions {
            for s in entry.sessions { d["\(entry.device.id):\(s.id)"] = s }
        }
        return d
    }

    @ViewBuilder
    private var remoteDeviceSessionSections: some View {
        let _ = syncLog.info("[iCloud] remoteDeviceSessionSections evaluated: \(remoteDeviceSessions.count) devices, total sessions=\(remoteDeviceSessions.reduce(0) { $0 + $1.sessions.count })")
        let byId = remoteSessionsById
        // [T-ios-session-list-equatable-jank] Project to (deviceId, deviceName,
        // sessionIds) so SwiftUI diffs id strings instead of deep-comparing the
        // [ChatSession] value array on every transaction flush — same fix as the
        // local sidebar list. (This remote section was the path still triggering
        // Array<ChatSession>.== in the HangDetector stacks after the local-list
        // fix landed.)
        let deviceSections: [(deviceId: String, name: String, ids: [String])] =
            remoteDeviceSessions.map { e in
                (deviceId: e.device.id, name: e.device.deviceName, ids: e.sessions.map(\.id))
            }
        ForEach(deviceSections, id: \.deviceId) { entry in
            let _ = syncLog.info("[iCloud] rendering section for device=\(entry.deviceId) name=\(entry.name) sessions=\(entry.ids.count)")
            Section {
                ForEach(entry.ids, id: \.self) { sessionId in
                    if let session = byId["\(entry.deviceId):\(sessionId)"] {
                        NavigationLink(value: "remote:\(entry.deviceId):\(session.id)") {
                            RemoteSessionRow(session: session)
                        }
                        .listRowInsets(EdgeInsets())
                        .listRowSeparator(.hidden)
                        .contextMenu (menuItems: {
                            SidebarIconMenu(target: .session(session.id), actions: menuActions)
                            Button {
                                // [T-ios-state-publish-offmain-crash] @MainActor
                                // so the @State write stays on the main thread.
                                let sid = session.id
                                let deviceId = entry.deviceId
                                Task { @MainActor in
                                    if let forked = await SessionForkManager.shared.forkSession(
                                        remoteSessionId: sid, remoteDeviceId: deviceId
                                    ) {
                                        refreshSessionList()
                                        selectedSessionId = forked.id
                                    }
                                }
                            } label: {
                                Label("Fork Session", systemImage: "arrow.branch")
                            }
                        })
                    }
                }
            } header: {
                Label(entry.name, systemImage: "iphone")
            }
        }
    }

    // [T-ios-state-publish-offmain-crash] @MainActor: writes `remoteDeviceSessions`
    // (@State) after several ChatStore (actor) awaits; without this the
    // continuation could resume off-main and publish state from a background
    // thread (the [ChatSession] AttributeGraph-compare crash path).
    @MainActor
    private func refreshRemoteDeviceSessions() async {
        let allDevices = await ChatStore.shared.listSyncDevices()
        let devices = allDevices.filter { $0.id != DeviceIdentity.deviceId }
        syncLog.info("[RemoteSync] refreshRemoteDeviceSessions: \(allDevices.count) total devices, \(devices.count) remote (self=\(DeviceIdentity.deviceId))")
        var result: [(device: SyncDevice, sessions: [ChatSession])] = []
        for device in devices {
            let remoteSessions = await ChatStore.shared.listRemoteSessions(deviceId: device.id)
            syncLog.info("[RemoteSync] device \(device.id) (\(device.deviceName)): \(remoteSessions.count) sessions")
            if !remoteSessions.isEmpty {
                result.append((device: device, sessions: remoteSessions))
            }
        }
        syncLog.info("[RemoteSync] Final result: \(result.count) devices with sessions")
        remoteDeviceSessions = result
    }

    private let syncLog = AppLogger(category: "RemoteSync")

    // MARK: - Share Extension Handling

    private func processPendingShare() {
        shareLog.info("[Share] processPendingShare called")

        // [T-share-vs-shortcut-state] An incoming share is the user's newest
        // explicit intent. If a Shortcuts / Home-Screen quick-action workflow
        // is still sitting in a non-idle state from an EARLIER launch (e.g.
        // `waitingForChatMount` stranded because the app was backgrounded
        // before the draft view mounted — that state has no timeout of its
        // own), it keeps steering navigation: its `ensuringHome` timeout or
        // `pendingDispatch` observer can fire `openSessionForPendingQuickAction`
        // and REPLACE the share's freshly opened session (and arm a stale
        // camera/voice cover on it) while the user is already typing. Clear
        // stale residue before the share takes over navigation. The 10s bar
        // leaves a genuinely in-flight workflow (cold quick-action launch
        // racing a persisted share record) untouched — that one still owns
        // its own checkpoints.
        QuickActionWorkflow.shared.resetIfStale(olderThan: 10, reason: "incoming share takeover")

        guard let pending = SharedContainerStore.loadPendingShare() else {
            // [T-share-double-raise] Reaching here with a buffer already staged
            // is the DUPLICATE pass, not a failure: the record was consumed and
            // cleared microseconds ago by the first pass. Say so explicitly —
            // the old "no data from extension" wording made a benign duplicate
            // look like the extension had written nothing.
            if shareCoordinator.pendingShareBuffer != nil {
                shareLog.info("[Share] processPendingShare: record already consumed, buffer staged (duplicate raise) — no-op")
            } else {
                shareLog.warning("[Share] loadPendingShare returned nil — no data from extension")
            }
            shareCoordinator.hasPendingShare = false
            return
        }

        shareLog.info("[Share] Loaded \(pending.items.count) items into buffer — launch flow unchanged")
        for (i, item) in pending.items.enumerated() {
            shareLog.info("[Share]   item[\(i)] kind=\(item.kind.rawValue) value=\(String(item.value.prefix(100)))")
        }

        SharedContainerStore.clearPendingShare()
        shareCoordinator.hasPendingShare = false
        shareCoordinator.storeBuffer(pending)
        // Navigation is NOT touched here. The normal launch screen logic runs independently.
        // AIChatView will consume the buffer when a new chat session is created (cached.isNew=true).
    }

    // MARK: - Empty State

    @StateObject private var providerStore = ProviderConfigStore.shared
    @State private var showAddProvider = false
    @State private var showSelectModels = false
    @State private var showRestoreBackup = false

    private var emptyState: some View {
        let hasProviders = !providerStore.instances.isEmpty
        let hasGroups = !providerStore.modelGroups.isEmpty

        return VStack(spacing: 32) {
            Spacer()
            // App icon / hero
            Image(systemName: "sparkles")
                .font(.system(size: 56))
                .foregroundStyle(.tint)
                .padding(.bottom, 4)

            VStack(spacing: 8) {
                Text("Welcome to Minis")
                    .font(.title2)
                Text("Your first On-Device Agent is almost ready.")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
            }

            // Setup steps
            VStack(spacing: 16) {
                // Step 1 – Add Provider
                setupStep(
                    number: 1,
                    title: "Add a Provider",
                    subtitle: hasProviders ? "Done" : "Configure an API key or sign in with OAuth",
                    isDone: hasProviders
                ) {
                    if !hasProviders {
                        showAddProvider = true
                    }
                }

                // Step 2 – Select Models
                setupStep(
                    number: 2,
                    title: "Select Models",
                    subtitle: hasGroups ? "Done" : (hasProviders ? "Choose the models you want to use" : "Complete step 1 first"),
                    isDone: hasGroups
                ) {
                    if hasProviders && !hasGroups {
                        showSelectModels = true
                    }
                }

                // Step 3 – Start chatting
                setupStep(
                    number: 3,
                    title: "Start a Conversation",
                    subtitle: hasGroups ? "Tap the button below to begin" : "Complete step 2 first",
                    isDone: false
                ) {
                    if hasGroups {
                        openSession(Self.makeNewSessionId())
                    }
                }
            }
            .padding(.horizontal, 8)
            .frame(maxWidth: 400)

            // [T-onboarding-restore-link] A side route for someone moving from
            // another device: kept to a footnote link (not a fourth card) so it
            // does not compete with the three steps. Shown only until models
            // are selected — after that this empty state also greets returning
            // users with no chats, for whom Settings → Backup & Restore is the
            // path. Restore merges, so it is safe after step 1 as well.
            if !hasGroups {
                Button {
                    showRestoreBackup = true
                } label: {
                    Label("Have a backup? Restore from it", systemImage: "clock.arrow.circlepath")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
                .padding(.top, -8)
                .accessibilityIdentifier("onboarding.restoreBackup")
            }
            Spacer()
        }
        .frame(maxHeight: .infinity)
        .padding(.horizontal, 32)
        .sheet(isPresented: $showAddProvider) {
            NavigationStack {
                AddProviderView()
            }
        }
        .sheet(isPresented: $showSelectModels) {
            NavigationStack {
                OnboardingModelSelectionView()
            }
        }
        .sheet(isPresented: $showRestoreBackup) {
            // Same presentation as opening a .minisbak from Files: straight to
            // the Restore tab. Not auto-dismissed on success — the result
            // report is worth reading; the steps above refresh on their own
            // (restore reloads ProviderConfigStore and the session list).
            NavigationStack {
                BackupAndRestoreView(initialTab: .restore)
                    .toolbar {
                        ToolbarItem(placement: .cancellationAction) {
                            Button("Close") { showRestoreBackup = false }
                        }
                    }
            }
        }
    }

    // title/subtitle must stay LocalizedStringKey, not String. A string literal at
    // the call site localizes fine on its own, but routing it through a String
    // parameter erases that: `Text(String)` stores the value verbatim and never
    // consults the string table, so these steps rendered English even though
    // Localizable.xcstrings has all 8 locales for these keys. Typing the parameter
    // as LocalizedStringKey keeps the literals (both branches of the `isDone`
    // ternaries included) resolving as keys.
    private func setupStep(
        number: Int,
        title: LocalizedStringKey,
        subtitle: LocalizedStringKey,
        isDone: Bool,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            HStack(spacing: 14) {
                // Step indicator
                ZStack {
                    Circle()
                        .fill(isDone ? Color.green : Color.accentColor)
                        .frame(width: 32, height: 32)
                    if isDone {
                        Image(systemName: "checkmark")
                            .font(.system(size: 14, weight: .bold))
                            .foregroundColor(.white)
                    } else {
                        Text("\(number)")
                            .font(.system(size: 15, weight: .semibold, design: .rounded))
                            .foregroundColor(.white)
                    }
                }

                VStack(alignment: .leading, spacing: 2) {
                    Text(title)
                        .font(.body.weight(.medium))
                        .foregroundStyle(isDone ? .secondary : .primary)
                    Text(subtitle)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                Spacer()

                if !isDone {
                    Image(systemName: "chevron.right")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.tertiary)
                }
            }
            .padding(14)
            .background(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .fill(Color(UIColor.secondarySystemGroupedBackground))
            )
        }
        .buttonStyle(.plain)
        .disabled(isDone)
    }

    // MARK: - Search Bar

    private func folderPageButton(_ fid: String, showing: Int, remaining: Int) -> some View {
        let pages = isSearching ? $searchFolderPages : $folderPages
        return Button {
            pages.wrappedValue[fid] = max(showing, pages.wrappedValue[fid] ?? 1) + 1
        } label: {
            HStack {
                Image(systemName: "chevron.down")
                Text("Show more")
                Text("\(min(remaining, 20)) / \(remaining)")
            }
                .font(.subheadline)
        }.accessibilityLabel(Text("Show more"))
    }

    private func scheduleSearch() {
        searchTask?.cancel()
        searchMatchedIds = nil
        searchMatchSnippets = [:]
        searchCollapsedFolderIds = []
        searchFolderPages = [:]
        let query = searchText
        if !isSearching {
            flushRefreshDeferredForSearch()
            return
        }
        guard !searchLocks.appIsLocked, !searchLocks.showPrivacyScreen else { return }
        searchTask = Task { @MainActor [locks = searchLocks, input = $searchText, shown = $showSearchBar,
                                        ids = $searchMatchedIds, snippets = $searchMatchSnippets] in
            try? await Task.sleep(nanoseconds: 300_000_000)
            guard !Task.isCancelled, shown.wrappedValue, query == input.wrappedValue,
                  !locks.appIsLocked, !locks.showPrivacyScreen else { return }
            let excluded = Set(locks.lockedSessionIds.filter { locks.isVisuallyLocked($0) })
            let results = await ChatStore.shared.searchSessions(query: query, excluding: excluded)
            guard !Task.isCancelled, shown.wrappedValue, query == input.wrappedValue,
                  !locks.appIsLocked, !locks.showPrivacyScreen else { return }
            var matches: Set<String> = []
            var previews: [String: String] = [:]
            for result in results where !locks.isVisuallyLocked(result.session.id) {
                matches.insert(result.session.id)
                // Title and body hits are independent. A title-only result keeps
                // its ordinary preview, a double hit shows the matched line.
                if let snippet = result.matchSnippet, !snippet.isEmpty {
                    previews[result.session.id] = snippet
                }
            }
            snippets.wrappedValue = previews
            ids.wrappedValue = matches
        }
    }

    private func dismissSearch() {
        withAnimation(.easeInOut(duration: 0.2)) { showSearchBar = false }
        searchText = ""
        searchMatchedIds = nil
        searchMatchSnippets = [:]
        searchTask?.cancel()
        searchCollapsedFolderIds = []
        searchFolderPages = [:]
        searchFocused = false
        searchRefocusOnReturn = nil
        flushRefreshDeferredForSearch()
    }

    private func rememberSearchFocusBeforePush() {
        guard !isWideLayout, isSearching, searchRefocusOnReturn == nil else { return }
        searchRefocusOnReturn = searchFocused && !searchLocks.appIsLocked && !searchLocks.showPrivacyScreen
    }

    private func searchBarAppeared() {
        guard showSearchBar, isWideLayout || navigationPath.isEmpty else { return }
        let restore = searchRefocusOnReturn ?? true
        searchRefocusOnReturn = nil
        guard restore, !searchLocks.appIsLocked, !searchLocks.showPrivacyScreen else { return }
        searchFocused = true
    }

    private func flushRefreshDeferredForSearch() {
        guard outgoingRefreshDeferredForSearch else { return }
        outgoingRefreshDeferredForSearch = false
        refreshSessionList()
    }

    /// [T-ios-search-focus-sticky] Auto-exit the search bar when the user
    /// navigates into a session (or starts a new chat) WITHOUT having typed an
    /// actual query. Rationale: tapping the search field then tapping a chat
    /// without searching used to leave the field revealed + focused on return,
    /// forcing a manual tap on the ✕. If there IS a non-blank query, we keep the
    /// search state intact so the user returns to their results. Whitespace-only
    /// text counts as empty. No-op when the search bar isn't shown.
    private func dismissSearchIfEmptyOnNavigate() {
        guard showSearchBar else { return }
        guard searchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        dismissSearch()
    }

    /// [T-ios-session-coldload-listsessions-block] Refresh the session list to
    /// pick up any preview change in the session the user just left, but only
    /// AFTER the incoming session's loadSession() has claimed and released the
    /// ChatStore actor for its DB reads. Firing listSessions() synchronously on
    /// navigation raced it onto the (non-preemptible, serialized) actor and hung
    /// the incoming spinner ~1.5s. A 0.6s debounce clears the incoming load
    /// (~50-150ms) with margin and coalesces bursts of session switching into a
    /// single trailing scan.
    private func scheduleOutgoingPreviewRefresh() {
        outgoingPreviewRefreshWork?.cancel()
        outgoingPreviewRefreshWork = nil
        // Only defer the speculative post-pop refresh, not real data changes.
        if isSearching {
            outgoingRefreshDeferredForSearch = true
            return
        }
        let work = DispatchWorkItem {
            outgoingPreviewRefreshWork = nil
            if isSearching { outgoingRefreshDeferredForSearch = true }
            else { refreshSessionList() }
        }
        outgoingPreviewRefreshWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.6, execute: work)
    }

    /// Kept out of the already-large `body` expression so the Swift type
    /// checker does not have to infer the whole GeometryReader tree plus this
    /// notification closure in one pass.
    private func handleSessionDidUpdate(_ note: Notification) {
        Task { @MainActor in
            // [T-ios15-nav-pop] Deliberately do NOT splice an individual row
            // into `sessions` here. That mutation can land during a push and
            // make iOS 15's simulated NavigationView drop the destination —
            // the exact freeze/pop this project already fixed once. The full
            // list refresh goes through `applySessions` and the root hidden
            // link, which is the supported path.
            refreshSessionList()
        }
    }

    /// [T-ios-session-row-incremental] Replace one row in place. No
    /// `listSessions()` scan, no cooldown; the timestamp and preview move
    /// together as soon as the message is committed.
    @MainActor
    private func refreshSessionRow(_ id: String) {
        // [T-ios15-nav-pop] Do not mutate the sidebar array while a chat is
        // open or being pushed. On iOS 15 a row identity/order change during
        // the navigation transition can drop the pushed session and bounce
        // the user back to the list. The full refresh below still runs when
        // they return, and while they are on the list this path is safe.
        guard navigationPath.isEmpty, AIChatViewModel.activeSessionId == nil else { return }
        Task { @MainActor in
            guard navigationPath.isEmpty, AIChatViewModel.activeSessionId == nil else { return }
            guard let row = await ChatStore.shared.sessionRow(id), !row.isChild else { return }
            guard let index = sessions.firstIndex(where: { $0.id == id }) else {
                // A creation path deliberately uses the full invalidation
                // route; fall back rather than dropping a new row.
                refreshSessionList()
                return
            }
            // An older notification can land after a newer one; never let it
            // roll the row's preview back. Equal timestamps are allowed
            // because a parts-only rewrite changes text without moving time.
            guard row.updatedAt >= sessions[index].updatedAt else { return }
            // ChatSession.== includes lastMessage, so this assignment publishes
            // even when updatedAt did not move (parts-only rewrite).
            sessions[index] = row
        }
    }

    /// [T-ios-listsessions-refresh-coalesce] Single serialized entry point for
    /// refreshing `sessions` from the store. If a refresh is already running,
    /// mark one trailing run pending instead of spawning a concurrent Task —
    /// collapsing bursts (navigation + sync + streaming ticks) into at most one
    /// in-flight + one queued run. The ChatStore cache makes a clean run cheap.
    @MainActor
    private func refreshSessionList() {
        guard !sessionRefreshInFlight else {
            sessionRefreshPending = true
            return
        }

        // [T-ios-listsessions-perf] Cooldown measured from the END of the last
        // run. A refresh took 4-9 s in the profiled trace, so the 1 s throttle
        // on the notification publisher never actually gated anything: the run
        // outlasted its own throttle window, the pending flag re-queued the
        // moment it finished, and the result was 63 back-to-back rebuilds with
        // a median idle gap of 2.8 s. Deferring to `finishedAt + cooldown`
        // instead puts a real floor under the duty cycle.
        let now = Date()
        switch SessionRefreshScheduler.decide(now: now, lastFinishedAt: lastRefreshFinishedAt) {
        case .runNow:
            break
        case .defer(let delay):
            // Coalesce: one deadline; a trigger arriving while one is pending
            // rides on it rather than pushing it out. The `.task(id:)` on the
            // body fires it.
            guard sessionRefreshCooldownDeadline == nil else { return }
            sessionRefreshCooldownDeadline = Date().addingTimeInterval(delay)
            return
        }

        sessionRefreshInFlight = true
        Task(priority: .utility) { @MainActor in
            // [T-p1-delegate-task] Hidden child sessions never reach the
            // sidebar; they are entered from their parent's helper block.
            applySessions(await ChatStore.shared.listSessions().filter { !$0.isChild })
            // [T-ios-moveto-seed] Keep the picker's seed current: this refresh
            // runs on every list-affecting change, so the snapshot tracks the
            // sidebar rather than going stale after the first load.
            ViewModelCache.noteSessionsLoaded(sessions)
            folders = await ChatStore.shared.listFolders()
            // [T-sidebar-session-collapse] Drop tuck marks whose session no
            // longer exists. Deleted sessions never get a row again, so a stale
            // id would only accumulate in UserDefaults forever (and would
            // resurface as a surprise if an id were ever reused). Done here
            // because this is the one place that sees the full, unfiltered
            // session list — pruning during a body pass would mutate state
            // inside AttributeGraph.
            if !collapsedSessionIds.isEmpty {
                let liveIds = Set(sessions.map(\.id))
                let pruned = collapsedSessionIds.intersection(liveIds)
                if pruned.count != collapsedSessionIds.count {
                    collapsedSessionIds = pruned
                    UserDefaults.standard.set(Array(pruned), forKey: "collapsedSessionIds")
                }
            }
            sessionRefreshInFlight = false
            lastRefreshFinishedAt = Date()
            if sessionRefreshPending {
                sessionRefreshPending = false
                // Goes back through the scheduler, so a trailing run also
                // waits out the cooldown instead of starting immediately.
                refreshSessionList()
            }
        }
    }

    /// Reveal the search bar (if hidden) and focus its text field. Bound to the
    /// hardware ⌘F shortcut while the session list is on screen. Focusing inside
    /// the reveal animation is unreliable, so set focus on the next runloop tick
    /// once the field exists in the view tree.
    private func focusSearch() {
        if !showSearchBar {
            withAnimation(.easeInOut(duration: 0.2)) { showSearchBar = true }
        }
        DispatchQueue.main.async {
            guard showSearchBar, isWideLayout || navigationPath.isEmpty,
                  !searchLocks.appIsLocked, !searchLocks.showPrivacyScreen else { return }
            searchFocused = true
        }
    }

    // MARK: - FAB Row (New Chat + Search)

    @State private var fabDidDrag = false
    @FocusState private var searchFocused: Bool

    @State private var searchDragOffset: CGFloat = 0
    @State private var searchDidDrag = false

    /// Namespace tying the search FAB and the expanded search bar together as one
    /// glass fragment, so the two morph instead of cross-fading (iOS 26+).
    @Namespace private var fabGlassNamespace

    /// Brand fill for the new-chat FAB. On iOS 26 this becomes the glass TINT
    /// rather than an opaque fill, so the button keeps its colour identity while
    /// the system material supplies the depth. Below 26 it stays the flat fill
    /// it has always been.
    private static let newChatBrandColor = Color(UIColor { $0.userInterfaceStyle == .dark
        ? UIColor(red: 80/255, green: 76/255, blue: 66/255, alpha: 1)
        : UIColor(red: 183/255, green: 175/255, blue: 150/255, alpha: 1) })

    /// Glass TINT for the new-chat FAB — deliberately NOT `newChatBrandColor`.
    ///
    /// Tinting with the raw brand colour at full strength produced an opaque
    /// disc with no refraction at all (measured on device: ring pixel std 1.1
    /// against ~20 for untinted glass), which is what read as "not glass".
    /// Simply lowering that colour's alpha fixed light mode but vanished in
    /// dark: the dark brand value (80/76/66) sits so close to the near-black
    /// page that 0.15–0.25 alpha yielded a warmth (R−B) of only 1.6–3.1,
    /// indistinguishable from the untinted button.
    ///
    /// So the dark variant is lifted and warmed rather than just faded. At
    /// alpha 0.30 the measured result is better than the old opaque version on
    /// BOTH axes in dark mode — warmth 22.6 vs 14.0 (more brand identity) with
    /// ring std 9.3 vs 1.1 (real show-through) — and light mode keeps a warm
    /// cast (warmth 9.9) while staying visibly translucent.
    /// `Glass.tint` honours the colour's alpha, so the strength is baked in here.
    private static let newChatGlassTint = Color(UIColor { $0.userInterfaceStyle == .dark
        ? UIColor(red: 196/255, green: 176/255, blue: 120/255, alpha: 0.30)
        : UIColor(red: 183/255, green: 175/255, blue: 150/255, alpha: 0.30) })

    /// Clear/dismiss control inside the expanded search capsule.
    ///
    /// A bare glyph with NO background of its own, which is what system search
    /// fields do. The alternatives were compared on device: `.buttonStyle(.glass)`
    /// and a small `glassEffect` circle both put a second glass surface INSIDE
    /// the already-glass capsule, and glass-on-glass read as a raised, competing
    /// control — noticeably so in dark mode — for what is only a small clear
    /// action. Letting the capsule stay the single glass surface keeps the row
    /// coherent with the FABs beside it.
    ///
    /// `xmark` rather than the old `xmark.circle.fill`: the filled circle was
    /// itself a solid background, the very thing that clashed with the glass.
    /// Sub-26 keeps the original filled-circle look, where there is no glass for
    /// it to fight with.
    @ViewBuilder
    private var searchClearButton: some View {
        if #available(iOS 26.0, *) {
            Button { dismissSearch() } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(.secondary)
                    // [T-ios-search-bar-glass-hit-hole] The frame alone was not
                    // a tap target: with `.buttonStyle(.plain)` and no fill,
                    // hit-testing follows the DRAWN GLYPH, so only the ~13pt
                    // strokes of the "xmark" were live and the rest of this box
                    // was a hole. Height goes to 44 (Apple's minimum) and
                    // `contentShape` makes the whole box tappable; the glyph is
                    // unchanged, so this is hit area only, no visual change.
                    // The bar is 56pt tall, so 44 fits without growing it.
                    .frame(width: 32, height: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
        } else {
            Button { dismissSearch() } label: {
                Image(systemName: "xmark.circle.fill")
                    .foregroundStyle(.secondary)
                    .frame(width: 32, height: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
        }
    }

    /// Glyph colour for the new-chat FAB.
    ///
    /// Was hardcoded `.white`, which worked when the button was an opaque
    /// mid-tone brand disc. Once the fill became 0.30-alpha glass the light-mode
    /// surface turned pale and a white glyph nearly vanished into it.
    ///
    /// Note this can't simply be `Color(UIColor.label)` like the search FAB uses:
    /// that FAB is glass on 26+ AND `secondarySystemBackground` below it, both
    /// light-ish surfaces, so `label` is right in every case. The new-chat FAB's
    /// sub-26 fallback is still the OPAQUE brand colour (183/175/150 light,
    /// 80/76/66 dark) — mid-tone in light mode, where `label` (near-black) has
    /// less contrast than the white that shipped there for years. So the choice
    /// is made per rendering path: adaptive on glass, unchanged white on the
    /// opaque fallback.
    private static var newChatIconColor: Color {
        if #available(iOS 26.0, *) {
            // Translucent glass: follow the interface style. Not pure black in
            // light mode — the brand surface is warm, so a slightly softened
            // near-black sits better on it than #000 while still reading clearly.
            return Color(UIColor { $0.userInterfaceStyle == .dark
                ? UIColor.white
                : UIColor(white: 0.13, alpha: 1) })
        } else {
            // Opaque brand disc, as before.
            return .white
        }
    }

    /// Circular FAB surface wrapping its `icon`.
    ///
    /// The icon has to be passed IN rather than `.overlay`-ed on afterwards:
    /// `.glassEffect` draws the material over the view it modifies, so an
    /// overlay applied to the surface ends up UNDER the glass and disappears
    /// (verified on device — the tinted disc rendered with no glyph, pixel
    /// variance ~1.2 across its centre). Putting the icon inside means the glass
    /// is the background and the glyph rides on top of it.
    ///
    /// iOS 26+: `.glassEffect(.regular[.tint], in: .circle)`. The old manual
    /// `.shadow` is dropped on that path on purpose — Liquid Glass renders its
    /// own shadow/edge, and stacking the hand-rolled one on top reads as a dark
    /// halo rather than depth. Sub-26 keeps the original opaque circle AND its
    /// shadow, unchanged.
    ///
    /// Unlike `FolderSurface`, live glass is safe here: the FAB floats in a
    /// `safeAreaInset` over a stable backdrop and never scrolls past
    /// heterogeneous content, so the flicker that forced that type onto a
    /// sampled constant does not apply.
    @ViewBuilder
    /// [T-ios-crash-objectdestroy-fab-uaf] `static`, deliberately.
    ///
    /// This is a pure function of its parameters — it reads no instance state.
    /// But as an INSTANCE method, calling it from inside `DraggableFAB`'s
    /// stored `label` closure captured `self`, which drags an entire
    /// ContentView struct copy into that closure's heap context. When SwiftUI
    /// tears the graph down it releases the closure, destroying the stale copy
    /// field by field — and its `@State` boxes are already gone. That is the
    /// `objectdestroy.90Tm` crash (owner: ContentView), still arriving on
    /// 1.14(21) after `e3579b381` fixed only the `onTap` half.
    ///
    /// Making it static removes the last `self` capture from `label`: every
    /// other reference in there is `Self.`-qualified, a singleton, or the
    /// `fabActions` channel, and `Namespace.ID` is a value type that copies.
    ///
    /// Keep it static. Adding an instance reference here silently reintroduces
    /// the capture and the crash.
    private static func fabCircleSurface<Icon: View>(
        tint: Color?,
        fallbackFill: Color,
        fallbackShadowOpacity: Double,
        @ViewBuilder icon: () -> Icon
    ) -> some View {
        if #available(iOS 26.0, *) {
            icon()
                .frame(width: 56, height: 56)
                .glassEffect(
                    tint.map { Glass.regular.tint($0) } ?? Glass.regular,
                    in: .circle
                )
                // [T-fab-glass-contextmenu-regression] Without this the long-press
                // menu on the new-chat FAB stops opening.
                //
                // The pre-glass label was `Circle().fill(...)`, a filled shape,
                // so its hit-test region was the whole 56x56 disc and
                // `.contextMenu` (attached to that same view) picked up a
                // long-press anywhere on the button. The glass version's content
                // is a bare `Image` — `.frame` only reserves space, and
                // `.glassEffect` draws a material without contributing a
                // hit-testable shape — so the only interactive pixels left were
                // the glyph's own strokes. A long press on the surrounding
                // (visually filled) area hit nothing and no menu appeared.
                //
                // Tapping still worked, which is what made this look like a
                // gesture-priority fight with glassEffect rather than a hit-test
                // hole: DraggableFAB re-applies `.frame` and `.onTapGesture` at
                // ITS level, one layer out, so taps were being caught there.
                // `.contextMenu` is the only one of the three attached inside.
                //
                // Restoring an explicit circular content shape gives the glass
                // surface the same hit region the filled Circle had. Applied
                // AFTER glassEffect so it covers the rendered disc.
                .contentShape(.circle)
                // …and the same shape again for the context-menu PREVIEW.
                // `.contentShape(_:)` only sets the INTERACTION region; the
                // lifted platter resolves its shape separately and otherwise
                // falls back to the view's rectangular bounds, which is what
                // showed a grey rounded-rect slab peeking out from under the
                // circular button on long press. `ChatMessageRow` already
                // declares the two shapes separately for the same reason.
                .contentShape(Circle())
        } else {
            // [T-glass-buttons] 只要一个圆圈：系统材质做实时模糊（滑动时能看到
            // 下面的内容被虚化），不描边、不投影、不加外框。
            Circle()
                .fill(.ultraThinMaterial)
                .overlay { icon() }
                .shadow(color: .black.opacity(0.18), radius: 6, x: 0, y: 2)
        }
    }

    @ViewBuilder
    private var fabRow: some View {
        // [T-fab-glass-contextmenu-regression] NO GlassEffectContainer here.
        //
        // The row was briefly wrapped in `GlassEffectContainer(spacing: 10)` so the
        // search FAB and the expanded search bar (which share a `glassEffectID`)
        // would morph into one another like the system Dock. That container is what
        // broke the new-chat FAB's long-press "New Chat with Group" menu.
        //
        // Verified on device by A/B-ing the view tree with the debug inspector, same
        // screen both times, looking for views owning a `UIContextMenuInteraction`:
        //   with the container:  [WKContentView, UpdateCoalescingCollectionView]
        //   without it:          [WKContentView, HostingView, UpdateCoalescingCollectionView]
        // The `HostingView` that hosts this row only gets its context-menu
        // interaction when the container is absent — inside it, SwiftUI never
        // materialises one, so no long press can ever raise the menu no matter how
        // the hit region is shaped. (That is why the earlier `.contentShape(.circle)`
        // fix did not help: it widened a hit region for an interaction that was
        // never created.)
        //
        // Dropping the container costs only the FAB→search-bar morph animation,
        // which falls back to the scale+opacity transition the row already declares.
        // The glass MATERIAL is unaffected — `.glassEffect` does not require a
        // container, and the FABs still render as glass (verified by screenshot).
        fabRowContent
    }

    @ViewBuilder
    private var fabRowContent: some View {
        ZStack {
            // New chat FAB (draggable)
            DraggableFAB(
                fabOnLeft: $fabOnLeft,
                dragOffset: $fabDragOffset,
                didDrag: $fabDidDrag
            ) { [fabActions] in
                // [T-ios-crash-objectdestroy-fab-uaf] Capture ONLY the channel,
                // never self. The drag guard moved to the receiver, which reads
                // the live @State rather than a captured copy.
                fabActions.send(.newChat)
            } label: {
                Self.fabCircleSurface(
                    tint: Self.newChatGlassTint,
                    fallbackFill: Self.newChatBrandColor,
                    fallbackShadowOpacity: 0.2
                ) {
                    Image(systemName: {
                        if #available(iOS 17.0, *) { return "bubble.left.and.text.bubble.right" }
                        return "plus.message.fill"
                    }())
                        .font(.system(size: 22, weight: .semibold))
                        .foregroundStyle(Self.newChatIconColor)
                }
                    .contextMenu (menuItems: {
                        let groups = Array(ProviderConfigStore.shared.config.modelGroups.prefix(10))
                        if !groups.isEmpty {
                            Section(AppLocalized("New Chat with Group")) {
                                ForEach(groups) { group in
                                    Button { [fabActions] in
                                        fabActions.send(.newChatInGroup(group.id))
                                    } label: {
                                        Label(group.name, systemImage: "square.stack.3d.up")
                                    }
                                }
                            }
                        }
                    })
            }

            // Search FAB or inline search bar (hidden when no sessions)
            if !sessions.isEmpty {
                if showSearchBar {
                    // Inline search bar — fills space between edges, leaving room for New Chat
                    GeometryReader { geo in
                        let fabSize: CGFloat = 56
                        let edgePad: CGFloat = 16
                        let gap: CGFloat = 10
                        let barX: CGFloat = fabOnLeft
                            ? edgePad + fabSize + gap
                            : edgePad
                        let barWidth: CGFloat = geo.size.width - edgePad * 2 - fabSize - gap

                        HStack(spacing: 8) {
                            Image(systemName: "magnifyingglass")
                                .font(.system(size: 15, weight: .medium))
                                .foregroundStyle(.secondary)
                            TextField("Search chats...", text: $searchText)
                                .textFieldStyle(.plain)
                                .autocorrectionDisabled()
                                .focused($searchFocused)
                                .onChange(of: searchText) { _ in scheduleSearch() }
                            searchClearButton
                        }
                        // [T-ios-search-bar-glass-hit-hole] Trailing padding is
                        // trimmed to 8 so the X button's 32pt-wide target sits
                        // closer to the capsule edge instead of behind 18pt of
                        // dead space (the button keeps its own internal
                        // padding, so the glyph barely moves). Leading stays 18
                        // — that side holds the magnifier and needs the inset.
                        .padding(.leading, 18)
                        .padding(.trailing, 8)
                        .frame(width: barWidth, height: fabSize)
                        .modifier(SearchBarSurface())
                        // [T-ios-search-bar-glass-hit-hole] `glassEffect(in:)`
                        // RENDERS a capsule but contributes no hit region of
                        // its own, and this row sits in a `safeAreaInset` over
                        // the session List — an inset does not swallow touches
                        // where it has nothing hit-testable. So every point of
                        // the bar not covered by a real control (icon,
                        // TextField, X button) passed the touch straight
                        // through to the cell scrolling underneath and opened
                        // whatever session or folder was there.
                        //
                        // Declaring the capsule's shape restores the hit region
                        // to match what is drawn. NOTE this is necessary but
                        // not sufficient on its own: verified on device that
                        // the capsule still cannot fully consume taps (the
                        // a11y tree exposes no element for it, only its
                        // children), so the durable part of this fix is the
                        // enlarged, explicitly-shaped X target in
                        // `searchClearButton` — that is what the user actually
                        // aims at, and it now hits at all four corners.
                        .contentShape(.capsule)
                        .modifier(FABGlassMorphID(namespace: fabGlassNamespace))
                        .position(x: barX + barWidth / 2, y: fabSize / 2)
                    }
                    .transition(.asymmetric(
                        insertion: .scale(scale: 0.85, anchor: fabOnLeft ? .leading : .trailing).combined(with: .opacity),
                        removal: .scale(scale: 0.85, anchor: fabOnLeft ? .leading : .trailing).combined(with: .opacity)
                    ))
                    .onAppear { searchBarAppeared() }
                } else {
                    // Search FAB (draggable, inverted side)
                    DraggableFAB(
                        fabOnLeft: $fabOnLeft,
                        dragOffset: $searchDragOffset,
                        didDrag: $searchDidDrag,
                        inverted: true
                    ) { [fabActions] in
                        fabActions.send(.openSearch)
                    } label: {
                        Self.fabCircleSurface(
                            tint: nil,
                            fallbackFill: Color(UIColor.secondarySystemBackground),
                            fallbackShadowOpacity: 0.15
                        ) {
                            Image(systemName: "magnifyingglass")
                                .font(.system(size: 22, weight: .semibold))
                                .foregroundStyle(Color(UIColor.label))
                        }
                            .modifier(FABGlassMorphID(namespace: fabGlassNamespace))
                    }
                    .transition(.asymmetric(
                        insertion: .scale(scale: 0.85, anchor: fabOnLeft ? .leading : .trailing).combined(with: .opacity),
                        removal: .scale(scale: 0.85, anchor: fabOnLeft ? .leading : .trailing).combined(with: .opacity)
                    ))
                }
            }
        }
        .frame(height: 56)
        .padding(.bottom, 20)
    }

    // MARK: - Selectable Row

    private func selectableRow(_ session: ChatSession) -> some View {
        Button {
            if selectedIds.contains(session.id) {
                selectedIds.remove(session.id)
            } else {
                selectedIds.insert(session.id)
            }
        } label: {
            HStack(spacing: 12) {
                Image(systemName: selectedIds.contains(session.id) ? "checkmark.circle.fill" : "circle")
                    .font(.system(size: 22))
                    .foregroundStyle(selectedIds.contains(session.id) ? Color.accentColor : Color(UIColor.tertiaryLabel))
                SessionRow(session: session)
            }
            .padding(.leading, 16)
        }
        .buttonStyle(.plain)
    }

    // MARK: - Section Header

    @ViewBuilder
    private func sectionHeader(index: Int, group: SidebarGroup) -> some View {
        if isSelecting {
            let groupIds = Set(group.ids).union(group.collapsedIds)
            let allSelected = !groupIds.isEmpty && groupIds.isSubset(of: selectedIds)
            Button {
                if allSelected {
                    selectedIds.subtract(groupIds)
                } else {
                    selectedIds.formUnion(groupIds)
                }
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: allSelected ? "checkmark.circle.fill" : "circle")
                        .font(.system(size: 18))
                        .foregroundStyle(allSelected ? Color.accentColor : Color(UIColor.tertiaryLabel))
                    // group.label is a stable English key (used for logic like
                    // == "Pinned"); localize only at display via LocalizedStringKey.
                    // Folder names are user data — render verbatim, not as a key.
                    if group.folderId != nil {
                        Text(group.label)
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(Color(UIColor.secondaryLabel))
                    } else {
                        Text(LocalizedStringKey(group.label))
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(Color(UIColor.secondaryLabel))
                    }
                }
                .textCase(nil)
            }
            .buttonStyle(.plain)
        } else if index > 0 || group.label == "Pinned" {
            HStack(spacing: 4) {
                if group.label == "Pinned" {
                    Image(systemName: "pin.fill")
                        .font(.system(size: 10))
                        .foregroundStyle(Color(UIColor.secondaryLabel))
                }
                // group.label stays an English key for logic; LocalizedStringKey
                // resolves the display string per system language.
                Text(LocalizedStringKey(group.label))
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(Color(UIColor.secondaryLabel))
            }
            .textCase(nil)
            .background(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(dropTargetFolderId == "" ? Color.accentColor.opacity(0.18) : Color.clear)
            )
            .contentShape(Rectangle())
            .onDrop(of: [SidebarDragTickets.typeIdentifier], isTargeted: sidebarTarget("")) { providers in
                acceptSidebarMove(providers, to: nil)
            }
            // Dropping on a date-bucket header moves the sessions OUT of any
            // folder — the drag gesture works both directions, otherwise
            // moving out would still require a trip through the menu.
        }
    }

    /// Display aggregates for the Move-to-Group picker rows: the same
    /// composed icon glyphs and member count the home group card shows, plus
    /// the subtitle context — the folder's description when one is set,
    /// otherwise the newest member's title (mirroring the card's summary).
    /// Computed once per sheet presentation, not per row.
    private func folderPickerItems() -> [FolderPickerSheet.FolderItem] {
        let byFolder = Dictionary(grouping: sessions.filter { $0.folderId != nil },
                                  by: { $0.folderId! })
        return folders.map { folder in
            let m = (byFolder[folder.id] ?? []).sorted { $0.updatedAt > $1.updatedAt }
            // Top-3 DISTINCT category glyphs by recency — same rule as
            // groupedSessionIDs, so the picker icon matches the home card.
            var glyphs: [FolderGlyph] = []
            var seenCategories = Set<String>()
            for s in m where seenCategories.insert(s.category ?? "").inserted {
                let icon = sessionCategoryIcon(for: s.category)
                glyphs.append(FolderGlyph(systemName: icon.systemName, color: icon.color))
                if glyphs.count == 3 { break }
            }
            let desc = folder.desc?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            return FolderPickerSheet.FolderItem(
                folder: folder,
                glyphs: glyphs,
                count: m.count,
                subtitle: desc.isEmpty ? m.first.flatMap { session in
                    guard !searchLocks.appIsLocked, !searchLocks.showPrivacyScreen,
                          !searchLocks.isVisuallyLocked(session.id) else { return nil }
                    return session.title
                } : desc)
        }
    }

    /// Folder section header: composed icon + name + count + collapse chevron,
    /// with the collapsed-state status passthrough (running / paused / unread).
    ///
    /// The status badges appear ONLY when collapsed: expanded members carry
    /// their own indicators, and duplicating them in the header would leave
    /// the user guessing which row a header "!" refers to. Collapsing is what
    /// hides the members' state — that's exactly when a proxy is needed.
    /// Folder card mirroring SessionRow's frame — same 44pt icon circle, same
    /// title/subtitle stack, same trailing date column — so a folder reads as
    /// the same species of thing as a session. Only the content differs:
    /// composed member-glyph icon, folder name, and a "N chats · latest
    /// title" summary where a session shows its last message.
    /// `scrollProxy` is forwarded to `toggleFolderCollapsed` so an expand can
    /// re-anchor this header after the accordion removes the previously-open
    /// folder's rows ([T-ios-folder-accordion-scroll-anchor]).
    private func folderSectionHeader(_ group: SidebarGroup, scrollProxy: ScrollViewProxy? = nil) -> some View {
        // Content + onTapGesture instead of a Button: the Button's own
        // long-press handling raced the contextMenu recognizer on some
        // platforms (long-press on the card did not reliably pop the menu).
        // With a bare tap gesture the long-press belongs to the contextMenu
        // alone; the accessibility action keeps the card activatable for
        // AX clients and the debug tap harness.
        HStack(spacing: 8) {
                FolderPhotoIcon(folderId: group.folderId ?? "", glyphs: group.glyphs)
                    // Same overlay corners as SessionRow: spinner ring for
                    // running, bottom-trailing badge for paused, top-trailing
                    // red dot for unread — the symbols the user already knows
                    // from session rows, in the positions they know them.
                    // Collapsed-only: expanded members carry their own
                    // indicators, and a header copy would leave the user
                    // guessing which row it refers to.
                    .overlay {
                        if group.isCollapsed && group.anyActive {
                            SpinningRing(color: group.glyphs.first?.color ?? .gray)
                                .frame(width: 42, height: 42)
                        }
                    }
                    .overlay(alignment: .bottomTrailing) {
                        if group.isCollapsed && group.anyPaused {
                            ZStack {
                                Circle().fill(Color(UIColor.systemBackground))
                                    .frame(width: 16, height: 16)
                                Image(systemName: "exclamationmark.circle.fill")
                                    .font(.system(size: 13))
                                    .foregroundStyle(.orange)
                            }
                            .offset(x: 2, y: 2)
                        }
                    }
                    .overlay(alignment: .topLeading) {
                        if group.isCollapsed { WaitingAskBadge(members: group.askMemberIds) }
                    }
                    .overlay(alignment: .topTrailing) {
                        if group.isCollapsed && group.anyUnread {
                            Circle()
                                .fill(Color.red)
                                .frame(width: 8, height: 8)
                                .offset(x: -1, y: 1)
                        }
                    }

                VStack(alignment: .leading, spacing: 4) {
                    // Folder names are user data — verbatim Text, never a
                    // LocalizedStringKey lookup.
                    Text(SessionRow.highlightedAttributedString(text: group.label, query: isSearching ? searchText : "", baseColor: Color(UIColor.label)))
                        .font(.system(size: 16, weight: .semibold))
                        .foregroundStyle(Color(UIColor.label))
                        .lineLimit(1)
                    Group {
                        if isSearching, group.isCollapsed, group.totalCount > 0 {
                            Text("\(group.totalCount) matches hidden")
                        } else if isSearching {
                            Text("\(group.totalCount) matching chats")
                        } else if let title = group.summaryTitle, let sid = group.summarySessionId,
                                  !searchLocks.appIsLocked, !searchLocks.showPrivacyScreen,
                                  !searchLocks.isVisuallyLocked(sid) {
                            Text("\(group.totalCount) chats · \(title)")
                        } else if group.totalCount > 0 {
                            Text("\(group.totalCount) chats")
                        } else {
                            Text("Empty group")
                        }
                    }
                    .font(.system(size: 14))
                    .foregroundStyle(Color(UIColor.secondaryLabel))
                    .lineLimit(1)
                }

                Spacer(minLength: 1)

                VStack(alignment: .trailing, spacing: 6) {
                    if let date = group.latestDate {
                        Text(SessionRow.relativeDateImpl(date))
                            .font(.system(size: 13))
                            .foregroundStyle(Color(UIColor.tertiaryLabel))
                    }
                    HStack(spacing: 4) {
                        if group.isFolderPinned {
                            Image(systemName: "pin.fill")
                                .font(.system(size: 10))
                                .foregroundStyle(Color(UIColor.tertiaryLabel))
                        }
                        Image(systemName: "chevron.down")
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(Color(UIColor.tertiaryLabel))
                            .rotationEffect(.degrees(group.isCollapsed ? -90 : 0))
                    }
                }
            }
            // Inner 10 + outer 6 = 16pt — the same lead as SessionRow's
            // horizontal padding, so the folder icon's left edge and (via the
            // shared 44pt icon frame + 8pt spacing) the folder TITLE both sit
            // exactly on the session rows' alignment grid.
            .padding(.horizontal, 10)
            .padding(.vertical, 10)
            .textCase(nil)
            .contentShape(Rectangle())
            // Mini-bar trigger: only an EXPANDED, populated group needs its
            // header tracked (a collapsed card scrolling away is just a card).
            .background {
                if let fid = group.folderId, !group.isCollapsed, group.hasMemberRows {
                    FolderHeaderVisibilityProbe(
                        folderId: fid,
                        thresholdY: folderMiniBarTopY,
                        onVisibilityChange: setFolderHeaderOffscreen)
                }
            }
            .modifier(FolderCardBackground(
                isDropTarget: dropTargetFolderId == group.folderId,
                isExpanded: !group.isCollapsed && group.hasMemberRows))
            // Outer insets float the rounded card inside the list width —
            // the inset frame is what separates it from the full-bleed
            // session rows at a glance. (The glass/pre-26 card is what the
            // pinned header shows while its members scroll under; rows
            // passing through the 12pt gutters is the standard floating-
            // header look, not the ghosting the old opaque background fixed.)
            // 6pt matches the splitList selection highlight's horizontal
            // inset, so the folder container and a selected member row share
            // the same left/right edges instead of the container overhanging.
            .padding(.horizontal, 6)
            .padding(.top, 4)
            // Expanded: no bottom gap — the card welds onto the first member
            // row's container segment.
            .padding(.bottom, (group.isCollapsed || !group.hasMemberRows) ? 4 : 0)
        .onTapGesture {
            if let fid = group.folderId { toggleFolderCollapsed(fid, scrollProxy: scrollProxy) }
        }
        .accessibilityAddTraits(.isButton)
        .accessibilityAction {
            if let fid = group.folderId { toggleFolderCollapsed(fid, scrollProxy: scrollProxy) }
        }
        // [T-ios-folder-accordion-scroll-anchor] Record this header's on-screen
        // position so the accordion can decide whether a scroll correction is
        // needed. Unlike FolderHeaderVisibilityProbe (mini-bar, expanded folders
        // only) this tracks EVERY header including collapsed ones — the folder
        // about to be expanded is collapsed at the moment of the tap, so its
        // pre-toggle position is exactly what has to be known.
        //
        // A background GeometryReader: it reads the row's own frame without
        // participating in its layout, so no sizing behaviour changes.
        .background {
            if let fid = group.folderId {
                GeometryReader { geo in
                    Color.clear
                        .onAppear { folderHeaderTopY[fid] = geo.frame(in: .global).minY }
                        .onChange(of: geo.frame(in: .global).minY) { folderHeaderTopY[fid] = $0 }
                }
            }
        }
        // ScrollViewReader anchor for the mini-bar's "back to header" jump.
        .id("folderHeader-\(group.folderId ?? "")")
        .listRowInsets(EdgeInsets())
        .contextMenu (menuItems: {
            if let fid = group.folderId, let folder = folders.first(where: { $0.id == fid }) {
                Button {
                    Task { @MainActor in
                        await ChatStore.shared.toggleFolderPin(fid)
                        refreshSessionList()
                    }
                } label: {
                    Label(LocalizedStringKey(folder.isPinned ? "Unpin" : "Pin"),
                          systemImage: folder.isPinned ? "pin.slash" : "pin")
                }
                SidebarIconMenu(target: .folder(fid), actions: menuActions)
                Button {
                    renameFolderText = folder.name
                    // [T-folder-rename-desc-wipe] Seed the description too.
                    // Both fields are shared @State that outlive the dialog, and
                    // `onRename` ALWAYS passes the desc field through (empty
                    // clears the stored value, by design). Leaving this unseeded
                    // meant the field opened blank — or holding whatever was
                    // typed for a previously renamed folder — so a rename that
                    // only touched the NAME silently wiped that folder's
                    // description. Repeat across folders and every description
                    // disappears, which reads as "renaming one group overwrote
                    // them all".
                    renameFolderDesc = folder.desc ?? ""
                    folderToRename = folder
                } label: {
                    Label("Edit Group", systemImage: "square.and.pencil")
                }
                Button {
                    folderToConfigure = folder
                } label: {
                    Label("分组配置（本机候选）", systemImage: "slider.horizontal.3")
                }
                Button {
                    newChatInFolder(fid)
                } label: {
                    Label("New Chat in Group", systemImage: "plus.bubble")
                }
                Divider()
                // Dissolve is deliberately NOT destructive-tinted: it touches
                // no user data (sessions move back to the main list). Tinting
                // it red would train the eye to read it as the deleting item.
                Button {
                    folderToDissolve = folder
                } label: {
                    Label("Dissolve Group", systemImage: "folder.badge.minus")
                }
                Divider()
                // The one destructive item, last, with the count in the title
                // so the consequence is visible in the menu itself, not only
                // in the confirmation sheet.
                Button(role: .destructive) {
                    requestDeleteFolderWithSessions(folder)
                } label: {
                    Label("Delete Group & \(group.totalCount) Sessions", systemImage: "trash")
                }
            }
        })
        .onDrop(of: [SidebarDragTickets.typeIdentifier] + SidebarDroppedFiles.types, isTargeted: sidebarTarget(group.folderId ?? "")) { providers in
            guard let fid = group.folderId, !fid.isEmpty else { return false }
            return acceptFolderDrop(providers, folder: fid)
        }
    }

    /// Bind by the exact draft id so unrelated or abandoned drafts cannot
    /// inherit this folder. The VM persists this intent before its first run.
    private func initialFolderId(forDraft id: String) -> String? {
        guard Self.isNewSessionId(id), let pending = pendingFolderDraft,
              pending.draftId == id else { return nil }
        return pending.folderId
    }

    /// UI bookkeeping / legacy fallback for the just-promoted draft. Runtime
    /// creation must persist initialFolderId before its first request; this
    /// notification is asynchronous and is NOT a memory-isolation boundary.
    /// Separate from draft-bookkeeping onReceive (gated on isWideLayout) because
    /// this must run on iPhone too. The notification can arrive off-main
    /// (ChatStore actor executor) — all state access happens inside the
    /// MainActor hop. Extracted to a method so the body's modifier chain
    /// stays type-checkable.
    private func handleSessionCreatedForPendingFolder(_ note: Notification) {
        guard let newId = note.object as? String else { return }
        let noteDraftId = (note.userInfo as? [String: String])?["draftId"]
        Task { @MainActor in
            guard let pending = pendingFolderDraft else { return }
            // A delayed promotion from an earlier draft cannot erase the new one.
            guard noteDraftId == pending.draftId else { return }
            pendingFolderDraft = nil
            _ = await ChatStore.shared.setInitialFolderIfUnfiled(pending.folderId, forSession: newId)
            refreshSessionList()
        }
    }

    /// Folder-header menu: start a new chat that lands inside the folder.
    /// pendingFolderDraft is passed as initialFolderId into the draft VM, which
    /// must file the promoted session before its first request. The notification
    /// handler is only UI bookkeeping / legacy fallback. Auto-expand the group.
    private func newChatInFolder(_ folderId: String) {
        folderInbox.invalidate()
        newChatInFolder(folderId, draftId: Self.makeNewSessionId())
    }

    private func newChatInFolder(_ folderId: String, draftId: String) {
        if isSearching { searchCollapsedFolderIds.remove(folderId) }
        else if collapsedFolderIds.contains(folderId) { toggleFolderCollapsed(folderId) }
        pendingFolderDraft = (draftId: draftId, folderId: folderId)
        switchToSession(draftId)
    }

    /// Folder-header menu: delete the folder AND every member session. Reuses
    /// the multi-select delete chain (computeDeleteInfo → DeleteConfirmSheet →
    /// deleteSelectedSessions) rather than a bespoke path — the delete chain
    /// owns session files, tombstones and sync, and re-implementing it would
    /// mean re-earning its correctness.
    private func requestDeleteFolderWithSessions(_ folder: ChatFolder) {
        let memberIds = Set(sessions.filter { $0.folderId == folder.id }.map(\.id))
        selectedIds = memberIds
        pendingDeleteFolderId = folder.id
        deleteInfo = nil
        isComputingDelete = true
        showDeleteConfirm = true
        Task { @MainActor in
            let info = await Self.computeDeleteInfoExpanded(for: memberIds)
            deleteInfo = info
            isComputingDelete = false
        }
    }

    // MARK: - Selection Toolbar

    private var selectionToolbar: some View {
        HStack(spacing: 0) {
            Menu {
                Button {
                    exportSessions(ids: selectedIds, format: .json)
                } label: {
                    Label("JSON", systemImage: "doc.text")
                }
                Button {
                    exportSessions(ids: selectedIds, format: .plainText)
                } label: {
                    Label("Plain Text", systemImage: "text.alignleft")
                }
            } label: {
                VStack(spacing: 4) {
                    Image(systemName: "square.and.arrow.up")
                        .font(.system(size: 20))
                    Text("Export")
                        .font(.caption2)
                }
                .frame(maxWidth: .infinity)
            }
            .disabled(selectedIds.isEmpty)

            Button {
                let anyFiled = sessions.contains { selectedIds.contains($0.id) && $0.isFiled }
                folderPickerRequest = FolderPickerRequest(
                    sessionIds: selectedIds, fromMultiSelect: true, anyFiled: anyFiled)
            } label: {
                VStack(spacing: 4) {
                    Image(systemName: "folder")
                        .font(.system(size: 20))
                    Text("Move")
                        .font(.caption2)
                }
                .frame(maxWidth: .infinity)
            }
            .disabled(selectedIds.isEmpty)

            // Force Sync is gated to iOS 17+ — CloudKit features (queryable
            // record fields, fetchRecordZoneChanges async APIs) used by the
            // v2 sync engine require iOS 17. iOS 16 users see the action bar
            // without this button rather than seeing it hit a no-op.
            // Same gate as the single-session menu — drop the action bar
            // entry entirely when iCloud sync is off.
            if #available(iOS 17.0, *), iCloudSyncEnabled {
                Button {
                    runForceSyncOnSelection()
                } label: {
                    VStack(spacing: 4) {
                        Image(systemName: forceSyncInFlight ? "arrow.triangle.2.circlepath" : "icloud.and.arrow.up")
                            .font(.system(size: 20))
                        Text("Force Sync")
                            .font(.caption2)
                    }
                    .frame(maxWidth: .infinity)
                }
                .disabled(selectedIds.isEmpty || forceSyncInFlight)
            }

            Button(role: .destructive) {
                deleteInfo = nil
                isComputingDelete = true
                showDeleteConfirm = true
                let ids = selectedIds
                Task { @MainActor in
                    let info = await Self.computeDeleteInfoExpanded(for: ids)
                    deleteInfo = info
                    isComputingDelete = false
                }
            } label: {
                VStack(spacing: 4) {
                    Image(systemName: "trash")
                        .font(.system(size: 20))
                    Text("Delete")
                        .font(.caption2)
                }
                .frame(maxWidth: .infinity)
                .foregroundStyle(selectedIds.isEmpty ? Color.gray : Color.red)
            }
            .disabled(selectedIds.isEmpty)
        }
        .padding(.vertical, 10)
        .background(Color(UIColor.tertiarySystemFill))
    }

    /// Force-sync the given sessions: bumps each session, its messages,
    /// compact markers, and SessionFiles into the v2 dirty queue, and
    /// tells SyncCore to push immediately. Shows a transient
    /// confirmation toast with the total record count and auto-
    /// dismisses selection mode if engaged.
    ///
    /// Pass `singleSession` for the row-level swipe-action / context-
    /// menu path; falls back to `selectedIds` for the multi-select
    /// toolbar.
    private func runForceSyncOnSelection(singleSession: String? = nil) {
        let ids: Set<String> = singleSession.map { Set([$0]) } ?? selectedIds
        guard !ids.isEmpty, !forceSyncInFlight else { return }
        forceSyncInFlight = true
        Task {
            var totalMarked = 0
            for sid in ids {
                let n = await ChatStore.shared.forceSyncSession(sid)
                totalMarked += n
            }
            // Kick the v2 transport so the freshly-marked rows leave
            // local SQLite in this minute rather than waiting for the
            // ambient debounce.
            if #available(iOS 17.0, *) {
                await MainActor.run { SyncCore.shared.scheduleSend(delay: 0.5) }
            }
            await MainActor.run {
                let sessionCount = ids.count
                forceSyncToast = AppLocalizedFormat("Marked %lld sessions (%lld records) for sync. iCloud is syncing now.", Int64(sessionCount), Int64(totalMarked))
                forceSyncInFlight = false
                if singleSession == nil {
                    // Multi-select path also exits selection mode for the user.
                    isSelecting = false
                    selectedIds.removeAll()
                }
            }
            try? await Task.sleep(nanoseconds: 4_000_000_000)
            await MainActor.run {
                if forceSyncToast != nil { forceSyncToast = nil }
            }
        }
    }

    /// Force Pull a single session from iCloud: queries cloud for the
    /// session's MessageV2 / CompactMarkerV2 / SessionV2 records, and
    /// only commits the local swap if cloud returned a non-empty set.
    /// Reuses the toast banner from runForceSyncOnSelection.
    private func runForcePullOnSession(_ sessionId: String) {
        guard !forceSyncInFlight else { return }
        forceSyncInFlight = true
        forceSyncToast = AppLocalized("Pulling from iCloud…")
        // [T-ios-sessionrow-destroy-crash] Isolate the whole Task to @MainActor.
        // This is the site 6687cf1a (T-ios-state-publish-offmain-crash) MISSED:
        // a bare `Task {}` started from this non-isolated func inherits a
        // background cooperative thread, so the `sessions =` @State write after
        // the `forcePullSession` actor-hop await lands off-main → it concurrently
        // mutates the [ChatSession] AttributeGraph state while the main thread is
        // mid-transaction destroying the old SessionRow value graph (the crash:
        // BodyAccessor.setBody → assignWithCopy for Button → release →
        // `outlined destroy of SessionRow` → freed ChatSession backing). Forcing
        // the Task onto MainActor makes the @State write main-thread, matching
        // every other session-write site fixed in 6687cf1a.
        Task { @MainActor in
            let outcome = await ChatStore.shared.forcePullSession(sessionId: sessionId)
            switch outcome {
            case .applied(let pulled, let deleted):
                forceSyncToast = AppLocalizedFormat("Pulled %lld records · removed %lld local", Int64(pulled), Int64(deleted))
            case .cloudEmpty:
                forceSyncToast = AppLocalized("iCloud has no records for this chat — local messages preserved")
            case .failed(let msg):
                forceSyncToast = AppLocalizedFormat("Force Pull failed: %@ — local messages preserved", msg)
            }
            forceSyncInFlight = false
            // Refresh sessions so any title/updatedAt that came down from
            // the SessionV2 record reflects in the list.
            refreshSessionList()
            try? await Task.sleep(nanoseconds: 4_000_000_000)
            if forceSyncToast != nil { forceSyncToast = nil }
        }
    }

    // MARK: - Delete Info

    struct DeleteInfo {
        let sessionCount: Int
        /// [T-child-delete-storage] Hidden agent child sessions that go with
        /// the selected ones — counted separately so the sheet can say so.
        var childCount: Int = 0
        let fileNames: [String]   // first 3 file names
        let totalFileCount: Int
        let totalSize: Int64      // bytes

        var formattedSize: String {
            ByteCountFormatter.string(fromByteCount: totalSize, countStyle: .file)
        }
    }

    /// [T-child-delete-storage] Expand the user's selection to everything
    /// that will actually be deleted (descendant agent sessions included),
    /// then measure. The database share uses the ALL-sessions count
    /// (children included) as denominator for a numerator that also
    /// includes children — one consistent basis.
    private static func computeDeleteInfoExpanded(for selected: Set<String>) async -> DeleteInfo {
        let expanded = await ChatStore.shared.sessionIdsWithDescendants(selected)
        let total = await ChatStore.shared.sessionCount()
        let childCount = max(0, expanded.count - selected.count)
        return await Task.detached {
            var info = Self.computeDeleteInfo(for: Set(expanded), totalSessions: total)
            info.childCount = childCount
            return info
        }.value
    }

    private nonisolated static func computeDeleteInfo(for ids: Set<String>, totalSessions: Int) -> DeleteInfo {
        let fm = FileManager.default
        let libBase = fm.urls(for: .libraryDirectory, in: .userDomainMask).first!
        let minisBase = libBase.appendingPathComponent("MinisChat/minis", isDirectory: true)
        let dbPath = libBase.appendingPathComponent("MinisChat/minis.db")

        var totalSize: Int64 = 0

        // Estimate DB size contribution (rough: divide DB size by total sessions)
        let totalSessions = max(totalSessions, 1)
        if let dbAttrs = try? fm.attributesOfItem(atPath: dbPath.path),
           let dbSize = dbAttrs[.size] as? Int64 {
            totalSize += dbSize * Int64(ids.count) / Int64(totalSessions)
        }

        let m = SessionStorageCleanup.measure(ids, minisBase: minisBase)
        totalSize += m.bytes

        return DeleteInfo(
            sessionCount: ids.count,
            fileNames: m.sampleNames,
            totalFileCount: m.fileCount,
            totalSize: totalSize
        )
    }

    // MARK: - Actions

    private func deleteSession(_ session: ChatSession) {
        // "Currently displayed" must use the same matching as the sidebar
        // highlight (isSessionHighlighted): a session created from a draft this
        // run keeps selectedSessionId at the DRAFT id while the sidebar row
        // carries the real id (newSessionRealId). Comparing only
        // selectedSessionId == session.id missed that case, so deleting the
        // conversation being viewed left the detail pane showing dead content
        // (user report: iPad/macOS split view). Clearing the selection resets
        // the detail pane to the empty state; onChange(selectedSessionId)
        // clears the draft tracking ids.
        if isSessionHighlighted(session.id) {
            selectedSessionId = nil
        }
        withAnimation {
            applySessions(sessions.filter { $0.id != session.id })
        }
        Task { @MainActor in
            await Self.tearDownForDeletion([session.id])
            await ChatStore.shared.deleteSession(session.id)
        }
    }

    /// [T-child-delete-storage] Before the rows go: stop every running agent
    /// under these sessions and drop their in-memory state, for the
    /// selection AND its descendants (the store's delete funnel removes rows
    /// and the whole per-session directory for each of them).
    private static func tearDownForDeletion(_ ids: Set<String>) async {
        let all = await ChatStore.shared.sessionIdsWithDescendants(ids)
        for sid in all {
            AgentJobRegistry.shared.cancelAll(parent: sid, reason: "sessionDeleted")
            AgentJobRegistry.shared.cancelAll(session: sid, reason: "sessionDeleted")
            ViewModelCache.shared.remove(sessionId: sid)
            BrowserUseOffloadBridge.releasePool(forSession: sid)
        }
    }

    private func deleteSelectedSessions() {
        let ids = selectedIds
        // Same draft-id-aware matching as deleteSession: clear the selection
        // when ANY deleted id is the one currently displayed (including a
        // draft-created session whose selection id differs from its row id).
        if ids.contains(where: { isSessionHighlighted($0) }) {
            selectedSessionId = nil
        }
        withAnimation {
            applySessions(sessions.filter { !ids.contains($0.id) })
        }
        // Clear deleteInfo to signal onDismiss that deletion occurred;
        // isSelecting and selectedIds are reset in sheet's onDismiss to avoid animation conflicts.
        deleteInfo = nil
        let folderToDrop = pendingDeleteFolderId
        pendingDeleteFolderId = nil
        Task { @MainActor in
            await Self.tearDownForDeletion(ids)
            for id in ids {
                await ChatStore.shared.deleteSession(id)
            }
            // Delete-all-in-folder: the folder is empty now; dissolving it
            // just drops the row (and pushes the FolderV2 tombstone).
            if let fid = folderToDrop {
                _ = await ChatStore.shared.dissolveFolder(fid)
                await MainActor.run { refreshSessionList() }
            }
        }
    }

    /// Remove persistent minis files for a session (Library/MinisChat/minis/<sessionId>/).
    private func regenerateTitle(for session: ChatSession) {
        regenerateTitle(sessionId: session.id)
    }

    private func regenerateTitle(sessionId: String) {
        guard regeneratingTitleSessionId == nil else { return }
        regeneratingTitleSessionId = sessionId

        // [T-ios-state-publish-offmain-crash] @MainActor for the @State writes
        Task { @MainActor in
            defer { regeneratingTitleSessionId = nil }
            do {
                try await AIChatViewModel.regenerateSessionTitle(sessionId: sessionId)
                refreshSessionList()
            } catch {
                AppLogger(category: "RegenerateTitle").error(
                    "session=\(sessionId) failed: \(error.localizedDescription) — \(String(describing: error))"
                )
            }
        }
    }

    enum ExportFormat { case json, plainText }

    private func exportSessions(ids: Set<String>, format: ExportFormat) {
        let targetSessions = sessions.filter { ids.contains($0.id) }
        guard !targetSessions.isEmpty else { return }

        isExporting = true
        exportProgress = (0, 0)

        let isMulti = targetSessions.count > 1

        Task.detached(priority: .userInitiated) {
            let ext: String
            switch format {
            case .json: ext = "json"
            case .plainText: ext = "txt"
            }

            // Per-export workspace under tmp
            let tmpRoot = FileManager.default.temporaryDirectory
                .appendingPathComponent("minis-export-\(UUID().uuidString)", isDirectory: true)
            let workDir = tmpRoot.appendingPathComponent("payload", isDirectory: true)
            do {
                try FileManager.default.createDirectory(at: workDir, withIntermediateDirectories: true)
            } catch {
                await MainActor.run { isExporting = false; exportProgress = nil }
                return
            }

            let baseName: String
            if ids.count == 1, let title = targetSessions.first?.title {
                baseName = title.prefix(60)
                    .replacingOccurrences(of: "/", with: "-")
                    .replacingOccurrences(of: ":", with: "-")
            } else {
                baseName = "minis-sessions-\(ids.count)"
            }
            let payloadURL = workDir.appendingPathComponent("\(baseName).\(ext)")

            // No cheap per-session count available; progress total grows as
            // each session loads (handled inside the stream functions).
            await MainActor.run { exportProgress = (0, 0) }

            let summary: ExportSummary
            do {
                switch format {
                case .json:
                    summary = try await Self.streamExportAsJSON(
                        targetSessions, to: payloadURL,
                        progress: { done, total in
                            Task { @MainActor in exportProgress = (done, total) }
                        }
                    )
                case .plainText:
                    summary = try await Self.streamExportAsPlainText(
                        targetSessions, to: payloadURL,
                        progress: { done, total in
                            Task { @MainActor in exportProgress = (done, total) }
                        }
                    )
                }
            } catch {
                try? FileManager.default.removeItem(at: tmpRoot)
                await MainActor.run { isExporting = false; exportProgress = nil }
                return
            }

            // Zip the workDir (single file inside, but zip wrapping keeps spec contract
            // and shrinks large text payloads significantly).
            let zipURL = tmpRoot.appendingPathComponent("\(baseName).zip")
            let finalURL: URL
            do {
                try await Self.createZip(from: workDir, to: zipURL)
                finalURL = zipURL
            } catch {
                // Fall back to raw payload if zipping failed.
                finalURL = payloadURL
            }

            // Compute summary metadata
            var summaryWithSize = summary
            summaryWithSize.format = ext.uppercased()
            summaryWithSize.sessionCount = targetSessions.count
            if let attrs = try? FileManager.default.attributesOfItem(atPath: finalURL.path),
               let size = attrs[.size] as? Int64 {
                summaryWithSize.fileSizeBytes = size
            }

            // Delay so context menu dismiss animation finishes
            try? await Task.sleep(nanoseconds: 600_000_000)

            await MainActor.run {
                isExporting = false
                exportProgress = nil
                exportFileURL = finalURL
                // [T-export-preview-blank] Preview the raw payload, not the zip.
                // `finalURL` is normally the .zip (that is what gets shared/saved);
                // decoding it as UTF-8 always fails, which is why the preview pane
                // was blank. The uncompressed payload is still sitting in workDir —
                // createZip copies out of it and nothing deletes it on the success
                // path — so hand that to the preview. When zipping fell back,
                // finalURL IS payloadURL and the two are simply the same file.
                exportPreviewURL = payloadURL
                exportSummary = isMulti ? summaryWithSize : nil
                showExportPreview = true
            }
        }
    }

    /// Wrap a directory into a zip via NSFileCoordinator(.forUploading).
    private static func createZip(from sourceDir: URL, to zipURL: URL) async throws {
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            let coordinator = NSFileCoordinator()
            var nsError: NSError?
            coordinator.coordinate(readingItemAt: sourceDir,
                                   options: .forUploading,
                                   error: &nsError) { zippedURL in
                do {
                    if FileManager.default.fileExists(atPath: zipURL.path) {
                        try FileManager.default.removeItem(at: zipURL)
                    }
                    try FileManager.default.copyItem(at: zippedURL, to: zipURL)
                    cont.resume()
                } catch {
                    cont.resume(throwing: error)
                }
            }
            if let nsError { cont.resume(throwing: nsError) }
        }
    }

    /// Stream JSON export to disk in batches of 50 messages — avoids loading
    /// the full payload into memory. Returns aggregate summary stats.
    private static func streamExportAsJSON(
        _ targetSessions: [ChatSession],
        to fileURL: URL,
        progress: @escaping (Int, Int) -> Void
    ) async throws -> ExportSummary {
        FileManager.default.createFile(atPath: fileURL.path, contents: nil)
        guard let handle = FileHandle(forWritingAtPath: fileURL.path) else {
            throw NSError(domain: "ExportStream", code: 1)
        }
        defer { try? handle.close() }

        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let isoFmt = ISO8601DateFormatter()

        var summary = ExportSummary()
        var done = 0

        try handle.write(contentsOf: Data("[\n".utf8))
        var firstSession = true

        for session in targetSessions {
            let allMessages = await ChatStore.shared.loadMessages(sessionId: session.id)
            guard let firstUserIdx = allMessages.firstIndex(where: { $0.role == .user }) else { continue }
            let messages = Array(allMessages[firstUserIdx...])

            // Total is best-effort: at minimum we know what we've processed plus
            // this session's pending messages.
            let total = done + messages.count
            progress(done, total)

            // Per-session header
            if !firstSession { try handle.write(contentsOf: Data(",\n".utf8)) }
            firstSession = false

            var sessionHeader: [String: Any] = [
                "id": session.id,
                "modelId": session.modelId,
                "createdAt": isoFmt.string(from: session.createdAt),
                "updatedAt": isoFmt.string(from: session.updatedAt)
            ]
            if let title = session.title { sessionHeader["title"] = title }
            if let category = session.category { sessionHeader["category"] = category }

            // Write the session object opening, then stream messages array.
            let headerData = try JSONSerialization.data(withJSONObject: sessionHeader, options: [.prettyPrinted, .sortedKeys])
            // Strip the trailing "}" so we can append "messages": [...].
            guard var headerStr = String(data: headerData, encoding: .utf8) else { continue }
            if headerStr.hasSuffix("}") { headerStr.removeLast() }
            try handle.write(contentsOf: Data(headerStr.utf8))
            try handle.write(contentsOf: Data(",\n  \"messages\": [\n".utf8))

            var firstMsg = true
            var batchBuffer: [[String: Any]] = []
            batchBuffer.reserveCapacity(50)

            func flushBatch() throws {
                guard !batchBuffer.isEmpty else { return }
                for dict in batchBuffer {
                    let d = try JSONSerialization.data(withJSONObject: dict, options: [.prettyPrinted, .sortedKeys])
                    if !firstMsg { try handle.write(contentsOf: Data(",\n".utf8)) }
                    firstMsg = false
                    try handle.write(contentsOf: d)
                }
                batchBuffer.removeAll(keepingCapacity: true)
            }

            for msg in messages {
                done += 1
                if msg.isToolResultOnly { continue }

                var cleanParts: [[String: Any]] = []
                for part in msg.parts {
                    switch part {
                    case .text(let text):
                        cleanParts.append(["type": "text", "text": text])
                    case .toolUse(let tu):
                        var toolDict: [String: Any] = ["type": "tool_use", "name": tu.name]
                        if let desc = tu.description { toolDict["description"] = desc }
                        if !tu.input.isEmpty { toolDict["input"] = tu.input }
                        cleanParts.append(toolDict)
                    case .toolResult(let tr):
                        var resultDict: [String: Any] = [
                            "type": "tool_result",
                            "tool": tr.toolUseId,
                            "success": tr.success
                        ]
                        if !tr.output.isEmpty {
                            let maxLen = 2000
                            if tr.output.count > maxLen {
                                resultDict["output"] = String(tr.output.prefix(maxLen)) + "\n…[truncated]"
                            } else {
                                resultDict["output"] = tr.output
                            }
                        }
                        if let snap = tr.snapshot {
                            if let text = snap.text { resultDict["snapshot"] = text }
                            if let dur = snap.duration { resultDict["duration"] = dur }
                        }
                        cleanParts.append(resultDict)
                    case .mediaRef:
                        cleanParts.append(["type": "media", "note": "image/file attachment"])
                        summary.attachmentCount += 1
                    }
                }

                guard !cleanParts.isEmpty else { continue }

                var dict: [String: Any] = [
                    "role": msg.role.rawValue,
                    "parts": cleanParts,
                    "createdAt": isoFmt.string(from: msg.createdAt)
                ]
                if let usage = msg.tokenUsage,
                   let usageData = try? encoder.encode(usage),
                   let usageJSON = try? JSONSerialization.jsonObject(with: usageData) {
                    dict["tokenUsage"] = usageJSON
                }
                if let reasoning = msg.reasoningContent, !reasoning.isEmpty {
                    dict["reasoning"] = reasoning
                }
                batchBuffer.append(dict)

                summary.totalMessages += 1
                if summary.earliest == nil || msg.createdAt < summary.earliest! {
                    summary.earliest = msg.createdAt
                }
                if summary.latest == nil || msg.createdAt > summary.latest! {
                    summary.latest = msg.createdAt
                }

                if batchBuffer.count >= 50 {
                    try flushBatch()
                    progress(done, total)
                }
            }
            try flushBatch()

            try handle.write(contentsOf: Data("\n  ]\n}".utf8))
            progress(done, total)
        }

        try handle.write(contentsOf: Data("\n]\n".utf8))
        return summary
    }

    /// Stream plain-text export to disk — writes each message immediately
    /// so memory stays bounded regardless of session size.
    private static func streamExportAsPlainText(
        _ targetSessions: [ChatSession],
        to fileURL: URL,
        progress: @escaping (Int, Int) -> Void
    ) async throws -> ExportSummary {
        FileManager.default.createFile(atPath: fileURL.path, contents: nil)
        guard let handle = FileHandle(forWritingAtPath: fileURL.path) else {
            throw NSError(domain: "ExportStream", code: 2)
        }
        defer { try? handle.close() }

        let dateFmt = DateFormatter()
        dateFmt.dateStyle = .medium
        dateFmt.timeStyle = .short
        let timeFmt = DateFormatter()
        timeFmt.dateFormat = "HH:mm"

        var summary = ExportSummary()
        var done = 0

        for (i, session) in targetSessions.enumerated() {
            if i > 0 {
                try handle.write(contentsOf: Data(("\n\n" + String(repeating: "=", count: 60) + "\n\n").utf8))
            }
            var header = "# \(session.title ?? "Untitled")\n"
            header += "Model: \(session.modelId)\n"
            header += "Created: \(dateFmt.string(from: session.createdAt))\n"
            header += String(repeating: "-", count: 40) + "\n"
            try handle.write(contentsOf: Data(header.utf8))

            let allMessages = await ChatStore.shared.loadMessages(sessionId: session.id)
            guard let firstUserIdx = allMessages.firstIndex(where: { $0.role == .user }) else { continue }
            let messages = Array(allMessages[firstUserIdx...])
            let total = done + messages.count
            progress(done, total)

            var batchWritten = 0
            for msg in messages {
                done += 1
                if msg.isToolResultOnly { continue }

                let role = msg.role == .user ? "User" : "Minis"
                let time = timeFmt.string(from: msg.createdAt)
                var parts: [String] = []
                for part in msg.parts {
                    switch part {
                    case .text(let text):
                        if !text.isEmpty { parts.append(text) }
                    case .toolUse(let tu):
                        parts.append("[Tool: \(tu.description ?? tu.name)]")
                    case .toolResult(let tr):
                        if let snap = tr.snapshot, let text = snap.text, !text.isEmpty {
                            let preview = text.count > 200 ? String(text.prefix(200)) + "…" : text
                            parts.append("[Result: \(preview)]")
                        } else {
                            parts.append("[Result: \(tr.success ? "ok" : "failed")]")
                        }
                    case .mediaRef:
                        parts.append("[Attachment]")
                        summary.attachmentCount += 1
                    }
                }
                let body = parts.joined(separator: "\n")
                if !body.isEmpty {
                    let chunk = "\n[\(role)] \(time)\n\(body)\n---\n"
                    try handle.write(contentsOf: Data(chunk.utf8))
                    summary.totalMessages += 1
                    if summary.earliest == nil || msg.createdAt < summary.earliest! {
                        summary.earliest = msg.createdAt
                    }
                    if summary.latest == nil || msg.createdAt > summary.latest! {
                        summary.latest = msg.createdAt
                    }
                }
                batchWritten += 1
                if batchWritten >= 50 {
                    batchWritten = 0
                    progress(done, total)
                }
            }
            progress(done, total)
        }
        return summary
    }

}

// MARK: - Export Summary

struct ExportSummary {
    var format: String = ""
    var sessionCount: Int = 0
    var totalMessages: Int = 0
    var attachmentCount: Int = 0
    var earliest: Date? = nil
    var latest: Date? = nil
    var fileSizeBytes: Int64 = 0
}

// MARK: - Delete Confirm Sheet

private struct DeleteConfirmSheet: View {
    @Binding var info: ContentView.DeleteInfo?
    let isLoading: Bool
    let onDelete: () -> Void
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                if isLoading || info == nil {
                    Spacer()
                    ProgressView("Calculating…")
                        .controlSize(.large)
                    Spacer()
                    let _ = print("[DELETE] DeleteConfirmSheet showing ProgressView. isLoading=\(isLoading), info is \(info == nil ? "nil" : "non-nil")")
                } else if let info {
                    let _ = print("[DELETE] DeleteConfirmSheet showing info. sessionCount=\(info.sessionCount)")
                    ScrollView {
                        VStack(alignment: .leading, spacing: 16) {
                            // Sessions
                            infoRow(
                                title: "Sessions",
                                value: info.childCount > 0
                                    ? "\(info.sessionCount - info.childCount) session\(info.sessionCount - info.childCount == 1 ? "" : "s") + \(info.childCount) agent session\(info.childCount == 1 ? "" : "s") and all messages"
                                    : "\(info.sessionCount) session\(info.sessionCount == 1 ? "" : "s") and all messages"
                            )

                            // Files
                            if info.totalFileCount > 0 {
                                VStack(alignment: .leading, spacing: 4) {
                                    Text("Associated Files")
                                        .font(.subheadline)
                                        .foregroundStyle(.primary)
                                    ForEach(info.fileNames, id: \.self) { name in
                                        HStack(spacing: 6) {
                                            Image(systemName: "doc")
                                                .font(.caption)
                                                .foregroundStyle(.secondary)
                                            Text(name)
                                                .font(.subheadline)
                                                .foregroundStyle(.secondary)
                                        }
                                    }
                                    if info.totalFileCount > info.fileNames.count {
                                        Text("and \(info.totalFileCount - info.fileNames.count) more file\(info.totalFileCount - info.fileNames.count == 1 ? "" : "s")")
                                            .font(.caption)
                                            .foregroundStyle(.tertiary)
                                    }
                                }
                            }

                            // Storage
                            infoRow(title: "Releases Storage", value: info.formattedSize)
                        }
                        .padding(20)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    }

                    Divider()

                    // Buttons
                    VStack(spacing: 10) {
                        Button(role: .destructive) {
                            onDelete()
                            dismiss()
                        } label: {
                            Text("Delete (\(info.formattedSize))")
                                .font(.body)
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 12)
                        }
                        .buttonStyle(.borderedProminent)
                        .tint(.red)

                        Button {
                            dismiss()
                        } label: {
                            Text("Cancel")
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 12)
                        }
                        .buttonStyle(.bordered)
                    }
                    .padding(.horizontal, 20)
                    .padding(.vertical, 12)
                }
            }
            .navigationTitle("Confirm Deletion")
            .navigationBarTitleDisplayMode(.inline)
        }
    }

    private func infoRow(title: String, value: String) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title)
                .font(.subheadline)
                .foregroundStyle(.primary)
            Text(value)
                .font(.subheadline)
                .foregroundStyle(.secondary)
        }
    }
}

// MARK: - Export Preview Sheet

private struct ExportPreviewSheet: View {
    /// The artifact the user shares / saves — normally a `.zip`.
    let fileURL: URL?
    /// [T-export-preview-blank] The text payload to RENDER. Distinct from
    /// `fileURL` because the shared artifact is zipped, and zip bytes never
    /// decode as UTF-8 — reading `fileURL` left the pane blank while the file
    /// size (read from filesystem attributes, not the content) still showed,
    /// which is exactly how the bug presented. Falls back to `fileURL` when the
    /// caller has nothing separate to offer.
    var previewURL: URL? = nil
    let summary: ExportSummary?

    /// File to read for the on-screen text.
    private var textSourceURL: URL? { previewURL ?? fileURL }
    @Environment(\.dismiss) private var dismiss
    @State private var showShareSheet = false
    @State private var showFilePicker = false
    @State private var copied = false
    @State private var previewText: String = ""
    @State private var fileSize: String = ""
    @State private var isLoadingPreview = true

    private let previewLimit = 10000

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                // Preview — summary for multi-select, full content for single.
                if let summary {
                    summaryView(summary)
                } else if isLoadingPreview {
                    Spacer()
                    ProgressView()
                    Spacer()
                } else {
                    ScrollView {
                        Text(previewText)
                            .font(.system(size: 13, design: .monospaced))
                            .foregroundStyle(Color(UIColor.label))
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(12)
                            .textSelection(.enabled)
                    }
                    .background(Color(UIColor.secondarySystemBackground))
                }

                Divider()

                // File size info
                if !fileSize.isEmpty {
                    Text(fileSize)
                        .font(.caption)
                        .foregroundStyle(.tertiary)
                        .padding(.top, 6)
                }

                // Action buttons
                HStack(spacing: 0) {
                    // [T-export-preview-blank] Copy needs a TEXT source. It used to
                    // test `fileURL`, which is the zip, so Copy silently vanished
                    // from every single-session export — the same zip-vs-payload
                    // confusion that blanked the preview. Test the payload we
                    // actually read instead, so Copy is offered exactly when there
                    // is something readable to copy.
                    if summary == nil, textSourceURL?.pathExtension.lowercased() != "zip" {
                        actionButton(icon: "doc.on.doc", label: copied ? AppLocalized("Copied") : AppLocalized("Copy")) {
                            if let url = textSourceURL, let content = try? String(contentsOf: url, encoding: .utf8) {
                                UIPasteboard.general.string = content
                            }
                            copied = true
                            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { copied = false }
                        }
                    }
                    actionButton(icon: "square.and.arrow.up", label: AppLocalized("Share")) {
                        showShareSheet = true
                    }
                    actionButton(icon: "folder", label: AppLocalized("Save to Files")) {
                        showFilePicker = true
                    }
                }
                .padding(.vertical, 12)
                .background(Color(UIColor.systemBackground))
            }
            .navigationTitle(AppLocalized("Export Preview"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button(AppLocalized("Done")) { dismiss() }
                }
            }
            .sheet(isPresented: $showShareSheet) {
                if let url = fileURL {
                    ShareSheet(url: url)
                }
            }
            .sheet(isPresented: $showFilePicker) {
                if let url = fileURL {
                    DocumentExportPicker(url: url)
                }
            }
            .task {
                if summary == nil {
                    await loadPreview()
                } else {
                    // Still compute file size for the action bar.
                    if let url = fileURL,
                       let attrs = try? FileManager.default.attributesOfItem(atPath: url.path),
                       let size = attrs[.size] as? Int64 {
                        let formatter = ByteCountFormatter()
                        formatter.countStyle = .file
                        fileSize = formatter.string(fromByteCount: size)
                    }
                    isLoadingPreview = false
                }
            }
        }
    }

    @ViewBuilder
    private func summaryView(_ s: ExportSummary) -> some View {
        let dateFmt: DateFormatter = {
            let f = DateFormatter()
            f.dateStyle = .medium
            f.timeStyle = .short
            return f
        }()
        let sizeStr: String = {
            let f = ByteCountFormatter()
            f.countStyle = .file
            return f.string(fromByteCount: s.fileSizeBytes)
        }()
        let timeRange: String = {
            guard let e = s.earliest, let l = s.latest else { return "—" }
            return "\(dateFmt.string(from: e)) ~ \(dateFmt.string(from: l))"
        }()

        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                summaryRow(AppLocalized("Format"), s.format)
                summaryRow(AppLocalized("Sessions"), "\(s.sessionCount)")
                summaryRow(AppLocalized("Messages"), "\(s.totalMessages)")
                summaryRow(AppLocalized("Time range"), timeRange)
                summaryRow(AppLocalized("Attachments"), "\(s.attachmentCount)")
                summaryRow(AppLocalized("Estimated size"), sizeStr)
            }
            .padding(16)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .background(Color(UIColor.secondarySystemBackground))
    }

    private func summaryRow(_ key: String, _ value: String) -> some View {
        HStack(alignment: .firstTextBaseline) {
            Text(key)
                .font(.subheadline)
                .foregroundStyle(.secondary)
            Spacer(minLength: 12)
            Text(value)
                .font(.subheadline)
                .foregroundStyle(.primary)
                .multilineTextAlignment(.trailing)
        }
    }

    private func loadPreview() async {
        guard let url = textSourceURL else {
            isLoadingPreview = false
            return
        }

        // Load file size — of the SHARED artifact (`fileURL`), not the preview
        // payload. The number under the pane labels the file the user is about to
        // share or save, so it has to be the zip's size even though the text above
        // it comes from the uncompressed payload.
        if let sizeURL = fileURL,
           let attrs = try? FileManager.default.attributesOfItem(atPath: sizeURL.path),
           let size = attrs[.size] as? Int64 {
            let formatter = ByteCountFormatter()
            formatter.countStyle = .file
            fileSize = formatter.string(fromByteCount: size)
        }

        // Read only the preview portion to avoid loading huge files into memory
        await Task.detached(priority: .utility) {
            var preview = ""
            if let handle = FileHandle(forReadingAtPath: url.path) {
                // Read at most previewLimit bytes worth of data
                let data = handle.readData(ofLength: previewLimit * 4) // UTF-8 can be up to 4 bytes per char
                handle.closeFile()
                // [T-export-preview-blank] Decode defensively. `readData` cuts at a
                // byte offset, so on any file larger than the read window the cut
                // can land mid-UTF-8-sequence and strict decoding returns nil —
                // another silent blank page, this time only for big exports.
                // Retry by trimming up to 3 trailing bytes (the longest possible
                // partial sequence), then fall back to a lossy decode so the user
                // sees the content rather than nothing.
                var decoded = String(data: data, encoding: .utf8)
                if decoded == nil, data.count > 3 {
                    for drop in 1...3 {
                        if let t = String(data: data.dropLast(drop), encoding: .utf8) {
                            decoded = t
                            break
                        }
                    }
                }
                let text = decoded ?? String(decoding: data, as: UTF8.self)
                if !text.isEmpty {
                    if text.count > previewLimit {
                        preview = String(text.prefix(previewLimit)) + "\n\n…"
                    } else {
                        preview = text
                    }
                }
            }
            await MainActor.run {
                previewText = preview
                isLoadingPreview = false
            }
        }.value
    }

    private func actionButton(icon: String, label: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            VStack(spacing: 4) {
                Image(systemName: icon)
                    .font(.system(size: 20))
                Text(label)
                    .font(.caption2)
            }
            .frame(maxWidth: .infinity)
        }
    }
}

// MARK: - Share Sheet

private struct ShareSheet: UIViewControllerRepresentable {
    let url: URL
    func makeUIViewController(context: Context) -> UIActivityViewController {
        // [T-share-sheet-uti] Defense against ShareKit's
        // UTTypeGetForIdentifier assert on Mac Catalyst — see
        // MinisShareSheet.sanitizedShareURL for context.
        let safeURL = MinisShareSheet.sanitizedShareURL(url) ?? url
        return UIActivityViewController(activityItems: [safeURL], applicationActivities: nil)
    }
    func updateUIViewController(_ vc: UIActivityViewController, context: Context) {}
}

// MARK: - Document Export Picker

private struct DocumentExportPicker: UIViewControllerRepresentable {
    let url: URL
    func makeUIViewController(context: Context) -> UIDocumentPickerViewController {
        let picker = UIDocumentPickerViewController(forExporting: [url])
        picker.shouldShowFileExtensions = true
        return picker
    }
    func updateUIViewController(_ vc: UIDocumentPickerViewController, context: Context) {}
}

// MARK: - Draggable FAB

/// A floating action button that can be dragged horizontally and snaps to the left or right edge.
/// Uses UIKit's UIPanGestureRecognizer via UIViewRepresentable for reliable, low-latency drag tracking
/// that doesn't conflict with SwiftUI's Button/tap gestures.
private struct DraggableFAB<Label: View>: View {
    @Binding var fabOnLeft: Bool
    @Binding var dragOffset: CGFloat
    @Binding var didDrag: Bool
    /// When true, this FAB sits on the opposite side of `fabOnLeft` and inverts the snap logic.
    var inverted: Bool = false
    var onTap: () -> Void
    @ViewBuilder var label: () -> Label

    private let fabSize: CGFloat = 56
    private let edgePadding: CGFloat = 16

    var body: some View {
        GeometryReader { geo in
            let screenWidth = geo.size.width
            let leftX = edgePadding + fabSize / 2
            let rightX = screenWidth - edgePadding - fabSize / 2
            let onLeft = inverted ? !fabOnLeft : fabOnLeft
            let restingX = onLeft ? leftX : rightX

            label()
                .frame(width: fabSize, height: fabSize)
                .position(x: restingX + dragOffset, y: fabSize / 2)
                .onTapGesture {
                    onTap()
                }
                .simultaneousGesture(
                    DragGesture(minimumDistance: 10)
                        .onChanged { value in
                            didDrag = true
                            dragOffset = value.translation.width
                        }
                        .onEnded { value in
                            let currentCenter = restingX + value.translation.width
                            let droppedOnLeft = currentCenter < screenWidth / 2
                            // For inverted FAB: dropping on left means the *other* FAB goes right
                            let newFabOnLeft = inverted ? !droppedOnLeft : droppedOnLeft
                            let changed = fabOnLeft != newFabOnLeft
                            withAnimation(.spring(response: 0.35, dampingFraction: 0.75)) {
                                fabOnLeft = newFabOnLeft
                                dragOffset = 0
                            }
                            if changed {
                                UIImpactFeedbackGenerator(style: .medium).impactOccurred()
                            }
                            DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) {
                                didDrag = false
                            }
                        }
                )
        }
        .frame(height: fabSize)
    }
}

// MARK: - [T-sidebar-icon-menu] Shared direct icon actions

/// The submenu observes the stores itself: a folder has no session menu key,
/// and replacing photo A with B must update without rebuilding the List.
private struct SidebarIconMenu: View {
    let target: SidebarIconTarget
    let actions: SessionMenuActionChannel
    @ObservedObject private var sessions = SessionIconStore.shared
    @ObservedObject private var folders = FolderIconStore.shared

    private var hasCustomIcon: Bool {
        switch target {
        case .session(let id): return sessions.icon(for: id) != nil
        case .folder(let id): return folders.icon(for: id) != nil
        }
    }

    var body: some View {
        Button { actions.send(.changeIcon(target)) } label: {
            Label("更换图标", systemImage: "photo")
        }
        if hasCustomIcon {
            Button { actions.send(.restoreIcon(target)) } label: {
                Label("恢复默认图标", systemImage: "arrow.counterclockwise")
            }
        }
    }
}

// MARK: - Equatable-gated context menu

/// [T-ios-sidebar-contextmenu-memory] + [T-ios-crash-contextmenu-uaf]
///
/// Concrete, closure-free replacement for the old generic EquatableMenuContent.
/// The previous design stored a `@ViewBuilder () -> Content` closure that
/// captured ContentView's `self`; Equatable compared only the key, so SwiftUI
/// retained the OLD instance (and its stale closure) when the key was unchanged.
/// During attribute-graph transactions, `assignWithCopy` of the struct
/// retain/released the closure whose captures had already been deallocated →
/// use-after-free → KERN_PROTECTION_FAILURE (appears as CODESIGNING/Invalid
/// Page because the CPU jumped to a freed stack address).
///
/// This replacement stores ONLY value types (MenuKey) plus a stable class
/// reference (SessionMenuActionChannel, backed by @State in ContentView — alive
/// for the view-graph lifetime). `body` builds the menu from key fields +
/// singleton data; actions go through the channel. No escaping closure, no
/// captured `self`, nothing to dangle.
///
/// Memory optimization preserved: `.equatable()` at the call site still skips
/// `body` when the key is unchanged, so the 8+ Button/Menu/Label tree is NOT
/// rebuilt on every sidebar body pass.
private struct SessionContextMenu: View, Equatable {
    let key: MenuKey
    let actions: SessionMenuActionChannel

    static func == (lhs: Self, rhs: Self) -> Bool { lhs.key == rhs.key }

    var body: some View {
        if let unread = key.unread {
            Button {
                actions.send(unread ? .markRead(key.sid) : .markUnread(key.sid))
            } label: {
                Label(LocalizedStringKey(unread ? "Mark as Read" : "Mark as Unread"),
                      systemImage: unread ? "envelope.open" : "envelope.badge")
            }
        }
        Button {
            actions.send(.togglePin(key.sid))
        } label: {
            Label(LocalizedStringKey(key.pinned ? "Unpin" : "Pin"),
                  systemImage: key.pinned ? "pin.slash" : "pin")
        }
        SidebarIconMenu(target: .session(key.sid), actions: actions)
        // [T-sidebar-session-collapse] Group members only — a session living in
        // a date bucket has no strip to tuck into, so the item is absent rather
        // than present-and-inert.
        if key.filed {
            Button {
                actions.send(.toggleSessionCollapse(key.sid))
            } label: {
                Label(LocalizedStringKey(key.collapsed ? "Uncollapse" : "Collapse"),
                      systemImage: key.collapsed ? "rectangle.expand.vertical"
                                                 : "rectangle.compress.vertical")
            }
        }
        Menu {
            Button {
                actions.send(.exportJSON(key.sid))
            } label: {
                Label("JSON", systemImage: "doc.text")
            }
            Button {
                actions.send(.exportText(key.sid))
            } label: {
                Label("Plain Text", systemImage: "text.alignleft")
            }
        } label: {
            Label("Export", systemImage: "square.and.arrow.up")
        }
        Button {
            actions.send(.editTitle(key.sid))
        } label: {
            Label("Edit Title & Category", systemImage: "square.and.pencil")
        }
        Button {
            actions.send(.regenerateTitle(key.sid))
        } label: {
            Label("Regenerate Title", systemImage: "arrow.triangle.2.circlepath")
        }
        if BiometricAuth.isAvailable {
            if SessionLockStore.shared.isLocked(key.sid) {
                Button {
                    actions.send(.unlockSession(key.sid))
                } label: {
                    Label("Remove \(BiometricAuth.biometryDisplayName) Lock", systemImage: "lock.open")
                }
            } else if SessionLockStore.shared.globalEnabled {
                Button {
                    actions.send(.lockSession(key.sid))
                } label: {
                    Label(ContentView.lockWithBiometryLabel(), systemImage: "lock.fill")
                }
            }
        }
        Button {
            actions.send(.duplicate(key.sid))
        } label: {
            Label("Duplicate", systemImage: "doc.on.doc")
        }
        // Single Button that opens the shared folder-picker sheet. Deliberately
        // NOT an inline submenu of folder names: this menu body is the
        // [T-ios-contextmenu-localized-mainthread-hang] site, and listing N
        // folders here would multiply every AttributeGraph recompute by N.
        // A static Label keeps the body cost constant, and keeps folder data
        // out of the menu entirely ([T-ios-crash-contextmenu-uaf]).
        Button {
            actions.send(.moveToFolder(key.sid))
        } label: {
            // Wording follows membership: a session already in a group is being
            // MOVED BETWEEN groups, not filed for the first time. Same idiom as
            // Pin/Unpin above — `LocalizedStringKey` so the chosen key is still
            // looked up in Localizable.xcstrings (a plain String would bypass
            // localization entirely).
            Label(LocalizedStringKey(key.filed ? "Change Group" : "Move to Group"),
                  systemImage: key.filed ? "folder.badge.gearshape" : "folder")
        }
        if let folder = key.automaticFolder {
            Button {
                actions.send(.removeAutoFiling(key.sid, folder))
            } label: {
                Label {
                    Text("Remove from Group")
                    Text("Added by Auto-Grouping")
                } icon: {
                    Image(systemName: "folder.badge.minus")
                }
            }
        }
        if iCloudSyncVisible {
            Button {
                actions.send(.forceSync(key.sid))
            } label: {
                Label("Force iCloud Sync", systemImage: "icloud.and.arrow.up")
            }
            Button {
                actions.send(.forcePull(key.sid))
            } label: {
                Label("Force Pull Messages", systemImage: "icloud.and.arrow.down")
            }
        }
        Button {
            actions.send(.select(key.sid))
        } label: {
            Label("Select", systemImage: "checkmark.circle")
        }
        Button {
            let title = (key.title ?? "Untitled").prefix(60)
            let subject = "Content Report: \(title)".addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? ""
            let msgBody = "Session: \(key.sid)\n\nPlease describe the issue:\n".addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? ""
            if let url = URL(string: "mailto:dev@openminis.app?subject=\(subject)&body=\(msgBody)") {
                UIApplication.shared.open(url)
            }
        } label: {
            Label("Report Content", systemImage: "exclamationmark.bubble")
        }
        Button(role: .destructive) {
            actions.send(.delete(key.sid))
        } label: {
            Label("Delete", systemImage: "trash")
        }
    }

    private var iCloudSyncVisible: Bool {
        if #available(iOS 17.0, *) {
            return UserDefaults.standard.bool(forKey: "cloudSync.v2.enabled")
        }
        return false
    }
}

/// Value key for the sidebar session context menu — only these fields change what
/// the menu renders (Pin/Unpin label, title in Report/Delete). A change here is
/// the only reason to rebuild the menu tree.
private struct MenuKey: Equatable {
    let sid: String
    let pinned: Bool
    let title: String?
    /// Whether the session currently belongs to a group. Drives the
    /// "Move to Group" / "Change Group" wording.
    ///
    /// Carried in the KEY rather than read from a store inside `body`: the menu
    /// is `.equatable()` precisely so `body` is skipped while the key is
    /// unchanged, so a value the label depends on must participate in equality
    /// or the wording would go stale after a move. It is also a plain `Bool`,
    /// keeping this a pure value type — see the type comment above about the
    /// use-after-free that closures/reference captures caused here.
    let filed: Bool
    /// Whether the session is currently tucked into its group's collapsed
    /// strip — drives the "Collapse" / "Uncollapse" wording.
    ///
    /// Only meaningful together with `filed`: collapse is group-scoped (a
    /// session outside any group has no strip to live in), which is why both
    /// call sites pass `filed && …`. Declared AFTER `filed` on purpose — this
    /// is a memberwise-init value type and callers pass arguments in
    /// declaration order.
    let collapsed: Bool
    let unread: Bool?
    let automaticFolder: String?
    /// A menu snapshot, so the Equatable gate notices the first pick/reset.
    let hasCustomIcon: Bool
}

// MARK: - Session Row

/// category → (SF Symbol, color) for a session's list icon.
///
/// Single source of truth shared by `SessionRow`, `RemoteSessionRow`, and the
/// folder header's composed icon (which stacks the top members' glyphs). It
/// was previously duplicated as two identical private computed properties on
/// the row structs; the composed icon made a third copy untenable.
/// Pure function — safe to call from the `groupedSessions` aggregation pass.
func sessionCategoryIcon(for category: String?) -> (systemName: String, color: Color) {
    switch category {
    case "code":         return ("terminal.fill", .orange)
    case "writing":      return ("doc.text.fill", .blue)
    case "research":     return ("globe.americas.fill", .teal)
    case "analysis":     return ("chart.pie.fill", .indigo)
    case "creative":     return ("paintbrush.pointed.fill", .pink)
    case "chat":         return ("bubble.left.fill", .green)
    case "math":         return ("number.circle.fill", .purple)
    case "translation":  return ("character.bubble", .cyan)
    case "health":       return ("heart.fill", .red)
    case "finance":      return ("banknote.fill", .mint)
    case "travel":       return ("map.fill", .orange)
    case "education":    return ("book.closed.fill", .blue)
    case "design":       return ("paintpalette.fill", .pink)
    case "productivity": return ("calendar.badge.checkmark", .yellow)
    case "support":      return ("gearshape.fill", .brown)
    case "other":        return ("square.grid.2x2.fill", .gray)
    default:             return ("bubble.left.fill", .gray)
    }
}

/// Folder icon composed from the folder's top member glyphs: a rounded-rect
/// "group" container tinted with the first member's category color, holding up
/// to 3 distinct category symbols. Empty folder → plain gray folder glyph.
/// Pure rendering — the glyph selection/dedup happens in groupedSessionIDs.
/// The "grouped list" glyph from the user-provided asset: two rounded
/// square outlines on the left, four list lines on the right. Traced from
/// the 1024-unit SVG; squares are drawn as even-odd rings so the whole
/// glyph is a single fill (no stroke-vs-fill mixing).
struct GroupGlyphShape: Shape {
    func path(in rect: CGRect) -> Path {
        var p = Path()
        let u = rect.width / 1024.0

        func ring(x: CGFloat, y: CGFloat) {
            // Outer 325.8×325.8 with r 93; inner inset by the 46.5 stroke.
            let outer = CGRect(x: x * u, y: y * u, width: 325.8 * u, height: 325.8 * u)
            let inner = outer.insetBy(dx: 46.5 * u, dy: 46.5 * u)
            p.addRoundedRect(in: outer, cornerSize: CGSize(width: 93 * u, height: 93 * u), style: .continuous)
            p.addRoundedRect(in: inner, cornerSize: CGSize(width: 46.5 * u, height: 46.5 * u), style: .continuous)
        }
        func line(cy: CGFloat) {
            let r = CGRect(x: 558.5 * u, y: (cy - 23.27) * u, width: 325.8 * u, height: 46.5 * u)
            p.addRoundedRect(in: r, cornerSize: CGSize(width: 23.27 * u, height: 23.27 * u))
        }

        ring(x: 139.6, y: 139.6)
        ring(x: 139.6, y: 511.9)
        line(cy: 209.5)
        line(cy: 395.6)
        line(cy: 581.8)
        line(cy: 768.0)
        return p
    }
}

/// Group icon: the grouped-list glyph on the SAME circular translucent tint
/// the session rows use, at the same 44pt slot — so a group icon and a
/// session icon are the same species at the same size. The tint and glyph
/// color borrow the newest member's category color (gray when empty), which
/// is all that remains of the member-glyph composition: the shape is
/// uniform, the color still says what the group holds.
struct FolderComposedIcon: View {
    let glyphs: [FolderGlyph]
    var diameter: CGFloat = 44

    var body: some View {
        let tint = glyphs.first?.color ?? .gray
        ZStack {
            // 0.28 vs the session icons' 0.18: a deliberately stronger tint
            // so a group circle reads as a different kind of thing at a
            // glance, while keeping the same size and shape language.
            Circle()
                .fill(tint.opacity(0.28))
            GroupGlyphShape()
                .fill(tint, style: FillStyle(eoFill: true))
                .frame(width: diameter * 0.56, height: diameter * 0.56)
        }
        .frame(width: diameter, height: diameter)
    }
}

/// Photos observe only the local icon store; category glyphs keep their
/// existing sizes and colors. Clip the PHOTO, not the row's outside badges.
private struct SessionPhotoIcon: View {
    let sessionId: String
    let category: String?
    @ObservedObject private var icons = SessionIconStore.shared

    var body: some View {
        if let image = icons.image(for: sessionId) {
            Image(uiImage: image)
                .resizable()
                .scaledToFill()
                .frame(width: 44, height: 44)
                .clipShape(Circle())
        } else {
            let icon = sessionCategoryIcon(for: category)
            let size: CGFloat = (icon.systemName == "bubble.left.fill" || icon.systemName == "terminal.fill") ? 18 : 20
            Image(systemName: icon.systemName)
                .font(.system(size: size))
                .foregroundStyle(icon.color)
        }
    }
}

/// Same independent folder photo on the header, mini-bar and folder picker.
/// Default category glyph composition stays untouched as the fallback.
private struct FolderPhotoIcon: View {
    let folderId: String
    let glyphs: [FolderGlyph]
    var diameter: CGFloat = 44
    @ObservedObject private var icons = FolderIconStore.shared

    var body: some View {
        if let image = icons.image(for: folderId) {
            Image(uiImage: image)
                .resizable()
                .scaledToFill()
                .frame(width: diameter, height: diameter)
                .clipShape(Circle())
        } else {
            FolderComposedIcon(glyphs: glyphs, diameter: diameter)
        }
    }
}

private struct SessionRow: View, Equatable {
    // [T-ios-session-list-equatable-jank] Custom Equatable so `.equatable()` at
    // the call site gates parent-driven re-evaluation on a CHEAP compare of just
    // the fields this row actually renders — instead of SwiftUI deep-comparing
    // the whole `ChatSession` value (the `let session` input). Post the
    // sessionsByIdCache fix, the HangDetector scroll stack still showed
    // AGGraphSetOutputValue → ChatSession.== recursion: it was THIS row's
    // whole-struct input being compared per transaction × visible rows.
    // Comparing only the rendered fields (all short) collapses that to a handful
    // of cheap, short-circuiting comparisons. The @ObservedObject trackers below
    // still drive in-place re-eval on running/lock/font changes (Equatable only
    // gates the parent-push path, not observed-object invalidation).
    static func == (lhs: SessionRow, rhs: SessionRow) -> Bool {
        lhs.session.id == rhs.session.id
            && lhs.session.title == rhs.session.title
            && lhs.session.lastMessage == rhs.session.lastMessage
            && lhs.session.updatedAt == rhs.session.updatedAt
            && lhs.session.pinnedAt == rhs.session.pinnedAt
            && lhs.session.category == rhs.session.category
            && lhs.session.source == rhs.session.source
            && lhs.session.folderId == rhs.session.folderId
            && lhs.session.folderSource == rhs.session.folderSource
            && lhs.session.remoteDeviceId == rhs.session.remoteDeviceId
            && lhs.isHighlighted == rhs.isHighlighted
            && lhs.highlightQuery == rhs.highlightQuery
            && lhs.matchSnippet == rhs.matchSnippet
            && lhs.sidebarSource == rhs.sidebarSource
            && lhs.isActiveOverride == rhs.isActiveOverride
            && lhs.isSuspendedOverride == rhs.isSuspendedOverride
            && lhs.iconSessionId == rhs.iconSessionId
            && lhs.iconRevision == rhs.iconRevision
    }

    let session: ChatSession
    let iconSessionId: String
    let iconRevision: UInt64
    var isHighlighted: Bool = false
    var highlightQuery: String? = nil
    /// When set, replaces the generic `lastMessage` preview in the subtitle
    /// slot with this body-extracted snippet (~100 chars around the first
    /// hit). Only populated when the search hit was on message body —
    /// title matches keep the highlighted title in the title slot and fall
    /// back to `lastMessage` below. (T-search-highlight 8edb74f2)
    var matchSnippet: String? = nil
    var sidebarSource: UnreadPartition.Source? = nil
    /// Running / suspended state passed in as VALUES by the sidebar list so a
    /// flip changes this view's value and re-evaluates `body` in place (same
    /// ForEach identity — no cell rebuild / scroll jump). When nil (e.g. the
    /// bare `SessionRow(session:)` call site) we fall back to reading the
    /// observed trackers directly. [T-ios-ipad-sidebar-running-indicator-stale]
    var isActiveOverride: Bool? = nil
    var isSuspendedOverride: Bool? = nil
    @ObservedObject private var activityTracker = SessionActivityTracker.shared
    @ObservedObject private var concurrencyManager = SessionConcurrencyManager.shared
    @ObservedObject private var lockStore = SessionLockStore.shared
    // [T-ios-session-paused-badge] Observe the badge-state queue so a session's
    // "!" paused badge appears/clears in place (same row identity) when the
    // queue changes. The custom Equatable above gates only the parent-push
    // path; @ObservedObject still drives in-place re-eval on store changes.
    @ObservedObject private var badgeStore = SessionBadgeStore.shared
    // Observe App Base font scale so the row re-evaluates when the user moves
    // the slider. The row's fonts use hardcoded `.system(size:)` which ignore
    // Dynamic Type, so we must explicitly multiply by the App Base scale.
    @ObservedObject private var fontSettings = FontSettings.shared

    init(session: ChatSession,
         isHighlighted: Bool = false,
         isActive: Bool? = nil,
         isSuspended: Bool? = nil,
         highlightQuery: String? = nil,
         matchSnippet: String? = nil,
         sidebarSource: UnreadPartition.Source? = nil,
         iconSessionId: String? = nil,
         iconRevision: UInt64 = 0) {
        self.session = session
        self.iconSessionId = iconSessionId ?? session.id
        self.iconRevision = iconRevision
        self.isHighlighted = isHighlighted
        self.isActiveOverride = isActive
        self.isSuspendedOverride = isSuspended
        self.highlightQuery = highlightQuery
        self.matchSnippet = matchSnippet
        self.sidebarSource = sidebarSource
        self.sidebarSource = sidebarSource
    }

    private var isActive: Bool {
        isActiveOverride ?? activityTracker.isActive(session.id)
    }

    private var isSuspended: Bool {
        isSuspendedOverride ?? concurrencyManager.isSuspended(session.id)
    }

    /// True when the row should render the lock affordance — global
    /// toggle on, biometric supported, this session is in the locked set,
    /// AND the user hasn't unlocked it in the current run. Without the
    /// `isCurrentlyUnlocked` check, an already-unlocked session keeps
    /// rendering its title + last-message line blurred even though the
    /// detail view is freely accessible — the row blur outlived its
    /// purpose for the rest of the session.
    private var isVisuallyLocked: Bool {
        lockStore.isVisuallyLocked(session.id)
    }

    /// The transient badge to render for this row, after suppressing states that
    /// contradict the row's live activity.
    ///
    /// [T-ios-session-running-shows-pause-badge] A session that is actively
    /// running its agent loop (`isActive`, drawn with the SpinningRing) is by
    /// definition NOT paused — yet a transient `canResume=true` flip mid-run
    /// (interrupted-tail detection at load, a Stop case that then resumes, a
    /// background-suspend that's already back in-flight) can leave a stale
    /// `.paused` in the queue. The launch/foreground reconcile already excludes
    /// active sessions; do the same continuously at render so a spinning row can
    /// never also show ⏸. Non-`.paused` queue states are unaffected.
    private var visibleBadge: SessionBadgeState? {
        guard let badge = badgeStore.topCornerBadge(for: session.id) else { return nil }
        if badge == .paused && isActive { return nil }
        return badge
    }

    /// [T-ios-session-unread-badge] Whether to draw the top-trailing red unread
    /// dot — a background task finished and posted its notification, and the user
    /// hasn't opened the session yet. Independent of `visibleBadge` (the
    /// bottom-trailing corner badge), so an unread session can also show ⏸.
    private var showsUnreadDot: Bool {
        guard !isHighlighted else { return false }
        return badgeStore.hasUnread(for: session.id)
    }

    var body: some View {
        HStack(spacing: 8) {
            // Provider icon with optional spinning/suspended ring
            providerIcon
                .frame(width: 44, height: 44)
                .background(iconBackgroundColor.opacity(isHighlighted ? 0.35 : 0.18))
                .clipShape(Circle())
                .overlay {
                    if isSuspended {
                        SuspendedRing(color: .yellow)
                            .frame(width: 42, height: 42)
                    } else if isActive {
                        SpinningRing(color: iconBackgroundColor)
                            .frame(width: 42, height: 42)
                    }
                }
                .overlay(alignment: .bottomTrailing) {
                    // Lock badge takes precedence over source / remote
                    // badges: the locked state is the most important
                    // affordance for the user when scanning the list.
                    if isVisuallyLocked {
                        badgeCircle(icon: "lock.fill", color: .gray)
                            .offset(x: 2, y: 2)
                    } else if let badge = visibleBadge {
                        // [T-ios-session-paused-badge] Transient queue states win
                        // over the source / iCloud badges. Head-of-queue is shown.
                        badgeCircle(for: badge)
                            .offset(x: 2, y: 2)
                    } else if session.source == "shortcut" {
                        badgeCircle(icon: "bolt.fill", color: .orange)
                            .offset(x: 2, y: 2)
                    } else if session.isRemote {
                        badgeCircle(icon: "icloud.fill", color: .blue, iconSize: 7)
                            .offset(x: 2, y: 2)
                    }
                }
                .overlay(alignment: .topLeading) {
                    WaitingAskBadge(members: [session.id])
                }
                // [T-ios-session-unread-badge] Top-trailing red unread dot,
                // independent of the bottom-trailing corner badge above so an
                // unread session can also show ⏸ / iCloud without conflict.
                .overlay(alignment: .topTrailing) {
                    if showsUnreadDot {
                        Circle()
                            .fill(Color.red)
                            .frame(width: 8, height: 8)
                            .offset(x: -1, y: 1)
                    }
                }

            // Title + subtitle. For locked sessions both lines are blurred
            // so neither the conversation topic nor the last message reads
            // as plain text in the list. The avatar and trailing lock-icon
            // overlay sit outside this VStack so they stay crisp.
            VStack(alignment: .leading, spacing: 4) {
                highlightedText(
                    session.title ?? "New Chat",
                    font: .system(size: fontSettings.scaledApp(16), weight: .semibold),
                    color: Color(UIColor.label)
                )
                .lineLimit(1)

                if !isVisuallyLocked, let snippet = matchSnippet, !snippet.isEmpty {
                    // During active search, prefer the body-match snippet over
                    // the generic lastMessage preview so the user can see WHY
                    // this session matched. Mirrors Android SessionListScreen
                    // 545d585. The snippet itself is also highlighted so the
                    // keyword stands out inside the ~100-char window.
                    highlightedText(
                        snippet,
                        font: .system(size: fontSettings.scaledApp(14)),
                        color: Color(UIColor.secondaryLabel)
                    )
                    .lineLimit(2)
                } else {
                    highlightedText(
                        session.lastMessage ?? "No messages yet",
                        font: .system(size: fontSettings.scaledApp(14)),
                        color: Color(UIColor.secondaryLabel)
                    )
                    .lineLimit(1)
                }
                if let sidebarSource {
                    HStack(spacing: 3) {
                        switch sidebarSource {
                        case .none:
                            EmptyView()
                        case .pinned:
                            Image(systemName: "pin.fill")
                                .font(.system(size: 9))
                            Text(AppLocalized("Pinned"))
                                .font(.system(size: 11, weight: .medium))
                                .lineLimit(1)
                        case .folder(_, let name):
                            Image(systemName: "rectangle.stack.fill")
                                .font(.system(size: 9))
                            Text(name.count > 12 ? String(name.prefix(12)) + "…" : name)
                                .font(.system(size: 11, weight: .medium))
                                .lineLimit(1)
                        }
                    }
                    .foregroundStyle(Color(UIColor.secondaryLabel))
                    .padding(.horizontal, 5).padding(.vertical, 2)
                    .background(Capsule().fill(Color(UIColor.tertiarySystemFill)))
                }
            }
            // Blur the locked content. Compared to the earlier hard
            // `.clipped()` rectangle, the rounded-rectangle clip + a
            // gentler radius + a soft horizontal fade at the trailing
            // edge let the obfuscated text dissolve into the row
            // background instead of presenting a crisp blurred block.
            //
            // [T-ios16-title-color] The modifier chain (blur+clipShape+mask)
            // is only applied while the session is actually locked. iOS 16's
            // SwiftUI renderer drains color saturation through a stack of
            // even-no-op effect modifiers (mask{Rectangle()} included), which
            // showed up as the session title rendering pale grey on iOS 16
            // while iOS 17+ kept it crisp black. Gating the whole effect
            // chain on the lock flag is the cheapest universal fix.
            .modifier(LockedRowEffect(isLocked: isVisuallyLocked))

            Spacer(minLength: 1)

            VStack(alignment: .trailing, spacing: 4) {
                // Date
                Text(relativeDate(session.updatedAt))
                    .font(.system(size: fontSettings.scaledApp(13)))
                    .foregroundStyle(Color(UIColor.tertiaryLabel))
                if isVisuallyLocked {
                    Image(systemName: "lock.fill")
                        .font(.system(size: 10))
                        .foregroundStyle(Color(UIColor.tertiaryLabel))
                } else if session.isPinned {
                    Image(systemName: "pin.fill")
                        .font(.system(size: 10))
                        .foregroundStyle(Color(UIColor.tertiaryLabel))
                }
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
        .contentShape(Rectangle())
        #if DEBUG
        // TEMPORARY height probe — confirms List self-sizing jitter source.
        // PreferenceKey fires on every real layout (incl. the self-size
        // correction), unlike onAppear which fires once pre-layout.
        .background(GeometryReader { g in
            Color.clear.preference(key: RowHeightKey.self, value: g.size.height)
        })
        .onPreferenceChange(RowHeightKey.self) { h in
            probeRowHeight(h, matchSnippet == nil ? "plain" : "snippet")
        }
        #endif
    }

    private func badgeCircle(icon: String, color: Color, iconSize: CGFloat = 9, size: CGFloat = 16) -> some View {
        Image(systemName: icon)
            .font(.system(size: iconSize, weight: .bold))
            .foregroundStyle(.white)
            .frame(width: size, height: size)
            .background(color)
            .clipShape(Circle())
    }

    /// [T-ios-session-paused-badge] Maps a queued badge state to its corner
    /// badge. Reuses the same `badgeCircle` layout/size/position as the iCloud
    /// and lock badges so all session badges sit identically on the icon corner.
    @ViewBuilder
    private func badgeCircle(for state: SessionBadgeState) -> some View {
        switch state {
        case .paused:
            // Pause glyph (⏸), orange to distinguish from the blue iCloud badge.
            badgeCircle(icon: "pause.fill", color: .orange, iconSize: 8)
        case .iCloudSyncing:
            badgeCircle(icon: "icloud.fill", color: .blue, iconSize: 7)
        case .unread:
            // [T-ios-session-unread-badge] `.unread` renders as a separate
            // top-trailing red dot (see the .topTrailing overlay), never through
            // this bottom-trailing corner path. `topCornerBadge` filters it out
            // upstream, so this case is unreachable — render nothing defensively.
            EmptyView()
        }
    }

    @ViewBuilder
    private func highlightedText(_ text: String, font: Font, color: Color) -> some View {
        if let query = highlightQuery, !query.isEmpty,
           SearchKeywords.firstHit(in: text, terms: SearchKeywords.terms(query)) != nil {
            Text(Self.highlightedAttributedString(text: text, query: query, baseColor: color))
                .font(font)
        } else {
            Text(text).font(font).foregroundStyle(color)
        }
    }

    /// Build a SwiftUI `AttributedString` with `backgroundColor` painted on
    /// every case-insensitive occurrence of `query`. Matches Android
    /// `highlightedAnnotatedString` (commit 545d585) — same theme-aware
    /// tint, same case-insensitive match, same span-style approach.
    /// (T-search-highlight 8edb74f2)
    fileprivate static func highlightedAttributedString(text: String, query: String, baseColor: Color) -> AttributedString {
        PerfTrace.measure("SessionRow.highlightedAttributedString") {
            highlightedAttributedStringImpl(text: text, query: query, baseColor: baseColor)
        }
    }

    private static func highlightedAttributedStringImpl(text: String, query: String, baseColor: Color) -> AttributedString {
        var attr = AttributedString(text)
        attr.foregroundColor = baseColor
        guard !query.isEmpty else { return attr }
        let highlightBg = Color.accentColor.opacity(0.25)
        let totalChars = text.count
        for range in SearchKeywords.hitRanges(in: text, terms: SearchKeywords.terms(query)) {
            let lo = text.distance(from: text.startIndex, to: range.lowerBound)
            let hi = text.distance(from: text.startIndex, to: range.upperBound)
            // Clamp to attr length; `AttributedString.index(_:offsetByCharacters:)`
            // traps on out-of-range, so we guard up front. AttributedString
            // built from a Swift `String` shares the same character count
            // as `text.count` (grapheme-cluster clusters identical), so a
            // single bounds check is enough.
            guard lo >= 0, hi <= totalChars, lo < hi else {
                continue
            }
            let attrLo = attr.index(attr.startIndex, offsetByCharacters: lo)
            let attrHi = attr.index(attr.startIndex, offsetByCharacters: hi)
            let r = attrLo..<attrHi
            attr[r].backgroundColor = highlightBg
            attr[r].foregroundColor = Color.accentColor
            attr[r].inlinePresentationIntent = .stronglyEmphasized
        }
        return attr
    }


    private var categoryIcon: (systemName: String, color: Color) {
        sessionCategoryIcon(for: session.category)
    }

    @ViewBuilder
    private var providerIcon: some View {
        SessionPhotoIcon(sessionId: iconSessionId, category: session.category)
    }

    private var iconBackgroundColor: Color {
        categoryIcon.color
    }

    private func relativeDate(_ date: Date) -> String {
        PerfTrace.measure("SessionRow.relativeDate") {
            Self.relativeDateImpl(date)
        }
    }

    // [T-ios-sessionlist-time-i18n] Row timestamps were hardcoded English
    // ("Yesterday", "N min ago", raw "M/d") while the section headers around
    // them localize via LocalizedStringKey — a zh UI showed "昨天" headers
    // next to "Yesterday" row times. All four phrase keys already exist in
    // Localizable.xcstrings (8 locales); the weekday/short-date fall-backs
    // use localized format templates so e.g. zh renders 7月8日 instead of 7/8.
    // fileprivate (not private): FolderRowHeader shares this exact formatter —
    // a second hand-rolled variant is how the T-ios-sessionlist-time-i18n
    // drift happened the first time.
    fileprivate static func relativeDateImpl(_ date: Date) -> String {
        let now = Date()
        let calendar = Calendar.current
        let seconds = Int(now.timeIntervalSince(date))
        if calendar.isDateInToday(date) {
            if seconds < 60 {
                return AppLocalized("Just now")
            } else if seconds < 3600 {
                let mins = seconds / 60
                return AppLocalizedFormat("%lld min ago", Int64(mins))
            } else {
                let hrs = seconds / 3600
                return AppLocalizedFormat("%lld hr ago", Int64(hrs))
            }
        } else if calendar.isDateInYesterday(date) {
            return AppLocalized("Yesterday")
        } else {
            let diff = calendar.dateComponents([.day], from: date, to: now)
            let formatter = DateFormatter()
            if let days = diff.day, days < 7 {
                formatter.setLocalizedDateFormatFromTemplate("EEEE")
            } else {
                formatter.setLocalizedDateFormatFromTemplate("Md")
            }
            return formatter.string(from: date)
        }
    }
}

/// Gate the blur + clip + gradient-mask trio on the lock flag so iOS 16
/// doesn't pay the always-on `.mask { Rectangle() }` color-drain cost
/// for unlocked rows (T-ios16-title-color). When unlocked, the row
/// renders with no extra effect modifiers at all.
private struct LockedRowEffect: ViewModifier {
    let isLocked: Bool

    func body(content: Content) -> some View {
        if isLocked {
            content
                .blur(radius: 4)
                .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                .mask {
                    LinearGradient(
                        stops: [
                            .init(color: .black, location: 0.0),
                            .init(color: .black, location: 0.82),
                            .init(color: .black.opacity(0.0), location: 1.0),
                        ],
                        startPoint: .leading,
                        endPoint: .trailing
                    )
                }
        } else {
            content
        }
    }
}

/// Row for a session synced from another device, with an iCloud badge on the icon.
private struct RemoteSessionRow: View {
    let session: ChatSession
    private var iconSessionId: String { session.id }

    var body: some View {
        HStack(spacing: 8) {
            // Category icon with iCloud badge
            providerIcon
                .frame(width: 44, height: 44)
                .background(iconColor.opacity(0.18))
                .clipShape(Circle())
                .overlay(alignment: .bottomTrailing) {
                    Image(systemName: "icloud.fill")
                        .font(.system(size: 7, weight: .bold))
                        .foregroundStyle(.white)
                        .frame(width: 16, height: 16)
                        .background(Color.blue)
                        .clipShape(Circle())
                        .offset(x: 2, y: 2)
                }

            VStack(alignment: .leading, spacing: 4) {
                Text(session.title ?? "Untitled")
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(Color(UIColor.label))
                    .lineLimit(1)
                Text(session.updatedAt, style: .relative)
                    .font(.system(size: 14))
                    .foregroundStyle(Color(UIColor.secondaryLabel))
                    .lineLimit(1)
            }

            Spacer(minLength: 1)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
        .contentShape(Rectangle())
    }

    private var categoryIcon: (systemName: String, color: Color) {
        sessionCategoryIcon(for: session.category)
    }

    private var iconColor: Color { categoryIcon.color }

    @ViewBuilder
    private var providerIcon: some View {
        SessionPhotoIcon(sessionId: iconSessionId, category: session.category)
    }
}

/// A dashed circle ring indicating a session is suspended (waiting for a concurrency slot).
private struct SuspendedRing: View {
    let color: Color

    var body: some View {
        Circle()
            .stroke(color, style: StrokeStyle(lineWidth: 1.5, dash: [4, 3]))
    }
}

// MARK: - Session Edit Sheet

struct SessionEditSheet: View {
    let session: ChatSession
    let onSave: (String, String?) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var editTitle: String = ""
    @State private var editCategory: String = ""
    @State private var isRegenerating = false
    @ObservedObject private var iconStore = SessionIconStore.shared
    @StateObject private var photoPicker = SessionIconPhotoPicker()

    private static let categories: [(key: String, label: String, icon: String, color: Color)] = [
        ("code",         "Code",         "terminal.fill",               .orange),
        ("writing",      "Writing",      "doc.text.fill",               .blue),
        ("research",     "Research",     "globe.americas.fill",         .teal),
        ("analysis",     "Analysis",     "chart.pie.fill",              .indigo),
        ("creative",     "Creative",     "paintbrush.pointed.fill",     .pink),
        ("chat",         "Chat",         "bubble.left.fill",            .green),
        ("math",         "Math",         "number.circle.fill",          .purple),
        ("translation",  "Translation",  "character.bubble",            .cyan),
        ("health",       "Health",       "heart.fill",                  .red),
        ("finance",      "Finance",      "banknote.fill",               .mint),
        ("travel",       "Travel",       "map.fill",                    .orange),
        ("education",    "Education",    "book.closed.fill",            .blue),
        ("design",       "Design",       "paintpalette.fill",           .pink),
        ("productivity", "Productivity", "calendar.badge.checkmark",    .yellow),
        ("support",      "Support",      "gearshape.fill",              .brown),
        ("other",        "Other",        "square.grid.2x2.fill",       .gray),
    ]

    var body: some View {
        NavigationStack {
            List {
                Section("Title") {
                    TextField("Session title", text: $editTitle)
                }

                Section("Category") {
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: 72), spacing: 12)], spacing: 12) {
                        ForEach(Self.categories, id: \.key) { cat in
                            Button {
                                editCategory = cat.key
                            } label: {
                                VStack(spacing: 6) {
                                    Image(systemName: cat.icon)
                                        .font(.system(size: 20))
                                        .foregroundStyle(editCategory == cat.key ? .white : cat.color)
                                        .frame(width: 44, height: 44)
                                        .background(
                                            Circle()
                                                .fill(editCategory == cat.key ? cat.color : cat.color.opacity(0.12))
                                        )
                                    Text(LocalizedStringKey(cat.label))
                                        .font(.caption2)
                                        .foregroundStyle(editCategory == cat.key ? cat.color : .secondary)
                                }
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .padding(.vertical, 8)
                }

                // [T-session-photo-icon] Pick a photo as this session's icon.
                // Two rows, matching the approved mockup: pick, then clear.
                Section(AppLocalized("自定义图标")) {
                    HStack(spacing: 12) {
                        if let image = iconStore.image(for: session.id) {
                            Image(uiImage: image)
                                .resizable()
                                .scaledToFill()
                                .frame(width: 44, height: 44)
                                .clipShape(Circle())
                        } else {
                            Image(systemName: "photo")
                                .font(.system(size: 17))
                                .foregroundStyle(.secondary)
                                .frame(width: 44, height: 44)
                                .background(Circle().fill(Color.secondary.opacity(0.12)))
                        }
                        Text(AppLocalized("用这张照片"))
                        Spacer()
                        Button(AppLocalized("从照片选择")) { presentPhotoPicker() }
                    }
                    Button {
                        SidebarIconTarget.session(session.id).restoreDefault()
                    } label: {
                        HStack {
                            Text(AppLocalized("清除（用回分类图标）"))
                                .foregroundStyle(.primary)
                            Spacer()
                            Text(AppLocalized("清除"))
                                // Explicit `Color.` on BOTH branches: `.secondary`
                                // is a HierarchicalShapeStyle and `.red` a Color, so
                                // the mixed ternary fails to type-check (CI 60f3089).
                                .foregroundStyle(iconStore.icon(for: session.id) == nil
                                                 ? Color.secondary : Color.red)
                        }
                    }
                    .buttonStyle(.plain)
                    .disabled(iconStore.icon(for: session.id) == nil)
                }

                Section {
                    Button {
                        regenerate()
                    } label: {
                        HStack {
                            if isRegenerating {
                                SpinningRing(color: .accentColor)
                                    .frame(width: 18, height: 18)
                            } else {
                                Image(systemName: "arrow.triangle.2.circlepath")
                            }
                            Text("Regenerate Title")
                        }
                        .frame(maxWidth: .infinity, alignment: .center)
                    }
                    .disabled(isRegenerating)
                }
            }
            .navigationTitle("Edit Session")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") {
                        let title = editTitle.trimmingCharacters(in: .whitespacesAndNewlines)
                        guard !title.isEmpty else { return }
                        onSave(title, editCategory.isEmpty ? nil : editCategory)
                    }
                    .disabled(editTitle.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
            .onAppear {
                editTitle = session.title ?? ""
                editCategory = session.category ?? ""
            }
        }
    }

    /// [T-session-photo-icon] Keep the original editor entry compatible with
    /// direct long-press picks: same target tickets, 132px encode and storage.
    private func presentPhotoPicker() {
        var config = PHPickerConfiguration(photoLibrary: .shared())
        config.filter = .images
        config.selectionLimit = 1
        config.preferredAssetRepresentationMode = .current
        let picker = PHPickerViewController(configuration: config)
        let target = SidebarIconTarget.session(session.id)
        let request = target.beginRequest()
        photoPicker.setCompletion({ image in
            guard case .success(let uri) = SidebarIconImage.encode(image) else { return }
            // [T-icon-save-offmain] One runloop hop before saving. The completion
            // fires while UIKit is still dismissing the out-of-process picker and
            // iOS is timing the background→foreground scene update; doing the
            // store write in the same turn put it inside that 10 s budget.
            Task { @MainActor in
                await Task.yield()
                await target.save(uri, request: request)
            }
        }, for: picker)
        picker.delegate = photoPicker
        UIKitPickerPresenter.present(picker)
    }

    private func regenerate() {
        guard !isRegenerating else { return }
        isRegenerating = true
        Task { @MainActor in
            defer { isRegenerating = false }
            do {
                try await AIChatViewModel.regenerateSessionTitle(sessionId: session.id)
                if let updated = await ChatStore.shared.getSession(session.id) {
                    if let title = updated.title { editTitle = title }
                    editCategory = updated.category ?? editCategory
                }
            } catch {
                AppLogger(category: "RegenerateTitle").error(
                    "session=\(session.id) failed: \(error.localizedDescription) — \(String(describing: error))"
                )
            }
        }
    }
}

/// A self-contained spinning arc that uses TimelineView to avoid
/// stacking animations on repeated onAppear calls.
private struct SpinningRing: View {
    let color: Color

    var body: some View {
        TimelineView(.animation) { timeline in
            let angle = timeline.date.timeIntervalSinceReferenceDate.remainder(dividingBy: 1.0) * 360
            Circle()
                .trim(from: 0, to: 0.3)
                .stroke(color, style: StrokeStyle(lineWidth: 1.5, lineCap: .round))
                .rotationEffect(.degrees(angle))
        }
    }
}

// MARK: - Appearance Settings

private struct AppIconOption: Identifiable {
    let id: Int
    let title: String
    let subtitle: String
    let iconName: String?  // nil = automatic (default asset catalog icon)
    let imageName: String  // bundle image file name for preview
}

private struct LanguageOption: Identifiable {
    let id: String   // language code, "" = system
    let name: String  // native name
    let flag: String
}

// Native names are deliberately NOT localized: a language picker shows each
// option in its own language so a user who cannot read the current UI language
// can still find theirs.
//
// [T-ios-inapp-language-string-localized] zh-Hant was missing even though the
// catalog carries a full Traditional Chinese translation, so those users could
// not select it in-app; es is new. Every id here must have a matching .lproj in
// the bundle — `Bundle.setLanguage(_:)` looks the directory up by this string
// and silently falls back to the system language if it is absent.
private let supportedLanguages: [LanguageOption] = [
    LanguageOption(id: "",       name: "System", flag: ""),
    LanguageOption(id: "en",     name: "English", flag: "🇺🇸"),
    LanguageOption(id: "zh-Hans", name: "简体中文", flag: "🇨🇳"),
    LanguageOption(id: "zh-Hant", name: "繁體中文", flag: "🇭🇰"),
    LanguageOption(id: "ja",     name: "日本語", flag: "🇯🇵"),
    LanguageOption(id: "ko",     name: "한국어", flag: "🇰🇷"),
    LanguageOption(id: "es",     name: "Español", flag: "🇪🇸"),
    LanguageOption(id: "fr",     name: "Français", flag: "🇫🇷"),
    LanguageOption(id: "de",     name: "Deutsch", flag: "🇩🇪"),
    LanguageOption(id: "ru",     name: "Русский", flag: "🇷🇺"),
    LanguageOption(id: "id",     name: "Bahasa Indonesia", flag: "🇮🇩"),
    LanguageOption(id: "ms",    name: "Bahasa Melayu", flag: "🇲🇾"),
    LanguageOption(id: "fil",   name: "Filipino", flag: "🇵🇭"),
    LanguageOption(id: "th",    name: "ไทย", flag: "🇹🇭"),
    LanguageOption(id: "tr",    name: "Türkçe", flag: "🇹🇷"),
    LanguageOption(id: "pl",    name: "Polski", flag: "🇵🇱"),
    LanguageOption(id: "ro",    name: "Română", flag: "🇷🇴"),
    LanguageOption(id: "pt-BR", name: "Português (Brasil)", flag: "🇧🇷"),
    LanguageOption(id: "hr",    name: "Hrvatski", flag: "🇭🇷"),
    LanguageOption(id: "ar",    name: "العربية", flag: "🇸🇦"),
    LanguageOption(id: "fa",    name: "فارسی", flag: "🇮🇷"),
]

private struct FontScaleRow: View {
    let label: String
    @Binding var level: FontScaleLevel

    private static let cases = FontScaleLevel.allCases
    private let stepCount = FontScaleRow.cases.count  // 5

    private var currentIndex: Int {
        Self.cases.firstIndex(of: level) ?? 0
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            // `label` is a fixed English identifier ("Chat Input" etc.);
            // wrap in LocalizedStringKey so SwiftUI looks it up in the
            // String Catalog instead of rendering the verbatim English.
            Text(LocalizedStringKey(label))
            HStack(spacing: 12) {
                Button {
                    let idx = currentIndex - 1
                    if idx >= 0 {
                        level = Self.cases[idx]
                    }
                } label: {
                    Text("A")
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)

                SteppedSlider(value: currentIndex, steps: stepCount) { newIndex in
                    if newIndex >= 0, newIndex < Self.cases.count {
                        let newLevel = Self.cases[newIndex]
                        if newLevel != level { level = newLevel }
                    }
                }

                Button {
                    let idx = currentIndex + 1
                    if idx < Self.cases.count {
                        level = Self.cases[idx]
                    }
                } label: {
                    Text("A")
                        .font(.system(size: 22, weight: .medium))
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
            }
        }
        .padding(.vertical, 2)
    }
}

/// A custom stepped slider that supports both drag and tap-to-snap.
/// Uses local gesture state to avoid layout feedback loops from SwiftUI's Slider.
private struct SteppedSlider: View {
    let value: Int
    let steps: Int
    let onChanged: (Int) -> Void

    private let trackHeight: CGFloat = 4
    private let thumbSize: CGFloat = 22
    private let tickSize: CGFloat = 6

    @State private var dragValue: Int?

    private var displayValue: Int { dragValue ?? value }

    var body: some View {
        GeometryReader { geo in
            let totalW = geo.size.width
            let midY = geo.size.height / 2
            let maxStep = CGFloat(steps - 1)

            ZStack(alignment: .leading) {
                // Track background
                Capsule()
                    .fill(Color(.systemFill))
                    .frame(height: trackHeight)
                    .position(x: totalW / 2, y: midY)

                // Filled portion
                let fillW = maxStep > 0 ? totalW * CGFloat(displayValue) / maxStep : 0
                Capsule()
                    .fill(Color.accentColor)
                    .frame(width: fillW, height: trackHeight)
                    .position(x: fillW / 2, y: midY)

                // Tick marks
                ForEach(0..<steps, id: \.self) { i in
                    let x = maxStep > 0 ? totalW * CGFloat(i) / maxStep : 0
                    Circle()
                        .fill(i <= displayValue ? Color.accentColor : Color(.systemFill))
                        .frame(width: tickSize, height: tickSize)
                        .position(x: x, y: midY)
                }

                // Thumb
                let thumbX = maxStep > 0 ? totalW * CGFloat(displayValue) / maxStep : 0
                Circle()
                    .fill(.white)
                    .shadow(color: .black.opacity(0.15), radius: 2, y: 1)
                    .frame(width: thumbSize, height: thumbSize)
                    .position(x: thumbX, y: midY)
            }
            .contentShape(Rectangle())
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { drag in
                        let step = stepFromX(drag.location.x, width: totalW)
                        if step != dragValue { dragValue = step }
                    }
                    .onEnded { drag in
                        let step = stepFromX(drag.location.x, width: totalW)
                        dragValue = nil
                        onChanged(step)
                    }
            )
        }
        .frame(height: thumbSize + 8)
    }

    private func stepFromX(_ x: CGFloat, width: CGFloat) -> Int {
        guard width > 0, steps > 1 else { return 0 }
        let fraction = x / width
        let clamped = min(max(fraction, 0), 1)
        return Int((clamped * CGFloat(steps - 1)).rounded())
    }
}

private struct AppearanceSettingsView: View {
    /// [T-turn-cost] Currency for the per-turn estimate; the rate only matters
    /// for CNY. Both are display-only.
    @AppStorage("appearanceMode") private var appearanceMode: Int = 0
    @AppStorage("appIconMode") private var appIconMode: Int = 0
    @AppStorage("appLanguage") private var appLanguage: String = ""
    @AppStorage("launchScreen") private var launchScreen: Int = 0  // 0=Auto, 1=Last Session, 2=New Chat, 3=Home
    @AppStorage("toolPreviewEnabled") private var toolPreviewEnabled: Bool = true
    @AppStorage("chat.floatingWindowsEnabled") private var floatingWindowsEnabled = true
    @AppStorage("grouping.shareTitleExamples") private var shareTitleExamples = false
    private var useChineseFilingLabels: Bool {
        let language = appLanguage.isEmpty ? (Locale.preferredLanguages.first ?? "") : appLanguage
        return language.lowercased().hasPrefix("zh")
    }
    /// 0 = Return inserts a newline (default), 1 = Return sends the message.
    @AppStorage("returnKeyBehavior") private var returnKeyBehavior: Int = 0
    @AppStorage(StopConfirmPolicy.settingsKey) private var confirmBeforeStopping: Bool = StopConfirmPolicy.defaultValue
    /// When true, holds `UIApplication.isIdleTimerDisabled` while any session
    /// is running a task. See `KeepScreenAwakeController`.
    @AppStorage("keepScreenAwakeDuringTasks") private var keepScreenAwakeDuringTasks: Bool = false
    @AppStorage(AlwaysOnController.idleSecondsKey) private var alwaysOnIdleSeconds: Int = 0
    /// [T-keyboard-auto-pop default flip] When true, the input field becomes
    /// the first responder ~1.5 s after the model finishes a reply (the
    /// historical behavior). ON by default — most users want the composer
    /// ready for a follow-up immediately. Existing users who explicitly
    /// toggled OFF keep their stored false; users who never opened the
    /// toggle get the new ON default via @AppStorage's fallback.
    @AppStorage("chat.autoFocusAfterReply") private var autoFocusAfterReply: Bool = true
    /// [T-thinking-auto-expand-toggle] When true (default, historical
    /// behavior) a NEW streaming thinking block auto-expands while reasoning
    /// streams. When false it stays collapsed until tapped. Read at
    /// block-mount time in ThinkingBlockView.
    @AppStorage("chat.autoExpandThinking") private var autoExpandThinking: Bool = true
    /// [T-115-collapse-tools] When true, consecutive tool calls in a reply are
    /// folded into a single "Ran N tools" row (App Store 1.15 折叠连续工具调用).
    @AppStorage(ToolFoldPlanner.settingsKey) private var collapseConsecutiveToolCalls: Bool = ToolFoldPlanner.defaultValue
    @AppStorage(ToolDetailsDisplayPolicy.settingsKey) private var showToolDetails = ToolDetailsDisplayPolicy.defaultValue
    @ObservedObject private var fontSettings = FontSettings.shared
    @ObservedObject private var recentSection = UnreadSectionModel.shared

    private let iconOptions: [AppIconOption] = [
        AppIconOption(id: 0, title: "Automatic", subtitle: "Follows system", iconName: nil, imageName: "AlternateIcons/AppIcon-Light"),
        AppIconOption(id: 1, title: "Light", subtitle: "Always light", iconName: "AppIcon-Light", imageName: "AlternateIcons/AppIcon-Light"),
        AppIconOption(id: 2, title: "Dark", subtitle: "Always dark", iconName: "AppIcon-Dark", imageName: "AlternateIcons/AppIcon-Dark"),
        AppIconOption(id: 3, title: "Light (Legacy)", subtitle: "Classic light icon", iconName: "AppIcon-LegacyLight", imageName: "AlternateIcons/AppIcon-LegacyLight"),
        AppIconOption(id: 4, title: "Dark (Legacy)", subtitle: "Classic dark icon", iconName: "AppIcon-LegacyDark", imageName: "AlternateIcons/AppIcon-LegacyDark"),
    ]

    var body: some View {
        List {
            Section {
                Picker("Theme", selection: $appearanceMode) {
                    Text("System").tag(0)
                    Text("Light").tag(1)
                    Text("Dark").tag(2)
                }
                .pickerStyle(.segmented)
            } header: {
                Text("Theme")
            } footer: {
                Text("Override the system appearance for this app.")
            }
            .onChange(of: appearanceMode) { _ in
                guard let windowScene = UIApplication.shared.connectedScenes.first as? UIWindowScene else { return }
                windowScene.windows.forEach { window in
                    window.overrideUserInterfaceStyle = appearanceMode == 1 ? .light : appearanceMode == 2 ? .dark : .unspecified
                }
            }

            Section {
                Picker("Launch Session", selection: $launchScreen) {
                    Text("Auto").tag(0)
                    Text("Last Session").tag(1)
                    Text("New Chat").tag(2)
                    Text("Home").tag(3)
                }
            } header: {
                Text("Launch Session")
            } footer: {
                Text("Choose what to show when the app starts. \"Auto\" opens a new chat if the last session is older than 15 minutes.")
            }

            // Auto-grouping default is OFF on principle: it costs nothing
            // extra (it rides the title-generation call), but it moves user
            // data without being asked — a behavior the user must opt into.
            // No pendingSettingsReopen dance here: that exists only because
            // appLanguage rebuilds the root via .id(); a plain toggle has no
            // such side effect.
            Section {
                Toggle("Auto-Grouping", isOn: autoGroupingBinding)
                Toggle(isOn: $shareTitleExamples) {
                    Text(verbatim: useChineseFilingLabels ? "使用会话标题辅助分组" : "Use chat titles for grouping")
                }
            } header: {
                Text("Grouping")
            } footer: {
                Text("When a chat's title is first generated, also file it into a matching existing group. Runs once per chat, only uses groups you already created, and leaves the chat ungrouped when nothing matches.")
                Text(verbatim: useChineseFilingLabels
                     ? "启用后，分组建议会向标题模型发送其他未锁定会话的标题示例，每组最多 5 条。"
                     : "When enabled, grouping suggestions send the title model up to five examples per group from other unlocked chats.")
            }

            Section {
                Picker(AppLocalized("Return Key"), selection: $returnKeyBehavior) {
                    Text(AppLocalized("Newline")).tag(0)
                    Text(AppLocalized("Send")).tag(1)
                }
                .pickerStyle(.segmented)
            } header: {
                Text("Return Key")
            } footer: {
                Text("Choose whether the Return key in the chat input inserts a newline or sends the message. Hardware Shift+Return always inserts a newline.")
            }

            Section {
                Toggle("Show Recent Section", isOn: $recentSection.isEnabled)
                Picker("Recent Section Size", selection: $recentSection.maxVisible) {
                    ForEach(UnreadSectionModel.sizeChoices, id: \.self) { size in
                        Text("\(size)").tag(size)
                    }
                }
            } header: {
                Text("Recent / Unread")
            } footer: {
                Text("Unread chats and locally active recent chats are mirrored at the top of the session list. The original rows remain in their groups.")
            }

            Section {
                Toggle(AppLocalized("Confirm Before Stopping"), isOn: $confirmBeforeStopping)
            } header: {
                Text(AppLocalized("Stop Button"))
            } footer: {
                Text(AppLocalized("Ask before stopping the current reply when no sub agents or scheduled tasks are running. Long-press the Stop button to switch this option quickly."))
            }

            Section {
                Toggle(AppLocalized("Keep Screen Awake"), isOn: $keepScreenAwakeDuringTasks)
                Picker(AppLocalized("Screen Saver"), selection: $alwaysOnIdleSeconds) {
                    Text(AppLocalized("Off")).tag(0)
                    Text(AppLocalized("30 seconds")).tag(30)
                    Text(AppLocalized("1 minute")).tag(60)
                    Text(AppLocalized("2 minutes")).tag(120)
                    Text(AppLocalized("5 minutes")).tag(300)
                    if alwaysOnIdleSeconds > 0, ![30, 60, 120, 300].contains(alwaysOnIdleSeconds) {
                        Text("\(alwaysOnIdleSeconds) 秒").tag(alwaysOnIdleSeconds)
                    }
                }
            } header: {
                Text("Keep Screen Awake")
            } footer: {
                Text("Prevent the screen from sleeping while any session is running a task. May increase battery drain.")
            }

            Section {
                Toggle(AppLocalized("Auto-Focus Input After Reply"), isOn: $autoFocusAfterReply)
            } header: {
                Text("Auto-Focus Input After Reply")
            } footer: {
                Text("When on, the keyboard pops up automatically after the model finishes replying so the input is ready for a follow-up. On by default; turn off if you prefer to read the response without an unexpected keyboard.")
            }

            // [T-compact-settings-single-entry] One editor owns the preference,
            // budget and provider limit controls; Appearance is navigation only.
            Section {
                NavigationLink(destination: AutoContextCompactionSettingsView()) {
                    Text("Auto Context Compression Settings")
                }
            } header: {
                Text("上下文")
            } footer: {
                Text("Configure automatic context compression, the token budget, and provider turn limits in one place.")
            }

            Section {
                Toggle("聊天浮窗", isOn: $floatingWindowsEnabled)
                    .onChange(of: floatingWindowsEnabled) { enabled in
                        if !enabled { ChatFloatingStore.shared.reset() }
                    }
            } header: {
                Text("浮窗")
            } footer: {
                Text("将预览收为可拖动的图标，点按重新打开，长按关闭。每个会话最多保留三个，关闭开关会清空所有浮窗。")
            }
            Section {
                Toggle(AppLocalized("Tool Preview Window"), isOn: $toolPreviewEnabled)
            } header: {
                Text("Tool Status Bar")
            } footer: {
                Text("Show a live preview thumbnail alongside the tool status bar during agent execution.")
            }

            // [T-thinking-auto-expand-toggle] Whether a NEW streaming thinking
            // block opens expanded (historical behavior, default) or stays
            // collapsed. Only affects the streaming auto-expand; manual taps
            // always work either way.
            Section {
                Toggle(AppLocalized("Expand Thinking While Streaming"), isOn: $autoExpandThinking)
            } header: {
                Text("Deep Thinking")
            } footer: {
                Text("When on, a new thinking block expands automatically while the model is reasoning and collapses when it finishes. When off, thinking blocks stay collapsed — tap one to read it.")
            }

            // [T-115-collapse-tools] App Store 1.15 "折叠连续工具调用": when on,
            // runs of CONSECUTIVE tool calls inside one assistant message fold
            // into a single "Ran N tools" row with the total elapsed time (the
            // sum of each block's toolDuration, or live elapsed for the running
            // tail). Tapping the row expands it back to individual capsules.
            // Render-side only — message model, persistence and logs are
            // untouched; off by default so existing chat appearance is unchanged.
            Section {
                Toggle(AppLocalized("Fold Consecutive Tool Calls"), isOn: $collapseConsecutiveToolCalls)
                Toggle(AppLocalized("Show Tool Details"), isOn: $showToolDetails)
            } header: {
                Text("Tool Calls")
            } footer: {
                Text("When on, consecutive tool calls in a reply fold into one row showing how many ran and the total time. Tap the row to expand.")
                Text("Shows short parameters and results under each tool. Tap to view full details. Folding remains independent.")
            }
            // [T-115-collapse-tools] Applying the setting takes effect on the
            // NEXT open chat (snapshot rebuilds read the key directly). For the
            // CURRENT chat, ask the message list to re-snapshot immediately —
            // the coordinator re-reads the key and folds/unfolds in place.
            .onChange(of: collapseConsecutiveToolCalls) { _ in
                NotificationCenter.default.post(
                    name: .messageListNeedsResnapshot,
                    object: nil
                )
            }
            .onChange(of: showToolDetails) { _ in
                NotificationCenter.default.post(name: .messageListNeedsResnapshot, object: nil)
            }

            Section {
                FontScaleRow(
                    label: "Chat Input",
                    level: $fontSettings.chatInputScale
                )
                FontScaleRow(
                    label: "Message Text",
                    level: $fontSettings.messageBaseScale
                )
                FontScaleRow(
                    label: "App Base",
                    level: $fontSettings.appBaseScale
                )
                if fontSettings.isModified {
                    Button("Reset to Defaults") {
                        fontSettings.resetToDefaults()
                    }
                    .foregroundStyle(.red)
                    .frame(maxWidth: .infinity, alignment: .center)
                }
            } header: {
                Text("Font Size")
            } footer: {
                Text("Scale fonts for chat input, message content, and general app text. Changes apply immediately.")
            }

            if UIApplication.shared.supportsAlternateIcons {
                Section {
                    ForEach(iconOptions) { option in
                        Button {
                            guard appIconMode != option.id else { return }
                            appIconMode = option.id
                            UIApplication.shared.setAlternateIconName(option.iconName) { error in
                                if let error = error {
                                    print("[AppIcon] Failed to set icon: \(error.localizedDescription)")
                                }
                            }
                        } label: {
                            HStack(spacing: 14) {
                                if let img = UIImage(named: option.imageName) {
                                    Image(uiImage: img)
                                        .resizable()
                                        .aspectRatio(contentMode: .fill)
                                        .frame(width: 60, height: 60)
                                        .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
                                        .overlay(
                                            RoundedRectangle(cornerRadius: 14, style: .continuous)
                                                .stroke(Color.primary.opacity(0.15), lineWidth: 0.5)
                                        )
                                }
                                VStack(alignment: .leading, spacing: 2) {
                                    // `option.title` / `option.subtitle` are fixed English
                                    // keys ("Automatic", "Light", "Always light", etc.).
                                    // Wrap in LocalizedStringKey so the catalog lookup kicks
                                    // in — Text(String) would render them verbatim.
                                    Text(LocalizedStringKey(option.title))
                                        .foregroundStyle(.primary)
                                    Text(LocalizedStringKey(option.subtitle))
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                }
                                Spacer()
                                if appIconMode == option.id {
                                    Image(systemName: "checkmark.circle.fill")
                                        .foregroundStyle(.blue)
                                        .font(.title3)
                                }
                            }
                            .padding(.vertical, 4)
                        }
                    }
                } header: {
                    Text("App Icon")
                } footer: {
                    Text("\"Automatic\" uses the system icon which adapts to Dark Mode on iOS 18+.")
                }
            }

            Section {
                ForEach(supportedLanguages) { lang in
                    Button {
                        // Persist a reopen-hint BEFORE flipping appLanguage —
                        // the @AppStorage write triggers the root
                        // `.id(appLanguage)` rebuild in MinisApp.swift, which
                        // drops the entire view tree including the Settings
                        // sheet. ContentView/SettingsSheet read this flag on
                        // re-mount and reopen the sheet + push back to the
                        // Appearance page so the user lands where they were
                        // with all strings rendered in the new language.
                        UserDefaults.standard.set("appearance", forKey: "pendingSettingsReopen")
                        // [T-ios-stacknav-transition-attributegraph-race] The
                        // `.id(appLanguage)` re-key below is the app's only
                        // unconditional WHOLE-TREE teardown, and a chat can be
                        // streaming underneath this sheet while it happens —
                        // the same hosting-subgraph race the push/pop observers
                        // guard, with every mounted vm outgoing at once. Pin
                        // them all across the re-mount. No-ops when nothing is
                        // processing, which is the overwhelmingly common case.
                        ViewModelCache.shared.suspendAllForTreeRemount()
                        appLanguage = lang.id
                        Bundle.setLanguage(lang.id.isEmpty ? nil : lang.id)
                    } label: {
                        HStack(spacing: 12) {
                            if !lang.flag.isEmpty {
                                Text(lang.flag).font(.title2)
                            } else {
                                Image(systemName: "globe")
                                    .font(.title3)
                                    .foregroundStyle(.secondary)
                                    .frame(width: 28)
                            }
                            Text(lang.name)
                                .foregroundStyle(.primary)
                            Spacer()
                            if appLanguage == lang.id {
                                Image(systemName: "checkmark")
                                    .foregroundStyle(.blue)
                            }
                        }
                    }
                }
            } header: {
                Text("Language")
            } footer: {
                Text("Override the display language for this app. \"System\" follows your device language.")
            }

        }
        .navigationTitle("Appearance")
        .navigationBarTitleDisplayMode(.inline)
        .background(InteractivePopGestureDisabler())
    }

    /// UserDefaults-backed binding (not @AppStorage: the key is read at
    /// title-generation time in AIChatViewModel, so a plain defaults write is
    /// the single source of truth).
    private var autoGroupingBinding: Binding<Bool> {
        Binding(
            get: { UserDefaults.standard.bool(forKey: "autoGroupingEnabled") },
            set: { UserDefaults.standard.set($0, forKey: "autoGroupingEnabled") }
        )
    }
}

/// Disables the navigation controller's interactive pop gesture on the hosting page
/// to prevent conflict with horizontal Slider drag.
private struct InteractivePopGestureDisabler: UIViewRepresentable {
    func makeUIView(context: Context) -> UIView {
        let view = GestureDisablerView()
        return view
    }
    func updateUIView(_ uiView: UIView, context: Context) {}

    private class GestureDisablerView: UIView {
        override func didMoveToWindow() {
            super.didMoveToWindow()
            setPopGesture(enabled: false)
        }
        override func willMove(toWindow newWindow: UIWindow?) {
            super.willMove(toWindow: newWindow)
            if newWindow == nil { setPopGesture(enabled: true) }
        }
        private func setPopGesture(enabled: Bool) {
            // Walk the responder chain to find the UINavigationController
            var responder: UIResponder? = self
            while let r = responder {
                if let nav = r as? UINavigationController {
                    nav.interactivePopGestureRecognizer?.isEnabled = enabled
                    return
                }
                responder = r.next
            }
        }
    }
}

// MARK: - Settings Sheet

private enum SettingsDestination: Hashable {
    case providers
    case providerDetail(instanceId: String)
    case modelGroups
    case modelGroupDetail(groupId: String)
    case usage
    case skills
    // [T-ios-assistant-header-open-soul]
    case soul
    // [T-tools-master-switch]
    case tools
    case memory
    case storage
    case mountedFolders
    case sharedFolders
    case logs
    case appearance
    case background
    case about
    case permissions
    case environments
    // [T-mcp-oauth-deeplink]
    case mcpIntegrations
    case mcpServerDetail(serverId: String)
}

private struct SettingsSheet: View {
    @Binding var showTerminal: Bool
    @AppStorage("appearanceMode") private var appearanceMode: Int = 0
    @Environment(\.dismiss) private var dismiss
    @ObservedObject private var deepLink = DeepLinkCoordinator.shared
    @State private var navPath = NavigationPath()
    @State private var showFeedbackDialog = false

    var body: some View {
        NavigationStack(path: $navPath) {
            List {
                Section {
                    NavigationLink {
                        ProviderInstancesView()
                    } label: {
                        if #available(iOS 26, *) {
                            Label("Manage Providers", systemImage: "key.circle.fill")
                        } else {
                            Label("Manage Providers", systemImage: "lock.circle.fill")
                        }
                    }

                    NavigationLink {
                        ModelGroupsView()
                    } label: {
                        Label("Model Groups", systemImage: "gearshape.circle.fill")
                    }

                    NavigationLink {
                        UsageStatsView()
                    } label: {
                        Label("Token Usage", systemImage: "chart.line.uptrend.xyaxis.circle.fill")
                    }
                } header: {
                    Text("LLM Providers")
                } footer: {
                    Text("Configure which models the agent uses, manage API keys & OAuth for each provider, and create model groups for fallback or load balancing.")
                }

                Section("Appearance") {
                    NavigationLink {
                        AppearanceSettingsView()
                    } label: {
                        Label {
                            Text("Appearance")
                        } icon: {
                            Image(systemName: "paintbrush.fill")
                                .font(.system(size: 9))
                                .foregroundStyle(.white)
                                .frame(width: 21, height: 21)
                                .background(.indigo, in: Circle())
                        }
                    }
                }

                Section("Agent Runtime") {
                    // [T-tools-granular-switches] First row: per-tool switches.
                    NavigationLink {
                        ToolsSettingsView()
                    } label: {
                        Label {
                            Text(AppLocalized("Agent Tools"))
                        } icon: {
                            Image(systemName: "wrench.and.screwdriver.fill")
                                .font(.system(size: 9))
                                .foregroundStyle(.white)
                                .frame(width: 21, height: 21)
                                .background(.indigo, in: Circle())
                        }
                    }
                    // [T-sub-agents-v1] Directly under Agent Tools: the two pages
                    // are the tool surface (which tools exist) and the delegation
                    // surface (who runs a delegated task), so they read as a pair.
                    NavigationLink {
                        HelperSettingsView()
                    } label: {
                        Label {
                            Text(AppLocalized("Sub Agents"))
                        } icon: {
                            // [T-agent-icon] Same violet and glyph the agent block
                            // and tool sheet use in chat, so the settings row reads
                            // as the same feature. `glyph` is the bare figure pair
                            // meant for a caller that already draws the disc — the
                            // wider person.2.wave.2 reached the edge of the 21pt
                            // circle at this section's icon size.
                            Image(systemName: HelperAccent.glyph)
                                .font(.system(size: 9))
                                .foregroundStyle(.white)
                                .frame(width: 21, height: 21)
                                .background(HelperAccent.color, in: Circle())
                        }
                    }
                    NavigationLink {
                        SkillsManagementView()
                    } label: {
                        Label {
                            Text("Skills")
                        } icon: {
                            Image(systemName: "puzzlepiece.extension")
                                .font(.system(size: 9))
                                .foregroundStyle(.white)
                                .frame(width: 21, height: 21)
                                .background(.blue, in: Circle())
                        }
                    }
                    NavigationLink {
                        SoulSettingsView()
                    } label: {
                        Label {
                            Text("Soul")
                        } icon: {
                            Image(systemName: "sparkles")
                                .font(.system(size: 11))
                                .foregroundStyle(.white)
                                .frame(width: 21, height: 21)
                                .background(.pink, in: Circle())
                        }
                    }
                    NavigationLink {
                        MemoryManagementView()
                    } label: {
                        Label {
                            Text("Memory")
                        } icon: {
                            Image(systemName: "brain.head.profile")
                                .font(.system(size: 9))
                                .foregroundStyle(.white)
                                .frame(width: 21, height: 21)
                                .background(.purple, in: Circle())
                        }
                    }
                    NavigationLink {
                        MCPIntegrationsView()
                    } label: {
                        Label {
                            Text("MCP Integrations")
                        } icon: {
                            Image(systemName: "square.stack.3d.up")
                                .font(.system(size: 9))
                                .foregroundStyle(.white)
                                .frame(width: 21, height: 21)
                                .background(.teal, in: Circle())
                        }
                    }
                    NavigationLink {
                        AutoContextCompactionSettingsView()
                    } label: {
                        Label {
                            Text("Auto Context Compression")
                        } icon: {
                            Image(systemName: "text.badge.minus")
                                .font(.system(size: 9))
                                .foregroundStyle(.white)
                                .frame(width: 21, height: 21)
                                .background(.blue, in: Circle())
                        }
                    }
                    NavigationLink {
                        EnvironmentVariablesView()
                    } label: {
                        Label {
                            Text("Environment Variables")
                        } icon: {
                            Image(systemName: "terminal")
                                .font(.system(size: 9))
                                .foregroundStyle(.white)
                                .frame(width: 21, height: 21)
                                .background(.green, in: Circle())
                        }
                    }
                }

                Section("Storage") {
                    NavigationLink {
                        StorageManagementView()
                    } label: {
                        Label {
                            Text("Storage")
                        } icon: {
                            Image(systemName: "archivebox")
                                .font(.system(size: 9))
                                .foregroundStyle(.white)
                                .frame(width: 21, height: 21)
                                .background(.blue, in: Circle())
                        }
                    }
                    NavigationLink {
                        SharedFoldersSettingsView()
                    } label: {
                        Label {
                            Text("Shared Folders")
                        } icon: {
                            Image(systemName: "folder.fill.badge.person.crop")
                                .font(.system(size: 9))
                                .foregroundStyle(.white)
                                .frame(width: 21, height: 21)
                                .background(.green, in: Circle())
                        }
                    }
                    NavigationLink {
                        MountedFoldersSettingsView()
                    } label: {
                        Label {
                            Text("Mount External Folders")
                        } icon: {
                            Image(systemName: "externaldrive.badge.plus")
                                .font(.system(size: 9))
                                .foregroundStyle(.white)
                                .frame(width: 21, height: 21)
                                .background(.orange, in: Circle())
                        }
                    }
                    if #available(iOS 17.0, *) {
                        NavigationLink {
                            // v2 is the default sync engine; legacy v1
                            // settings page is unreachable from here.
                            CloudSyncSettingsV2View()
                        } label: {
                            Label {
                                Text("iCloud Sync")
                            } icon: {
                                Image(systemName: "icloud")
                                    .font(.system(size: 9))
                                    .foregroundStyle(.white)
                                    .frame(width: 21, height: 21)
                                    .background(.cyan, in: Circle())
                            }
                        }
                    }
                    NavigationLink {
                        BackupAndRestoreView()
                    } label: {
                        Label {
                            // Not just "Backup": this screen is both halves of
                            // the feature, and on a new device restore is the
                            // only one the user is looking for.
                            Text("Backup & Restore")
                        } icon: {
                            // arrow.triangle.2.circlepath reads as a round trip
                            // rather than a one-way export.
                            Image(systemName: "arrow.triangle.2.circlepath")
                                .font(.system(size: 9))
                                .foregroundStyle(.white)
                                .frame(width: 21, height: 21)
                                .background(.indigo, in: Circle())
                        }
                    }
                }

                Section("Permissions") {
                    NavigationLink {
                        OffloadPermissionSettingsView()
                    } label: {
                        Label {
                            Text("Permissions")
                        } icon: {
                            Image(systemName: "lock.shield")
                                .font(.system(size: 9))
                                .foregroundStyle(.white)
                                .frame(width: 21, height: 21)
                                .background(.red, in: Circle())
                        }
                    }
                    if BiometricAuth.isAvailable {
                        NavigationLink {
                            FaceIDProtectionSettingsView()
                        } label: {
                            Label {
                                Text("\(BiometricAuth.biometryDisplayName) Protection")
                            } icon: {
                                // Match SF Symbol to the device's actual sensor — Touch ID
                                // devices showed a Face ID glyph here before.
                                Image(systemName: BiometricAuth.biometryIconName)
                                    .font(.system(size: 11))
                                    .foregroundStyle(.white)
                                    .frame(width: 21, height: 21)
                                    .background(.teal, in: Circle())
                            }
                        }
                    }
                }

                Section("Logs") {
                    NavigationLink {
                        LogManagementView()
                    } label: {
                        Label {
                            Text("Logs")
                        } icon: {
                            Image(systemName: "doc.text")
                                .font(.system(size: 9))
                                .foregroundStyle(.white)
                                .frame(width: 21, height: 21)
                                .background(.gray, in: Circle())
                        }
                    }
                }

                Section("About") {
                    NavigationLink {
                        AboutView()
                    } label: {
                        HStack(spacing: 8) {
                            Label {
                                Text("About Minis")
                            } icon: {
                                Image(systemName: "info")
                                    .font(.system(size: 9))
                                    .foregroundStyle(.white)
                                    .frame(width: 21, height: 21)
                                    .background(.indigo, in: Circle())
                            }
                            Spacer(minLength: 8)
                            AboutUpdateBadge()
                        }
                    }
                    Link(destination: URL(string: "https://openminis.github.io/privacy-policy.html")!) {
                        Label {
                            Text("Privacy Policy")
                        } icon: {
                            Image(systemName: "hand.raised")
                                .font(.system(size: 9))
                                .foregroundStyle(.white)
                                .frame(width: 21, height: 21)
                                .background(.teal, in: Circle())
                        }
                    }
                    Button {
                        showFeedbackDialog = true
                    } label: {
                        Label {
                            Text("Feedback")
                        } icon: {
                            Image(systemName: "bubble.left.and.bubble.right.fill")
                                .font(.system(size: 9))
                                .foregroundStyle(.white)
                                .frame(width: 21, height: 21)
                                .background(.indigo, in: Circle())
                        }
                    }
                    .foregroundStyle(.primary)
                    .confirmationDialog("Feedback", isPresented: $showFeedbackDialog, titleVisibility: .visible) {
                        Button("Report a Bug (GitHub)") {
                            if let url = Self.makeBugReportURL() { UIApplication.shared.open(url) }
                        }
                        Button("Feedback (Telegram)") {
                            if let url = URL(string: "https://t.me/+2NzhOJuzRyI1YmM1") { UIApplication.shared.open(url) }
                        }
                        Button("Feedback (Email)") {
                            if let url = Self.makeFeedbackEmailURL() { UIApplication.shared.open(url) }
                        }
                        Button("Cancel", role: .cancel) {}
                    }
                }

            }
            .navigationTitle("Settings")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Done") { dismiss() }
                }
            }
            .navigationDestination(for: SettingsDestination.self) { dest in
                switch dest {
                case .providers:
                    ProviderInstancesView()
                case .providerDetail(let id):
                    ProviderInstanceDetailView(instanceId: id)
                case .modelGroups:
                    ModelGroupsView()
                case .modelGroupDetail(let id):
                    ModelGroupDetailView(groupId: id)
                case .usage:
                    UsageStatsView()
                case .skills:
                    SkillsManagementView()
                case .soul:
                    SoulSettingsView()
                case .tools:
                    ToolsSettingsView()
                case .memory:
                    MemoryManagementView()
                case .storage:
                    StorageManagementView()
                case .mountedFolders:
                    MountedFoldersSettingsView()
                case .sharedFolders:
                    SharedFoldersSettingsView()
                case .logs:
                    // Pull a one-shot tab hint from the deep link router
                    // (e.g. `?tab=config-audit`). LogManagementView clears
                    // its local state independently; the published value
                    // here is consumed once and reset to nil.
                    LogManagementView(initialTab: deepLink.pendingLogsTab ?? "logs")
                        .onAppear { deepLink.pendingLogsTab = nil }
                case .appearance:
                    AppearanceSettingsView()
                case .background:
                    EnhancedBackgroundSettingsView()
                case .about:
                    AboutView()
                case .environments:
                    EnvironmentVariablesView()
                case .permissions:
                    OffloadPermissionSettingsView()
                // [T-mcp-oauth-deeplink] Detail = the list view told to open
                // the server's edit sheet on appear; a deleted/unknown server
                // just lands on the list (no crash, sensible fallback).
                case .mcpIntegrations:
                    MCPIntegrationsView()
                case .mcpServerDetail(let serverId):
                    MCPIntegrationsView(initialEditServerId: serverId)
                }
            }
            .onAppear {
                UpdateChecker.shared.autoCheckIfEnabled()
                applyPendingDeepLink()
                // Legacy flags — kept so older call sites keep working.
                if deepLink.showEnvironmentVariables {
                    navPath.append(SettingsDestination.environments)
                    deepLink.showEnvironmentVariables = false
                }
                if deepLink.showPermissions {
                    navPath.append(SettingsDestination.permissions)
                    deepLink.showPermissions = false
                }
                // Restore the user's location after a language-change rebuild.
                // AppearanceSettingsView's language picker writes this flag
                // right before flipping `appLanguage`, knowing the root
                // `.id(appLanguage)` will tear the whole tree down. ContentView
                // re-opens the sheet on re-mount; here we push back to the
                // destination so the user lands where they were, now rendered
                // in the new language.
                if let dest = UserDefaults.standard.string(forKey: "pendingSettingsReopen") {
                    UserDefaults.standard.removeObject(forKey: "pendingSettingsReopen")
                    switch dest {
                    case "appearance":
                        navPath.append(SettingsDestination.appearance)
                    default:
                        break
                    }
                }
            }
            .onChange(of: deepLink.pendingSettingsTarget) { _ in
                applyPendingDeepLink()
            }
        }
        .preferredColorScheme(appearanceMode == 1 ? .light : appearanceMode == 2 ? .dark : nil)
        .appFontScale()
    }

    /// Translate `DeepLinkCoordinator.pendingSettingsTarget` into a
    /// NavigationStack push and clear the pending value. Called from
    /// `onAppear` (cold-start deep link) and `onChange` (deep link
    /// arriving while the sheet is already open).
    ///
    /// `.environments` keeps its existing prefill semantics — the
    /// environments view consumes `pendingEnvVarCreate` separately on
    /// appear, so we only have to navigate here.
    private func applyPendingDeepLink() {
        guard let target = deepLink.pendingSettingsTarget else { return }
        // Reset path so deep links are predictable: a deep link always
        // lands on the requested destination as the only stack entry,
        // not on top of whatever the user was browsing earlier.
        navPath = NavigationPath()
        switch target {
        case .home:
            break // already at Settings root
        case .providers:
            navPath.append(SettingsDestination.providers)
        case .providerDetail(let id):
            navPath.append(SettingsDestination.providers)
            navPath.append(SettingsDestination.providerDetail(instanceId: id))
        case .modelGroups:
            navPath.append(SettingsDestination.modelGroups)
        case .modelGroupDetail(let id):
            navPath.append(SettingsDestination.modelGroups)
            navPath.append(SettingsDestination.modelGroupDetail(groupId: id))
        case .usage:
            navPath.append(SettingsDestination.usage)
        case .skills:
            navPath.append(SettingsDestination.skills)
        case .soul:
            navPath.append(SettingsDestination.soul)
        case .tools:
            navPath.append(SettingsDestination.tools)
        case .memory:
            navPath.append(SettingsDestination.memory)
        case .storage:
            navPath.append(SettingsDestination.storage)
        case .mountedFolders:
            navPath.append(SettingsDestination.mountedFolders)
        case .sharedFolders:
            navPath.append(SettingsDestination.sharedFolders)
        case .logs:
            navPath.append(SettingsDestination.logs)
        case .appearance:
            navPath.append(SettingsDestination.appearance)
        case .background:
            navPath.append(SettingsDestination.background)
        case .about:
            navPath.append(SettingsDestination.about)
        case .permissions:
            navPath.append(SettingsDestination.permissions)
        case .environments:
            navPath.append(SettingsDestination.environments)
        case .mcpIntegrations:
            navPath.append(SettingsDestination.mcpIntegrations)
        case .mcpServerDetail(let id):
            navPath.append(SettingsDestination.mcpServerDetail(serverId: id))
        }
        deepLink.pendingSettingsTarget = nil
    }

    /// Compose the feedback mailto URL with a prefilled body that includes
    /// app version, iOS version, and a machine identifier, plus a prompt
    /// asking the user to attach a screenshot manually (mailto:// can't
    /// auto-attach). Using URLComponents so the subject and body go through
    /// proper URL encoding without hand-rolling addingPercentEncoding calls.
    fileprivate static func makeFeedbackEmailURL() -> URL? {
        let bundle = Bundle.main
        let appVersion = bundle.infoDictionary?["CFBundleShortVersionString"] as? String ?? "?"
        let build = bundle.infoDictionary?["CFBundleVersion"] as? String ?? "?"
        let iosVersion = UIDevice.current.systemVersion
        let device = machineIdentifier()

        let body = """
        Please describe your feedback:


        ---
        App Version: \(appVersion) (\(build))
        iOS Version: \(iosVersion)
        Device: \(device)

        Screenshot (optional): Please attach a screenshot if relevant.
        """

        var components = URLComponents()
        components.scheme = "mailto"
        components.path = "dev@openminis.app"
        components.queryItems = [
            URLQueryItem(name: "subject", value: "Minis Feedback"),
            URLQueryItem(name: "body", value: body),
        ]
        return components.url
    }

    /// Build the GitHub Issue URL with a bilingual bug-report template
    /// pre-filled with platform / OS / app / device info. SwiftUI `Link`
    /// hands the URL to UIApplication.shared.open, which routes to Safari.
    fileprivate static func makeBugReportURL() -> URL? {
        let bundle = Bundle.main
        let appVersion = bundle.infoDictionary?["CFBundleShortVersionString"] as? String ?? "?"
        let build = bundle.infoDictionary?["CFBundleVersion"] as? String ?? "?"
        let iosVersion = UIDevice.current.systemVersion
        let device = machineIdentifier()

        let body = """
        ## 📝 Problem Summary

        <!-- Briefly describe the issue you encountered -->


        ## 📱 Basic Information

        | Field | Value |
        |-------|-------|
        | Platform | iOS |
        | OS Version | iOS \(iosVersion) |
        | Minis Version | \(appVersion) (build \(build)) |
        | Device Model | \(device) |

        ## 🔁 Steps to Reproduce

        1.
        2.
        3.

        ## ❌ Error Details

        ```
        paste error here
        ```

        ## ✅ Expected Behavior



        ## 🗂️ Additional Information

        """

        var components = URLComponents(string: "https://github.com/OpenMinis/OpenMinis/issues/new")
        components?.queryItems = [
            URLQueryItem(name: "template", value: "bug_report.md"),
            URLQueryItem(name: "title", value: "[Bug] "),
            URLQueryItem(name: "body", value: body),
        ]
        return components?.url
    }

    /// Returns the hardware model identifier, e.g. "iPhone16,2".
    /// `UIDevice.current.model` returns the generic "iPhone" / "iPad" and
    /// isn't useful in a bug report, so we fall back to utsname.
    private static func machineIdentifier() -> String {
        var sys = utsname()
        uname(&sys)
        let id = withUnsafePointer(to: &sys.machine) {
            $0.withMemoryRebound(to: CChar.self, capacity: Int(_SYS_NAMELEN)) {
                String(cString: $0)
            }
        }
        return id.isEmpty ? UIDevice.current.model : id
    }
}

#Preview {
    ContentView()
}

/// Rotate-and-pause animation for the "syncing" title indicator. Period
/// scales with the active throttle so the user can tell at a glance how
/// fast sync is going: full speed = quick pulses, background = slow.
///
/// Loop is driven by a `.task` whose Task is cancelled automatically when
/// the view disappears. Earlier versions used `onAppear { tick() }` with
/// a self-rescheduling `DispatchQueue.main.asyncAfter` chain, which never
/// stopped the old chain — so each tab-switch back to home spawned a new
/// chain on top of the previous one, doubling/quadrupling perceived
/// rotation speed until the view tree rebuilt.
private struct PulseRotateIcon: View {
    @State private var rotation: Double = 0
    var body: some View {
        Image(systemName: "arrow.triangle.2.circlepath")
            .font(.system(size: 11, weight: .semibold))
            .foregroundStyle(.primary)
            .rotationEffect(.degrees(rotation))
            .task { await pulseLoop() }
    }
    /// Reads SyncCore's currentSendDelay (5s sync sheet → 60s background)
    /// and converts to an animation cadence: animation phase ≈ delay/4,
    /// hold phase ≈ delay/4. Clamped so it never feels frozen or frantic.
    private func currentPeriod() -> (anim: TimeInterval, hold: TimeInterval) {
        let delay: TimeInterval
        if #available(iOS 17.0, *) {
            delay = SyncCore.shared.currentSendDelay
        } else {
            delay = 10
        }
        // 5s → 1.0s anim + 1.0s hold → ~2s period (active)
        // 15s → 1.5s anim + 1.5s hold
        // 30s → 2.0s anim + 2.0s hold
        // 60s → 2.5s anim + 2.5s hold (slow)
        let anim = max(0.8, min(2.5, delay / 12 + 0.5))
        let hold = anim
        return (anim, hold)
    }
    @MainActor
    private func pulseLoop() async {
        while !Task.isCancelled {
            let (anim, hold) = currentPeriod()
            withAnimation(.easeInOut(duration: anim)) {
                rotation += 180
            }
            let total = UInt64((anim + hold) * 1_000_000_000)
            try? await Task.sleep(nanoseconds: total)
        }
    }
}

/// Transient confirmation banner shown after a Force Sync runs against
/// a multi-session selection. Floats at the top of the home view, fades
/// in and out over ~4s. Mirrors the iOS system "Now playing" pill.
private struct ForceSyncToastBanner: View {
    let text: String
    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: "icloud.and.arrow.up")
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(.white)
            Text(text)
                .font(.subheadline.weight(.medium))
                .foregroundStyle(.white)
                .lineLimit(2)
                .multilineTextAlignment(.leading)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .background(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .fill(Color.accentColor.opacity(0.92))
        )
        .shadow(color: .black.opacity(0.18), radius: 8, y: 3)
        .padding(.horizontal, 16)
        .frame(maxWidth: 480)
    }
}


// [T-notification-tap-ios15] These used to no-op below iOS 16, which is the
// whole reason a notification tap landed on the home list instead of the
// session it was about. Kept as named shims so the call sites stay untouched,
// but they now forward on every supported OS.
@MainActor
func nnsMarkHandled() {
    NotificationNavigationStore.shared.markHandled()
}

@MainActor
func nnsTakePending() -> String? {
    NotificationNavigationStore.shared.takePending()
}

@MainActor
var nnsHandledRecently: Bool {
    NotificationNavigationStore.shared.handledRecently
}

// V64R: global soft-budget settings; original hard-window safety stays intact.
private struct AutoContextCompactionSettingsView: View {
    @AppStorage(AutoCompactionPreferences.enabledKey) private var enabled = false
    @AppStorage(ProviderTurnLimitPreferences.enabledKey) private var turnLimitEnabled = false
    private var turnLimitBinding: Binding<Bool> {
        Binding(
            get: { turnLimitEnabled },
            set: { value in
                let preferences = ProviderTurnLimitPreferences()
                preferences.enabled = value
                turnLimitEnabled = preferences.enabled
            }
        )
    }
    @State private var budgetText = String(AutoCompactionPreferences().budgetTokens)
    @State private var saved = false
    /// [T-context-window-in-compaction] The window cap lives beside the
    /// compression budget it feeds: both describe how much history a request
    /// may carry, so a separate settings row would have split one decision
    /// across two screens. This binding edits the SAME budget as the text
    /// field below — it is not a second, inert preference.
    private var windowPresetBinding: Binding<Int> {
        Binding(
            get: {
                let current = AutoCompactionPreferences().budgetTokens
                return [32_768, 65_536, 131_072, 204_800].contains(current) ? current : 0
            },
            set: { value in
                var preferences = AutoCompactionPreferences()
                preferences.budgetTokens = value == 0 ? AutoCompactionBudget.defaultTokens : value
                budgetText = String(preferences.budgetTokens)
                saved = true
            }
        )
    }
    private var parsedBudget: Int? {
        let text = budgetText.trimmingCharacters(in: .whitespacesAndNewlines)
        if text.isEmpty { return AutoCompactionBudget.defaultTokens }
        return AutoCompactionBudget.parse(text)
    }
    var body: some View {
        Form {
            Section {
                Toggle("Auto Context Compression", isOn: $enabled)
            } footer: {
                Text("Automatically summarize older context at 85% of the effective budget. A lower model or model-group limit takes priority.")
            }
            Section {
                Toggle("自动处理供应商轮数限制", isOn: turnLimitBinding)
            } header: { Text("供应商轮数限制") } footer: {
                Text("识别并记住已确认的轮数上限，在接近上限前自动整理历史并续接；成功后保留一条记录。不会对所有模型统一按100轮处理。普通容量压缩仍按原设置显示。")
            }
            Section {
                Picker("上限", selection: windowPresetBinding) {
                    Text("自动（按模型）").tag(0)
                    Text("32K").tag(32_768)
                    Text("64K").tag(65_536)
                    Text("128K").tag(131_072)
                    Text("200K").tag(204_800)
                }
            } header: { Text("上下文窗口") } footer: {
                Text("选一个预设会直接写入下面的 Token Budget；压缩在该预算的 85% 触发。调小更省钱、更快，但聊久了更容易忘事。")
            }
            Section {
                TextField("Token Budget", text: $budgetText)
                    .keyboardType(.numberPad)
                    .onChange(of: budgetText) { _ in saved = false }
                Button("Save Budget") {
                    guard let value = parsedBudget else { return }
                    var preferences = AutoCompactionPreferences()
                    preferences.budgetTokens = value
                    budgetText = String(preferences.budgetTokens)
                    saved = true
                }.disabled(parsedBudget == nil)
                if saved { Label("Saved", systemImage: "checkmark.circle") }
            } header: { Text("Token Budget") }
            Section {
                if let value = parsedBudget {
                    Text(String(format: AppLocalized("Compression trigger at this budget: %@ tokens"), String(Int(Double(value) * 0.85))))
                } else {
                    Text("Enter a whole token count from 1,024 to 100,000,000. Leave empty to use 256,000.")
                        .foregroundColor(.red)
                }
                Text("This is a soft target, not a larger model window. Turning it off keeps the original model-window protection.")
                Text("Summaries may omit details. Original chat history is retained; the current turn and tool-call pairs are protected.")
            }
        }
        .navigationTitle("Auto Context Compression")
        .navigationBarTitleDisplayMode(.inline)
    }
}


// MARK: - [T-session-photo-icon] PHPicker delegate for the session icon

/// One-shot picker delegate. Retained by its @StateObject owner because
/// PHPicker's delegate is weak. Snapshot the completion BEFORE async loading:
/// choosing A, then B must never send A's result to B's mutable callback.
private final class SessionIconPhotoPicker: NSObject, ObservableObject, PHPickerViewControllerDelegate {
    private var completions: [ObjectIdentifier: (UIImage) -> Void] = [:]

    /// Bind to the actual picker, not a mutable "latest target". This also
    /// isolates requests during UIKitPickerPresenter's delayed presentation.
    func setCompletion(_ completion: @escaping (UIImage) -> Void, for picker: PHPickerViewController) {
        completions[ObjectIdentifier(picker)] = completion
    }

    func picker(_ picker: PHPickerViewController, didFinishPicking results: [PHPickerResult]) {
        let completion = completions.removeValue(forKey: ObjectIdentifier(picker))
        picker.dismiss(animated: true)
        guard let provider = results.first?.itemProvider,
              provider.canLoadObject(ofClass: UIImage.self) else { return }
        provider.loadObject(ofClass: UIImage.self) { object, _ in
            guard let image = object as? UIImage else { return }
            DispatchQueue.main.async { completion?(image) }
        }
    }
}

/// [FEAT-261026-20] Sessions with a user_ask card still waiting for an answer:
/// pending and not past its deadline. Drawn on the row's corner and on a
/// folded group's header with the card's own glyph.
///
/// Not a `SessionBadgeState`: the badge queue is persisted, pushed by events,
/// cleared when the chat is opened and filtered to the last 24 h for groups,
/// while this lasts exactly as long as the card does (opening the chat does
/// not answer it; a card with no timeout may wait for days). It is derived
/// live from `UserAskCenter.asks`, whose every resolution (answered, timed
/// out by its 1 s tick, dismissed, superseded by a new message) publishes.
/// The set is published only when it changes, so the many `asks` writes of a
/// card being answered (each keystroke restarts its countdown) do not
/// re-evaluate every row.
@MainActor
final class UserAskPendingIndex: ObservableObject {
    static let shared = UserAskPendingIndex()

    @Published private(set) var sessionIds: Set<String> = []
    private var subscription: AnyCancellable?

    private init() {
        subscription = UserAskCenter.shared.$asks.sink { [weak self] asks in
            let now = Date()
            let ids = Set(asks.values.lazy
                .filter { $0.state == .pending && !$0.consumed && !$0.isExpired(at: now) }
                .map(\.sessionId))
            guard let self, ids != self.sessionIds else { return }
            self.sessionIds = ids
        }
    }

    /// The card's glyph (UserAskCardView header), shared by row and group.
    static let glyph = "questionmark.bubble.fill"
}

// Isolate ask changes from ContentView's list memo and SessionRow equality.
private struct WaitingAskBadge: View {
    let members: [String]
    @ObservedObject private var index = UserAskPendingIndex.shared
    var body: some View {
        if !index.sessionIds.isEmpty, members.contains(where: { index.sessionIds.contains($0) }) {
            Image(systemName: UserAskPendingIndex.glyph)
                .font(.system(size: 14, weight: .semibold)).foregroundStyle(.blue)
                .background(Circle().fill(Color(UIColor.systemBackground)))
                .accessibilityLabel(Text("正在等你回答"))
                .allowsHitTesting(false)
        }
    }
}

// Do not expose a prompt, title, answers, or approval action outside the chat.
// Navigation uses the normal destination (including its lock). Dismissal hides
// only this banner, never the card or badge; a new request gets its own id.
private struct WaitingAskBanner: View {
    let visible: String?
    let open: (String) -> Void
    @ObservedObject private var center = UserAskCenter.shared
    @State private var hidden = Set<String>()

    private var waiting: [PendingAsk] {
        let now = Date()
        return center.asks.values.filter {
            $0.state == .pending && !$0.consumed && !$0.isExpired(at: now) &&
            !$0.sessionId.isEmpty && $0.sessionId != visible && !hidden.contains($0.requestId)
        }.sorted {
            $0.createdAt == $1.createdAt ? $0.requestId < $1.requestId : $0.createdAt < $1.createdAt
        }
    }

    var body: some View {
        let queue = waiting
        if let ask = queue.first {
            HStack(spacing: 8) {
                Button {
                    guard let live = center.asks[ask.requestId], live.sessionId == ask.sessionId,
                          live.sessionId != visible, !live.consumed, live.state == .pending,
                          !live.isExpired(at: Date()) else { return }
                    open(live.sessionId)
                } label: {
                    HStack {
                        Image(systemName: UserAskPendingIndex.glyph).foregroundStyle(.blue)
                        Text("有会话正在等你回答").font(.subheadline.weight(.semibold))
                        if queue.count > 1 { Text("+\(queue.count - 1)").font(.caption) }
                        Spacer(minLength: 2)
                        Image(systemName: "chevron.right").font(.caption)
                    }.contentShape(Rectangle())
                }
                Button { hidden.insert(ask.requestId) } label: {
                    Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary).frame(width: 36, height: 40)
                }.accessibilityLabel(Text("隐藏提醒"))
            }
            .buttonStyle(.plain).padding(.leading, 14).padding(.trailing, 4)
            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 15))
            .padding(.horizontal, 12).padding(.top, 5)
        }
    }
}

@MainActor
private final class SidebarDragTickets: ObservableObject {
    static let typeIdentifier = "com.openminis.sidebar.session-move"
    private static let lifetime = 30

    private struct Ticket {
        let token: Data
        let expiresAt: UInt64
        let session: String
        let sourceFolder: String?
    }

    private var active: Ticket?
    var hasActiveTicket: Bool { active != nil }

    func issue(session: String, sourceFolder: String?) -> NSItemProvider {
        let token = withUnsafeBytes(of: UUID().uuid) { Data($0) }
        let now = clock_gettime_nsec_np(CLOCK_MONOTONIC)
        active = Ticket(token: token,
                        expiresAt: now + UInt64(Self.lifetime) * 1_000_000_000,
                        session: session, sourceFolder: sourceFolder)

        DispatchQueue.main.asyncAfter(deadline: .now() + .seconds(Self.lifetime)) { [weak self] in
            guard self?.active?.token == token else { return }
            self?.invalidate()
        }

        let provider = NSItemProvider()
        provider.registerDataRepresentation(forTypeIdentifier: Self.typeIdentifier,
                                            visibility: .ownProcess) { @Sendable completion in
            completion(token, nil)
            return nil
        }
        return provider
    }

    func consume(_ data: Data) -> (session: String, sourceFolder: String?)? {
        guard data.count == 16, let ticket = active else { return nil }
        guard clock_gettime_nsec_np(CLOCK_MONOTONIC) < ticket.expiresAt else {
            invalidate()
            return nil
        }
        guard data == ticket.token else { return nil }
        invalidate()
        return (ticket.session, ticket.sourceFolder)
    }

    func invalidate() {
        active = nil
    }
}

// A folder drop uses an app-private attachment cache, never the shared
// extension buffer. It cannot retarget or consume a pending external share.
private enum SidebarDroppedFiles {
    static let types = [UTType.fileURL, .image, .movie, .pdf, .data].map(\.identifier)

    static func accepts(_ provider: NSItemProvider) -> Bool {
        let identifiers = provider.registeredTypeIdentifiers
        guard !identifiers.contains("com.openminis.sidebar.session-move") else { return false }
        return provider.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier)
            || preferredType(provider) != nil
    }

    // A drag can advertise a plain text preview before its actual image or PDF.
    // Pick the file representation, never whichever identifier happened to come first.
    private static func preferredType(_ provider: NSItemProvider) -> String? {
        let ids = provider.registeredTypeIdentifiers
        var media: String?
        var document: String?
        var text: String?
        var data: String?
        for id in ids {
            guard let t = UTType(id), t.conforms(to: .data),
                  !t.conforms(to: .url), !t.conforms(to: .directory) else { continue }
            if t == .data {
                data = id
            } else if t == .image || t == .movie {
                media = media ?? id
            } else if t.conforms(to: .image) || t.conforms(to: .movie) || t.conforms(to: .pdf) {
                return id
            } else if t != .text && !t.conforms(to: .plainText) {
                document = document ?? id
            } else {
                text = text ?? id
            }
        }
        if let id = media ?? document { return id }
        if provider.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier) { return nil }
        if let text {
            let ext = ((provider.suggestedName ?? "") as NSString).pathExtension
            return ext.isEmpty ? nil : text
        }
        return data
    }

    // Copy before the provider's callback returns: its temporary URL may be
    // invalidated immediately afterwards. Never remove or rename the source.
    private static func copy(_ url: URL, suggested: String?, needsScope: Bool) -> InputAttachment? {
        guard url.isFileURL else { return nil }
        let scope = url.startAccessingSecurityScopedResource()
        defer { if scope { url.stopAccessingSecurityScopedResource() } }
        guard !needsScope || scope,
              let attrs = try? url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey]),
              attrs.isRegularFile == true, attrs.isSymbolicLink != true else { return nil }
        var name = AttachmentIO.sanitizedName(suggested ?? url.lastPathComponent)
        if (name as NSString).pathExtension.isEmpty, !url.pathExtension.isEmpty {
            name += "." + url.pathExtension
        }
        do {
            let dir = try AttachmentIO.cacheDirectory()
            let stored = try AttachmentBatchProcessor.copyUnique(url, name: UUID().uuidString + "_" + name, into: dir)
            let cached = dir.appendingPathComponent(stored)
            let reader = try? FileHandle(forReadingFrom: cached)
            let header = try? reader?.read(upToCount: 16)
            try? reader?.close()
            return InputAttachment(fileName: name, cacheURL: cached, kind: AttachmentIO.kind(name: name, header: header))
        } catch { return nil }
    }

    enum Result { case file(InputAttachment), failed }

    private static func finish(_ item: InputAttachment?, gate: ShareCompletion<Result>) {
        if let item {
            if !gate.finish(.file(item)) { try? FileManager.default.removeItem(at: item.cacheURL) }
        } else { gate.finish(.failed) }
    }

    /// Start the provider load before the SwiftUI drop closure returns. The
    /// provider owns any temporary file only during its completion callback.
    static func startRead(_ provider: NSItemProvider) -> ShareCompletion<Result> {
        let gate = ShareCompletion<Result>()
        let suggested = provider.suggestedName
        let type = preferredType(provider)
        // Leave time for partial success before the inbox's 60 s deadline.
        gate.armTimeout(after: 55, returning: .failed)
        if let type, type != UTType.image.identifier || !provider.canLoadObject(ofClass: UIImage.self) {
            let progress = provider.loadFileRepresentation(forTypeIdentifier: type) { url, _ in
                guard gate.claimCallback() else { return }
                finish(url.flatMap { copy($0, suggested: suggested, needsScope: false) }, gate: gate)
            }
            gate.setCancellation { progress.cancel() }
        } else if type == nil, provider.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier) {
            provider.loadItem(forTypeIdentifier: UTType.fileURL.identifier, options: nil) { item, _ in
                guard gate.claimCallback() else { return }
                let url = (item as? URL) ?? (item as? Data).flatMap { URL(dataRepresentation: $0, relativeTo: nil) }
                finish(url.flatMap { copy($0, suggested: suggested, needsScope: true) }, gate: gate)
            }
        } else if provider.canLoadObject(ofClass: UIImage.self) {
            // Generic image-only providers need a UIImage request in the
            // original drop too. Never request a second copy after the drop.
            let progress = provider.loadObject(ofClass: UIImage.self) { object, _ in
                guard gate.claimCallback() else { return }
                guard let image = object as? UIImage else { gate.finish(.failed); return }
                DispatchQueue.global(qos: .userInitiated).async {
                    guard !gate.isFinished, let data = image.jpegData(compressionQuality: 0.85),
                          let dir = try? AttachmentIO.cacheDirectory() else { gate.finish(.failed); return }
                    let name = "image-\(UUID().uuidString).jpg"
                    let url = dir.appendingPathComponent(name)
                    do {
                        try data.write(to: url, options: .atomic)
                        finish(InputAttachment(fileName: name, cacheURL: url, kind: .image), gate: gate)
                    } catch { gate.finish(.failed) }
                }
            }
            gate.setCancellation { progress.cancel() }
        } else {
            gate.finish(.failed)
        }
        return gate
    }

    /// Cancellation closes every pending read. Drain *all* completed ones,
    /// even after cancellation, so a later slot cannot orphan its cache file.
    static func collect(_ reads: [ShareCompletion<Result>]) async -> [InputAttachment] {
        await withTaskCancellationHandler(operation: {
            var files: [InputAttachment] = []
            for gate in reads {
                if case .file(let item) = await gate.wait() { files.append(item) }
            }
            return files
        }, onCancel: {
            for gate in reads { gate.finish(.failed, cancelling: true) }
        })
    }
}


/// One instance per sidebar. The existing share buffer and edit/transfer
/// draft are independent; a file drop never reads or redirects either one.
@MainActor final class SidebarFileInbox: ObservableObject {
    struct Delivery {
        let draft: String
        let folder: String
        let files: [InputAttachment]
        let failed: Int
    }
    private var pending: Delivery?
    private var generation = UUID()
    private var loading: Task<Void, Never>?
    private var target: String?

    static func discard(_ files: [InputAttachment]) {
        let urls = files.map(\.cacheURL)
        DispatchQueue.global(qos: .utility).async {
            for url in urls { try? FileManager.default.removeItem(at: url) }
        }
    }

    func invalidate() {
        generation = UUID()
        loading?.cancel()
        loading = nil
        target = nil
        if let pending { Self.discard(pending.files) }
        pending = nil
    }

    func navigationChanged(to destination: String?) {
        if let pending, pending.draft == destination { return }
        invalidate()
    }

    func updateAvailable(_ ids: Set<String>) {
        if let target, !ids.contains(target) { invalidate() }
    }

    func take(draft: String, folder: String) -> Delivery? {
        guard let delivery = pending, delivery.draft == draft, delivery.folder == folder,
              AppLifecycle.isActive, !SessionLockStore.shared.appIsLocked,
              !SessionLockStore.shared.showPrivacyScreen else { return nil }
        pending = nil
        target = nil
        return delivery
    }

    func begin(_ providers: [NSItemProvider], folder: String, draft: String,
               eligible: @escaping @MainActor () -> Bool,
               open: @escaping @MainActor () -> Void) {
        invalidate()
        let ticket = generation
        target = folder
        // A list of slow providers must not navigate minutes after the drop.
        let deadline = DispatchTime.now() + 60
        DispatchQueue.main.asyncAfter(deadline: deadline) { [weak self] in
            guard let self, self.generation == ticket, self.loading != nil else { return }
            self.invalidate()
            if AppLifecycle.isActive, !SessionLockStore.shared.appIsLocked,
               !SessionLockStore.shared.showPrivacyScreen {
                ShareFeedbackToast.show(AppLocalized("Couldn't create the file."))
            }
        }
        let reads = providers.map { SidebarDroppedFiles.startRead($0) }
        loading = Task { @MainActor [weak self] in
            var batch = await SidebarDroppedFiles.collect(reads)
            defer {
                if !batch.isEmpty { Self.discard(batch) }
                if self?.generation == ticket {
                    self?.loading = nil
                    if self?.pending == nil { self?.target = nil }
                }
            }
            guard let self, self.generation == ticket, !Task.isCancelled, eligible() else { return }
            guard !batch.isEmpty else {
                ShareFeedbackToast.show(AppLocalized("Couldn't create the file."))
                return
            }
            let groups = await ChatStore.shared.listFolders()
            guard self.generation == ticket, !Task.isCancelled, eligible(),
                  DispatchTime.now() < deadline,
                  groups.contains(where: { $0.id == folder }) else { return }
            self.pending = Delivery(draft: draft, folder: folder, files: batch,
                                    failed: reads.count - batch.count)
            batch = [] // ownership transferred, so defer cannot remove the files
            self.loading = nil
            DispatchQueue.main.asyncAfter(deadline: .now() + 60) { [weak self] in
                guard let self, self.generation == ticket, self.pending?.draft == draft else { return }
                self.invalidate()
            }
            open()
        }
    }
}
