import SwiftUI

/// A per-window link, not a process-wide query or a persisted search index.
@MainActor final class ChatSearchLink: ObservableObject {
    var displayed: (() -> Set<MessageListItem>)?
    var seed: String = ""
    var sessionId: String?
    @Published var revision = 0
    @Published var selectedText: String?
    static func allowed(_ sid: String?) -> Bool {
        let locks = SessionLockStore.shared
        guard let sid, !locks.appIsLocked, !locks.showPrivacyScreen else { return false }
        return !locks.isVisuallyLocked(sid)
    }
}

/// Inline and full results share one occurrence matcher and the same read boundary.
struct ChatSearchView: View {
    let sessionId: String?
    let onSelect: (MessageSearchJump) -> Void
    @EnvironmentObject private var link: ChatSearchLink
    @ObservedObject private var locks = SessionLockStore.shared
    @FocusState private var fieldFocused: Bool
    var inline: Bool = false
    var close: (() -> Void)? = nil
    var showList: (() -> Void)? = nil
    var clearMark: (() -> Void)? = nil
    private var allowed: Bool {
        !locks.appIsLocked && !locks.showPrivacyScreen && ChatSearchLink.allowed(sessionId)
    }

    init(sessionId: String?, inline: Bool = false, close: (() -> Void)? = nil,
         showList: (() -> Void)? = nil, clearMark: (() -> Void)? = nil,
         onSelect: @escaping (MessageSearchJump) -> Void) {
        self.sessionId = sessionId
        self.inline = inline
        self.close = close
        self.showList = showList
        self.clearMark = clearMark
        self.onSelect = onSelect
    }

    @State private var query = ""
    @State private var hits: [Hit] = []
    @State private var searched = false
    @State private var searchTask: Task<Void, Never>?
    @State private var generation = UUID()
    @State private var isActive = false
    @State private var isSearching = false
    @State private var currentIndex: Int?
    @State private var truncated = false
    @Environment(\.dismiss) private var dismiss

    struct Snapshot {
        let key: ChatSearchUnitKey
        let text: String
        let markdown: Bool
        let role: String
        let createdAt: Date
        let jumpId: UUID?
    }

    struct Hit: Identifiable {
        let id: ChatSearchMatch
        let messageId: UUID?
        let role: String
        let createdAt: Date
        let snippet: String
        let fraction: CGFloat
    }

    var body: some View {
        Group {
            if !allowed { Color.clear.frame(height: 0) }
            else if inline {
                VStack(spacing: 0) {
                    HStack(spacing: 4) {
                        searchField
                        Button { showList?() } label: { Image(systemName: "list.bullet") }
                            .accessibilityLabel(AppLocalized("Results"))
                        Button(AppLocalized("Done")) { invalidateSearch(); close?() }.padding(.horizontal, 10)
                    }
                    if !hits.isEmpty { navigationBar }
                    else if isSearching { ProgressView() }
                    else if searched { Text("0/0").font(.caption).padding(.bottom, 6) }
                }.background(Color(UIColor.systemBackground))
            } else { sheetContent }
        }
        .onAppear {
            isActive = true
            if allowed { query = link.seed; fieldFocused = true; runSearch() }
        }
        .onChange(of: allowed) { ok in
            if !ok { invalidateSearch(); query = ""; link.seed = ""; if inline { close?() } else { dismiss() } }
        }
        .onChange(of: link.selectedText) { value in
            if inline, let value, allowed { query = value }
        }
        .onChange(of: link.revision) { _ in if isActive && allowed { runSearch(keepingPosition: true) } }
        .onDisappear {
            isActive = false
            invalidateSearch()
        }
        .onChange(of: sessionId) { _ in
            invalidateSearch()
            query = ""
            link.seed = ""
        }
    }

    private var sheetContent: some View {
        NavigationView {
            VStack(spacing: 0) {
                searchField
                if !hits.isEmpty { navigationBar }
                if hits.isEmpty { emptyState } else { resultList }
            }
            .navigationTitle(AppLocalized("Search Messages"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button(AppLocalized("Done")) {
                        isActive = false
                        invalidateSearch()
                        dismiss()
                    }
                }
            }
        }
        .navigationViewStyle(.stack)
    }

