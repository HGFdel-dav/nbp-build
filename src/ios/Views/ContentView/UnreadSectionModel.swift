import Combine
import Foundation
import SwiftUI
import UIKit

struct UnreadSnapshot: Equatable {
    var unread: [String: Date] = [:]
    var readAt: [String: Date] = [:]
    var activeAt: [String: Date] = [:]
    var running: Set<String> = []
    var aboveFold: Int = 0
    var aboveFoldAllows: Bool { UnreadPartition.aboveFoldAllows(aboveFold) }
}

enum UnreadBatchAnimation: Equatable { case none, fade, spring }

/// Compact local state for the official Recent/Unread sidebar rules. The
/// partitioning itself remains in the official UnreadPartition implementation;
/// this object only persists the section controls.
@MainActor
final class UnreadSectionModel: ObservableObject {
    static let shared = UnreadSectionModel()
    static let enabledKey = "unreadSectionEnabled"
    static let maxVisibleKey = "unreadSectionMaxVisible"
    static let collapsedKey = "unreadSectionCollapsed"
    static let sizeChoices = [3, 5, 10]

    @Published var isEnabled: Bool {
        didSet { if isEnabled != oldValue { UserDefaults.standard.set(isEnabled, forKey: Self.enabledKey) } }
    }
    @Published var maxVisible: Int {
        didSet { if maxVisible != oldValue { UserDefaults.standard.set(maxVisible, forKey: Self.maxVisibleKey) } }
    }
    @Published var isCollapsed: Bool {
        didSet { if isCollapsed != oldValue { UserDefaults.standard.set(isCollapsed, forKey: Self.collapsedKey) } }
    }
    @Published var showAll = false
    @Published private(set) var snapshot: UnreadSnapshot
    @Published private(set) var animationMode: UnreadBatchAnimation = .none
    private(set) var listSuppressed = false

    private let badgeStore = SessionBadgeStore.shared
    private var badgeSink: AnyCancellable?
    private var pendingApply: DispatchWorkItem?
    private var firstPendingAt: Date?
    private var scrollDeferredSince: Date?
    private var animatingUntil = Date.distantPast
    private var lifecycleObservers: [NSObjectProtocol] = []
    private var wentBackground = false
    private var pendingFlashIds: [String] = []
    private(set) var reportedPinned = 0
    private(set) var reportedGroups = 0
    weak var listScrollView: UIScrollView?
    static let debounce: TimeInterval = 0.2
    static let maxWait: TimeInterval = 0.5
    static let maxScrollDeferral: TimeInterval = 1.5
    static let animationTime: TimeInterval = 0.4