    // MARK: - Field

    private var searchField: some View {
        HStack(spacing: 8) {
            Image(systemName: "magnifyingglass")
                .foregroundColor(.secondary)
            TextField(AppLocalized("Search current chat…"), text: $query)
                .disableAutocorrection(true)
                .submitLabel(.search)
                .onSubmit { runSearch() }
                .focused($fieldFocused)
                .onChange(of: query) { value in
                    guard isActive, allowed else { return }
                    link.seed = value
                    runSearch()
                }
            if !query.isEmpty {
                Button {
                    invalidateSearch()
                    query = ""
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .foregroundColor(.secondary)
                }
            }
        }
        .padding(10)
        .background(Color(.tertiarySystemFill))
        .cornerRadius(10)
        .padding(.horizontal)
        .padding(.vertical, 10)
    }

    // MARK: - Search

    private func invalidateSearch() {
        generation = UUID()
        searchTask?.cancel()
        searchTask = nil
        hits = []
        currentIndex = nil
        truncated = false
        searched = false
        isSearching = false
    }

    private func runSearch(keepingPosition: Bool = false) {
        let previous = keepingPosition ? currentHitId : nil
        invalidateSearch()
        if !keepingPosition { clearMark?() }
        guard isActive, allowed, sessionId == link.sessionId,
              let request = ChatSearchRequest(generation: generation, sessionId: sessionId, query: query) else { return }
        searched = true
        isSearching = true
        searchTask = Task { @MainActor in
            // Debounce typing; cancellation never clears a newer run's state.
            do { try await Task.sleep(nanoseconds: 200_000_000) } catch { return }
            guard request.accepts(generation: generation, sessionId: sessionId, query: query,
                                  isActive: isActive, isCancelled: Task.isCancelled) else { return }
            let pending: [Snapshot]
            if let vm = ViewModelCache.shared.get(for: request.sessionId), vm.sessionId == request.sessionId {
                // MainActor: copy observable models before background matching.
                let displayed = link.displayed?() ?? []
                pending = Self.snapshot(messages: vm.messages, canJump: true, displayed: displayed)
            } else {
                let rows = await ChatStore.shared.loadMessages(sessionId: request.sessionId)
                guard request.accepts(generation: generation, sessionId: sessionId, query: query,
                                      isActive: isActive, isCancelled: Task.isCancelled) else { return }
                let resolver = await ChatStore.shared.mediaFileURLResolver()
                guard request.accepts(generation: generation, sessionId: sessionId, query: query,
                                      isActive: isActive, isCancelled: Task.isCancelled) else { return }
                // No raw DB UUID may be sent to V3: its identities are UI UUIDs.
                let messages = rows.filter {
                    $0.sessionId == request.sessionId && !$0.isInternalBridge && !$0.isToolResultOnly
                }.map { $0.toChatMessage(mediaResolver: resolver, showThinking: false) }
                pending = Self.snapshot(messages: messages, canJump: false)
            }
            guard request.accepts(generation: generation, sessionId: sessionId, query: query,
                                  isActive: isActive, isCancelled: Task.isCancelled) else { return }
            let worker = Task.detached(priority: .userInitiated) { () -> (ChatSearchResult, [ChatSearchUnit])? in
                var units: [ChatSearchUnit] = []
                for item in pending {
                    guard !Task.isCancelled else { return nil }
                    let text = item.markdown
                        ? ChatSearchMarkdownText.text(blocks: MarkdownContent(item.text).blocks)
                        : item.text
                    units.append(ChatSearchUnit(key: item.key, text: text))
                }
                guard let result = ChatSearchEngine.search(units: units, query: request.query,
                                                           isCancelled: { Task.isCancelled }) else { return nil }
                return (result, units)
            }
            let output = await withTaskCancellationHandler(operation: {
                await worker.value
            }, onCancel: {
                worker.cancel()
            })
            guard let (result, units) = output,
                  request.accepts(generation: generation, sessionId: sessionId, query: query,
                                  isActive: isActive, isCancelled: Task.isCancelled) else { return }
            guard allowed else { return }
            guard request.sessionId == link.sessionId else { return }
            let metadata = Dictionary(uniqueKeysWithValues: pending.map { ($0.key, $0) })
            let textByKey = Dictionary(uniqueKeysWithValues: units.map { ($0.key, $0.text) })
            let matchingKeys = Set(result.matches.map(\.key))
            let rangesByKey = Dictionary(uniqueKeysWithValues: units.filter { matchingKeys.contains($0.key) }.map {
                ($0.key, ChatSearchMatcher.ranges(of: request.query, in: $0.text, limit: ChatSearchEngine.perUnitLimit))
            })
            hits = result.matches.compactMap { match in
                guard let meta = metadata[match.key], let text = textByKey[match.key],
                      let ranges = rangesByKey[match.key], ranges.indices.contains(match.ordinal) else { return nil }
                return Hit(id: match, messageId: meta.jumpId, role: meta.role, createdAt: meta.createdAt,
                           snippet: Self.snippet(text, range: ranges[match.ordinal]),
                           fraction: CGFloat(ranges[match.ordinal].lowerBound.utf16Offset(in: text)) / CGFloat(max(1, text.utf16.count)))
            }
            currentIndex = previous.flatMap { old in hits.firstIndex { $0.id == old } }
                ?? ChatSearchNavigation.initialIndex(count: hits.count)
            if previous == nil || previous != currentHitId { activateCurrent() }
            if hits.isEmpty { clearMark?() }
            truncated = result.truncated
            isSearching = false
            searchTask = nil
        }
    }