    private init() {
        let defaults = UserDefaults.standard
        isEnabled = defaults.object(forKey: Self.enabledKey) as? Bool ?? true
        let savedSize = defaults.integer(forKey: Self.maxVisibleKey)
        maxVisible = Self.sizeChoices.contains(savedSize) ? savedSize : 5
        isCollapsed = defaults.bool(forKey: Self.collapsedKey)
        reportedGroups = defaults.integer(forKey: Self.aboveFoldKey)
        snapshot = Self.makeSnapshot(SessionBadgeStore.shared, aboveFold: reportedGroups)
        badgeSink = badgeStore.objectWillChange.sink { [weak self] _ in
            DispatchQueue.main.async {
                MainActor.assumeIsolated { self?.scheduleApply() }
            }
        }
        let center = NotificationCenter.default
        lifecycleObservers.append(center.addObserver(
            forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: .main
        ) { [weak self] _ in MainActor.assumeIsolated { self?.wentBackground = true } })
        lifecycleObservers.append(center.addObserver(
            forName: UIApplication.didBecomeActiveNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.wentBackground else { return }
                self.wentBackground = false
                self.badgeStore.sweepRecent()
                self.scheduleApply()
            }
        })
    }

    static let aboveFoldKey = "unreadSectionAboveFold"

    private static func makeSnapshot(_ store: SessionBadgeStore, aboveFold: Int) -> UnreadSnapshot {
        UnreadSnapshot(unread: store.unreadTimestamps, readAt: store.readTimestamps,
                       activeAt: store.activeTimestamps, running: store.runningIds,
                       aboveFold: aboveFold)
    }

    private func scheduleApply() {
        let now = Date()
        if firstPendingAt == nil { firstPendingAt = now }
        let first = firstPendingAt ?? now
        let delay = min(Self.debounce, max(0, Self.maxWait - now.timeIntervalSince(first)))
        schedule(at: max(now.addingTimeInterval(delay), animatingUntil))
    }

    private func schedule(at date: Date) {
        pendingApply?.cancel()
        let work = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated { self?.applyNow() }
        }
        pendingApply = work
        DispatchQueue.main.asyncAfter(deadline: .now() + max(0, date.timeIntervalSinceNow), execute: work)
    }

    private var isUserScrolling: Bool {
        guard let listScrollView else { return false }
        return listScrollView.isTracking || listScrollView.isDragging || listScrollView.isDecelerating
    }

    private var isListOnScreen: Bool {
        guard let listScrollView else { return true }
        return listScrollView.window != nil && UIApplication.shared.applicationState != .background
    }

    func reportAboveFold(pinned: Int, groups: Int) {
        guard pinned != reportedPinned || groups != reportedGroups else { return }
        reportedPinned = pinned
        reportedGroups = groups
        UserDefaults.standard.set(pinned + groups, forKey: Self.aboveFoldKey)
        scheduleApply()
    }

    private func applyNow() {
        pendingApply = nil
        if !UnreadPartition.aboveFoldAllows(reportedPinned + reportedGroups), !badgeStore.readTimestamps.isEmpty {
            badgeStore.releaseRead(Set(badgeStore.readTimestamps.keys), reason: "above-fold")
        }
        let target = Self.makeSnapshot(badgeStore, aboveFold: reportedPinned + reportedGroups)
        guard target != snapshot else {
            firstPendingAt = nil
            scrollDeferredSince = nil
            return
        }
        let onScreen = isListOnScreen
        if onScreen && isUserScrolling {
            let since = scrollDeferredSince ?? Date()
            scrollDeferredSince = since
            if Date().timeIntervalSince(since) < Self.maxScrollDeferral {
                schedule(at: Date().addingTimeInterval(0.1))
                return
            }
        }
        firstPendingAt = nil
        scrollDeferredSince = nil
        let before = snapshot
        let (ops, arrivals) = Self.ops(from: before, to: target)
        let structural = UnreadListDiff.structuralCount(ops)
        let reduceMotion = UIAccessibility.isReduceMotionEnabled
        if !onScreen {
            animationMode = .none
        } else if reduceMotion || structural > 12 {
            animationMode = .fade
        } else if #available(iOS 17.0, *) {
            animationMode = .spring
        } else {
            animationMode = .none
        }
        let animation = Self.animation(onScreen: onScreen, reduceMotion: reduceMotion,
                                       structuralChanges: structural)
        var transaction = Transaction(animation: animation)
        transaction.disablesAnimations = animation == nil
        withTransaction(transaction) { snapshot = target }
        animatingUntil = Date().addingTimeInterval(animation == nil ? 0 : Self.animationTime)
        guard !listSuppressed, isEnabled, target.aboveFoldAllows,
              !arrivals.isEmpty, !reduceMotion else { return }
        if onScreen {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) {
                UnreadFlashStore.shared.flash(arrivals)
            }
        } else {
            pendingFlashIds = Array((arrivals + pendingFlashIds).prefix(5))
        }
    }

    func listDidAppear() {
        scheduleApply()
        guard !pendingFlashIds.isEmpty else { return }
        let ids = pendingFlashIds
        pendingFlashIds = []
        guard !listSuppressed, isEnabled, snapshot.aboveFoldAllows,
              !UIAccessibility.isReduceMotionEnabled else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) {
            UnreadFlashStore.shared.flash(ids)
        }
    }

    static func animation(onScreen: Bool, reduceMotion: Bool, structuralChanges: Int) -> Animation? {
        guard onScreen else { return nil }
        if reduceMotion || structuralChanges > 12 { return .easeInOut(duration: 0.15) }
        guard #available(iOS 17.0, *) else { return nil }
        return .spring(response: 0.35, dampingFraction: 0.85)
    }

    static func ops(from a: UnreadSnapshot, to b: UnreadSnapshot) -> (ops: [UnreadListDiff.Op], arrivals: [String]) {
        let involved = Set(a.unread.keys).union(b.unread.keys).union(a.readAt.keys).union(b.readAt.keys)
            .union(a.activeAt.keys).union(b.activeAt.keys).union(a.running).union(b.running)
        func newestFirst(_ values: [String: Date]) -> [String] {
            values.keys.sorted {
                let lhs = values[$0] ?? .distantPast, rhs = values[$1] ?? .distantPast
                return lhs != rhs ? lhs > rhs : $0 < $1
            }
        }
        func model(_ value: UnreadSnapshot) -> [UnreadListDiff.Section] {
            var read = value.readAt.filter { value.unread[$0.key] == nil }
            for id in Set(value.activeAt.keys).union(value.running) where value.unread[id] == nil {
                read[id] = value.activeAt[id] ?? .distantPast
            }
            let rows = !value.aboveFoldAllows ? [] :
                newestFirst(value.unread).map { UnreadListDiff.Row(id: UnreadPartition.rowId(for: $0), isUnread: true) }
                + newestFirst(read).map { UnreadListDiff.Row(id: UnreadPartition.rowId(for: $0), isUnread: false) }
            return [
                UnreadListDiff.Section(id: "unread", headerVisible: !rows.isEmpty, rows: rows,
                                       unreadCount: value.unread.count),
                UnreadListDiff.Section(id: "elsewhere", rows: involved.sorted().map {
                    UnreadListDiff.Row(id: $0, isUnread: value.unread[$0] != nil)
                })
            ]
        }
        let before = model(a), after = model(b)
        let operations = (try? UnreadListDiff.diff(before: before, after: after)) ?? []
        let arrivals = UnreadListDiff.arrivals(operations, before: before, after: after)
            .map(UnreadPartition.sessionId(ofRow:)).filter { a.unread[$0] == nil }
        return (operations, arrivals)
    }

    func setListSuppressed(_ suppressed: Bool) {
        listSuppressed = suppressed
    }

    func toggleCollapsed() { isCollapsed.toggle() }
    func expandAll() { showAll = true }
    func resetExpansion() { showAll = false }

    func markAllRead(viewingIds: @escaping () -> Set<String>) {
        let store = SessionBadgeStore.shared
        let snapshot = store.markAllUnreadRead(excluding: viewingIds())
        guard !snapshot.isEmpty else { return }
        UnreadUndoToast.show(
            message: AppLocalized("Marked \(snapshot.count) chats as read"),
            undoTitle: AppLocalized("Undo")
        ) { [weak store] in
            Task { @MainActor in
                var alive: Set<String> = []
                for id in snapshot.keys {
                    if await ChatStore.shared.sessionExists(id: id) { alive.insert(id) }
                }
                store?.restoreUnread(snapshot, excluding: viewingIds(), exists: alive.contains)
            }
        }
    }
}

@MainActor
final class UnreadFlashStore: ObservableObject {
    static let shared = UnreadFlashStore()
    @Published private(set) var tokens: [String: Int] = [:]
    private var next = 0

    func flash(_ ids: [String]) {
        guard !ids.isEmpty else { return }
        var minted: [String: Int] = [:]
        for id in ids.prefix(5) {
            next += 1
            tokens[id] = next
            minted[id] = next
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [weak self] in
            MainActor.assumeIsolated {
                guard let self else { return }
                for (id, token) in minted where self.tokens[id] == token {
                    self.tokens.removeValue(forKey: id)
                }
            }
        }
    }
}

struct UnreadFlashBackground: View {
    let sessionId: String
    @ObservedObject private var flashes = UnreadFlashStore.shared
    @State private var opacity = 0.0
    @State private var seenToken: Int?

    var body: some View {
        RoundedRectangle(cornerRadius: 10, style: .continuous)
            .fill(Color.accentColor.opacity(opacity))
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .allowsHitTesting(false)
            .onAppear { play(flashes.tokens[sessionId]) }
            .onChange(of: flashes.tokens[sessionId]) { play($0) }
    }

    private func play(_ token: Int?) {
        guard let token, token != seenToken else { return }
        seenToken = token
        opacity = 0.12
        withAnimation(.easeOut(duration: 0.6)) { opacity = 0 }
    }
}

/// Finds the List's UIKit scroll view so section snapshots can wait until
/// scrolling settles and skip arrival flashes while the list is covered.
struct UnreadListProbe: UIViewRepresentable {
    func makeUIView(context: Context) -> ProbeView { ProbeView() }
    func updateUIView(_ uiView: ProbeView, context: Context) {}

    final class ProbeView: UIView {
        override func didMoveToWindow() {
            super.didMoveToWindow()
            guard window != nil else { return }
            DispatchQueue.main.async { [weak self] in
                MainActor.assumeIsolated {
                    guard let self, let scrollView = self.findScrollView() else { return }
                    let model = UnreadSectionModel.shared
                    model.listScrollView = scrollView
                    model.listDidAppear()
                }
            }
        }

        private func findScrollView() -> UIScrollView? {
            var ancestor = superview
            for _ in 0..<6 {
                guard let view = ancestor else { return nil }
                if let scroll = Self.find(in: view, depth: 4) { return scroll }
                ancestor = view.superview
            }
            return nil
        }

        private static func find(in view: UIView, depth: Int) -> UIScrollView? {
            if let collection = view as? UICollectionView { return collection }
            if let table = view as? UITableView { return table }
            guard depth > 0 else { return nil }
            for subview in view.subviews {
                if let scroll = find(in: subview, depth: depth - 1) { return scroll }
            }
            return nil
        }
    }
}