    @MainActor
    private static func snapshot(messages: [ChatMessage], canJump: Bool,
                                 displayed: Set<MessageListItem>? = nil) -> [Snapshot] {
        var out: [Snapshot] = []
        var seen = Set<ChatSearchUnitKey>()
        for message in messages where !message.isInternalBridge {
            let jumpId = canJump ? message.id : nil
            let role = message.role == .user ? "user" : "assistant"
            func append(_ text: String, blockId: UUID? = nil, field: ChatSearchField = .body, markdown: Bool = false) {
                let key = ChatSearchUnitKey(messageId: message.id, blockId: blockId, field: field)
                guard !text.isEmpty, seen.insert(key).inserted else { return }
                out.append(Snapshot(key: key, text: text, markdown: markdown, role: role,
                                    createdAt: message.timestamp, jumpId: jumpId))
            }
            if message.role != .assistant {
                guard displayed?.contains(.wholeMessage(message.id)) != false else { continue }
                if let callback = message.agentCallback { append(callback.title, field: .title); continue }
                var text = RawMessage.stripSystemReminders(message.content)
                if message.role == .user {
                    if AgentCallback.isCallbackText(message.content) { continue }
                    for (i, file) in message.attachments.enumerated() where !file.isImage && !file.isVideo && file.pastedId == nil {
                        append(file.fileName, field: .attachmentName(i))
                    }
                    while let start = text.range(of: "<user-attached-files>") {
                        let end = text.range(of: "</user-attached-files>", range: start.upperBound..<text.endIndex)
                        text.removeSubrange(start.lowerBound..<(end?.upperBound ?? text.endIndex))
                    }
                    append(text.trimmingCharacters(in: .whitespacesAndNewlines))
                } else { append(CompactionCopy.localize(text)) }
                continue
            }
            for block in message.displayBlocks {
                guard displayed?.contains(.assistantBlock(message.id, block.id)) != false else { continue }
                if block.kind == .text {
                    append(RawMessage.stripSystemReminders(block.content), blockId: block.id, markdown: true)
                    continue
                }
                // A database preview has no expansion state or live tool cards.
                guard canJump else { continue }
                switch block.kind {
                case .text, .thinking: continue
                case .info:
                    if let notice = block.turnContinuation { append(notice.label, blockId: block.id, field: .title); continue }
                    let lines = block.content.components(separatedBy: "\n").filter { !$0.isEmpty }
                    let reasons = lines.filter { $0.hasPrefix("⚠️") }
                    let shown = reasons.count > 9 ? Array(reasons.prefix(4)) + Array(reasons.suffix(4)) : reasons
                    for (i, line) in shown.enumerated() { append(line, blockId: block.id, field: .line(i)) }
                    if let line = lines.first(where: { !$0.hasPrefix("⚠️") }) {
                        append(line, blockId: block.id, field: .line(shown.count))
                    }
                case .questionCard:
                    addUserAsk(block, messageId: message.id) { _, bid, field, text in
                        append(text, blockId: bid, field: field)
                    }
                case .delegateTool(let title):
                    append(HelperBlockInfo.controlSummary(block) ?? title, blockId: block.id, field: .title)
                default:
                    let summary = block.toolSummary ?? ""
                    append(HelperBlockInfo.controlSummary(block) ?? (summary.isEmpty ? block.toolDescription : summary),
                           blockId: block.id, field: .title)
                }
            }
            if let error = message.error, displayed?.contains(.assistantFooter(message.id)) == true {
                append(RawMessage.stripSystemReminders(error), field: .footerError)
            }
        }
        return out
    }

    @MainActor
    private static func addUserAsk(_ block: AssistantBlock, messageId: UUID,
                                   add: (UUID, UUID?, ChatSearchField, String) -> Void) {
        guard UserAskNotSentStore.shared.role(block.id) == .none else { return }
        if UserAskCardModel.isLegacyPayload(block.content) {
            // Mirror QuestionCardView. Never include drafts or unselected options.
            guard let data = block.content.data(using: .utf8),
                  let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
                  object["status"] as? String == "answered",
                  let rows = object["questions"] as? [[String: Any]] else { return }
            let answers = object["answers"] as? [String: String] ?? [:]
            for (i, row) in rows.enumerated() {
                guard let key = row["id"] as? String, let question = row["question"] as? String else { continue }
                add(messageId, block.id, .question(i), question)
                if let value = answers[key] { add(messageId, block.id, .line(i), value) }
            }
            return
        }
        let live = UserAskCenter.shared.ask(forToolUseId: block.toolUseId)
        let request = UserAskCardModel.request(block)
        let phase = UserAskCardPhase.resolve(
            livePending: live?.state == .pending,
            liveTerminal: live?.state.isTerminal == true,
            hasContent: !block.content.isEmpty,
            requestParses: request != nil,
            callEnded: UserAskCardPhase.callEnded(block.toolStatus))
        let questions: [UserAskQuestion]
        let results: [UserAskCardModel.Result]
        let dismissed: Bool
        switch phase {
        case .resolvedLive:
            guard let live else { return }
            questions = live.questions
            results = UserAskCardModel.results(live.resultJSON ?? "")
            dismissed = live.dismissReason != nil
        case .resolvedStored:
            guard let request else { return }
            questions = request.questions
            results = UserAskCardModel.results(block.content)
            dismissed = false
        case .pending, .notAsked, .waiting:
            return
        }
        let bid = block.id
        add(messageId, bid, .title, UserAskCardText.topic(questions))
        add(messageId, bid, .activity, UserAskCardText.digest(results, dismissed: dismissed))
        if block.isThinkingExpanded {
            for (i, q) in questions.enumerated() { add(messageId, bid, .question(i), q.question) }
        }
    }

    private static func snippet(_ text: String, range: Range<String.Index>) -> String {
        let lower = text.index(range.lowerBound, offsetBy: -60, limitedBy: text.startIndex) ?? text.startIndex
        let upper = text.index(range.upperBound, offsetBy: 100, limitedBy: text.endIndex) ?? text.endIndex
        return (lower > text.startIndex ? "…" : "") + String(text[lower..<upper]) + (upper < text.endIndex ? "…" : "")
    }

    // MARK: - List

    private var navigationBar: some View {
        HStack {
            Button { move(forward: false) } label: { Image(systemName: "chevron.up") }
                .accessibilityLabel(AppLocalized("Previous Result"))
            Text(ChatSearchNavigation.counterText(index: currentIndex, count: hits.count, truncated: truncated))
                .font(.caption.monospacedDigit())
            Button { move(forward: true) } label: { Image(systemName: "chevron.down") }
                .accessibilityLabel(AppLocalized("Next Result"))
            Spacer()
        }
        .padding(.horizontal)
        .padding(.bottom, 8)
    }