/// Official window-level five-second Undo for Mark All as Read.
@MainActor
enum UnreadUndoToast {
    private static weak var current: UIView?
    private static var action: (() -> Void)?
    private static var backgroundObserver: NSObjectProtocol?

    static func show(message: String, undoTitle: String, onUndo: @escaping () -> Void) {
        dismiss(animated: false)
        guard let window = UIApplication.shared.connectedScenes
            .compactMap({ $0 as? UIWindowScene })
            .flatMap(\.windows)
            .first(where: \.isKeyWindow) else { return }
        action = onUndo
        let label = UILabel()
        label.text = message
        label.font = .preferredFont(forTextStyle: .subheadline)
        label.adjustsFontForContentSizeCategory = true
        label.textColor = .white
        label.numberOfLines = 0
        let button = UIButton(type: .system)
        button.setTitle(undoTitle, for: .normal)
        button.titleLabel?.font = .preferredFont(forTextStyle: .subheadline).withBoldTrait()
        button.setTitleColor(.systemYellow, for: .normal)
        button.addAction(UIAction { _ in
            MainActor.assumeIsolated {
                let run = action
                dismiss(animated: true)
                run?()
            }
        }, for: .touchUpInside)
        let stack = UIStackView(arrangedSubviews: [label, button])
        stack.axis = .horizontal
        stack.spacing = 16
        stack.alignment = .center
        stack.translatesAutoresizingMaskIntoConstraints = false
        let capsule = UIView()
        capsule.backgroundColor = UIColor.black.withAlphaComponent(0.85)
        capsule.layer.cornerRadius = 18
        capsule.layer.cornerCurve = .continuous
        capsule.translatesAutoresizingMaskIntoConstraints = false
        capsule.alpha = 0
        capsule.accessibilityViewIsModal = false
        capsule.addSubview(stack)
        window.addSubview(capsule)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: capsule.leadingAnchor, constant: 16),
            stack.trailingAnchor.constraint(equalTo: capsule.trailingAnchor, constant: -12),
            stack.topAnchor.constraint(equalTo: capsule.topAnchor, constant: 8),
            stack.bottomAnchor.constraint(equalTo: capsule.bottomAnchor, constant: -8),
            capsule.centerXAnchor.constraint(equalTo: window.centerXAnchor),
            capsule.bottomAnchor.constraint(equalTo: window.safeAreaLayoutGuide.bottomAnchor, constant: -48),
            capsule.leadingAnchor.constraint(greaterThanOrEqualTo: window.leadingAnchor, constant: 24),
            capsule.trailingAnchor.constraint(lessThanOrEqualTo: window.trailingAnchor, constant: -24),
        ])
        current = capsule
        UIView.animate(withDuration: 0.2) { capsule.alpha = 1 }
        UIAccessibility.post(notification: .announcement, argument: message)
        DispatchQueue.main.asyncAfter(deadline: .now() + 5) { [weak capsule] in
            MainActor.assumeIsolated {
                guard let capsule, current === capsule else { return }
                dismiss(animated: true)
            }
        }
        backgroundObserver = NotificationCenter.default.addObserver(
            forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: .main
        ) { [weak capsule] _ in
            MainActor.assumeIsolated {
                guard let capsule, current === capsule else { return }
                dismiss(animated: false)
            }
        }
    }

    static func dismiss(animated: Bool) {
        action = nil
        if let observer = backgroundObserver {
            NotificationCenter.default.removeObserver(observer)
            backgroundObserver = nil
        }
        guard let view = current else { return }
        current = nil
        if animated {
            UIView.animate(withDuration: 0.2, animations: { view.alpha = 0 }) { _ in view.removeFromSuperview() }
        } else {
            view.removeFromSuperview()
        }
    }
}

private extension UIFont {
    func withBoldTrait() -> UIFont {
        guard let descriptor = fontDescriptor.withSymbolicTraits(.traitBold) else { return self }
        return UIFont(descriptor: descriptor, size: 0)
    }
}

struct UnreadSectionAnimation: ViewModifier {
    let section: UnreadPartition.Section?
    @ObservedObject private var model = UnreadSectionModel.shared
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func body(content: Content) -> some View {
        let mode: UnreadBatchAnimation = reduceMotion ? .fade : model.animationMode
        switch mode {
        case .none:
            content.transaction { transaction in
                transaction.animation = nil
                transaction.disablesAnimations = true
            }
        case .fade:
            content.animation(.easeInOut(duration: 0.15), value: section)
        case .spring:
            content.animation(.spring(response: 0.35, dampingFraction: 0.85), value: section)
        }
    }
}