    private var currentHitId: ChatSearchMatch? {
        guard let currentIndex, hits.indices.contains(currentIndex) else { return nil }
        return hits[currentIndex].id
    }

    private func move(forward: Bool) {
        currentIndex = ChatSearchNavigation.step(from: currentIndex, count: hits.count, forward: forward)?.index
        activateCurrent()
    }

    private func activateCurrent() {
        guard inline, let currentIndex, hits.indices.contains(currentIndex) else { return }
        select(hits[currentIndex])
    }

    private func select(_ hit: Hit) {
        guard let messageId = hit.messageId else { return }
        guard isActive, allowed, let sid = sessionId, sid == link.sessionId, query == link.seed else { return }
        onSelect(MessageSearchJump(messageId: messageId, nonce: Int.random(in: 1...Int.max),
                                   sessionId: sid, match: hit.id, query: ChatSearchMatcher.normalizedQuery(query),
                                   fraction: hit.fraction))
    }

    private var resultList: some View {
        ScrollViewReader { proxy in
            List(hits) { hit in
                Button {
                    select(hit)
                } label: {
                    row(hit)
                }
                .buttonStyle(.plain)
                .disabled(hit.messageId == nil)
                .id(hit.id)
                .listRowBackground(hit.id == currentHitId ? Color.yellow.opacity(0.15) : Color.clear)
            }
            .listStyle(.insetGrouped)
            .onChange(of: currentHitId) { id in
                if let id { proxy.scrollTo(id, anchor: .center) }
            }
            .onAppear {
                if let id = currentHitId { proxy.scrollTo(id, anchor: .center) }
            }
        }
    }

    private func row(_ hit: Hit) -> some View {
        let isUser = hit.role == "user"
        return HStack(alignment: .top, spacing: 10) {
            ZStack {
                RoundedRectangle(cornerRadius: 9)
                    .fill(isUser ? Color.blue : Color.purple)
                Text(isUser ? AppLocalized("Me") : "AI")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundColor(.white)
            }
            .frame(width: 30, height: 30)
            .accessibilityHidden(true)

            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 8) {
                    Text(isUser ? AppLocalized("Me") : "Minis")
                        .font(.footnote.weight(.semibold))
                    Text(Self.timeText(hit.createdAt))
                        .font(.caption2)
                        .foregroundColor(.secondary)
                }
                highlightedSnippet(hit.snippet)
                    .font(.subheadline)
                    .foregroundColor(.primary)
                    .lineLimit(3)
            }
        }
        .padding(.vertical, 2)
    }

    /// Same matcher as the engine: every occurrence in this preview is tinted.
    private func highlightedSnippet(_ snippet: String) -> Text {
        let normalized = ChatSearchMatcher.normalizedQuery(query)
        let ranges = ChatSearchMatcher.ranges(of: normalized, in: snippet, limit: ChatSearchEngine.perUnitLimit)
        var out = Text("")
        var from = snippet.startIndex
        for range in ranges {
            out = out + Text(String(snippet[from..<range.lowerBound]))
            out = out + Text(String(snippet[range])).foregroundColor(.orange).bold()
            from = range.upperBound
        }
        return out + Text(String(snippet[from...]))
    }

    // MARK: - Empty state

    private var emptyState: some View {
        VStack(spacing: 10) {
            Image(systemName: "magnifyingglass")
                .font(.largeTitle)
                .foregroundColor(.secondary)
            if isSearching { ProgressView() }
            Text(searched
                 ? AppLocalized("No matching messages")
                 : AppLocalized("Search messages in this chat"))
                .font(.subheadline)
                .foregroundColor(.secondary)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .padding(.bottom, 60)
    }

    // MARK: - Time

    private static let hmFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "HH:mm"
        return f
    }()

    private static let mdhmFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "M月d日 HH:mm"
        return f
    }()

    static func timeText(_ date: Date) -> String {
        let cal = Calendar.current
        let hm = hmFormatter.string(from: date)
        if cal.isDateInToday(date) { return AppLocalized("今天") + " " + hm }
        if cal.isDateInYesterday(date) { return AppLocalized("昨天") + " " + hm }
        return mdhmFormatter.string(from: date)
    }
}