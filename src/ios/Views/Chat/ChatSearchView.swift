import SwiftUI

/// Selective 1.16 search on build426: keep the existing sheet, callback and
/// single-file V3 renderer. Search the current VM's copied text first; only
/// fall back to a strictly session-scoped store read when no VM exists.
/// Occurrence highlighting lives in this sheet, not the old chat renderer.
struct ChatSearchView: View {
    let sessionId: String?
    let onSelect: (MessageSearchJump) -> Void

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
    }

    var body: some View {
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
        .onAppear { isActive = true }
        .onDisappear {
            isActive = false
            invalidateSearch()
        }
        .onChange(of: sessionId) { _ in
            invalidateSearch()
            query = ""
        }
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
                .onChange(of: query) { _ in runSearch() }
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

    private func runSearch() {
        invalidateSearch()
        guard isActive,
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
                pending = Self.snapshot(messages: vm.messages, canJump: true)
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
            let metadata = Dictionary(uniqueKeysWithValues: pending.map { ($0.key, $0) })
            let textByKey = Dictionary(uniqueKeysWithValues: units.map { ($0.key, $0.text) })
            let rangesByKey = Dictionary(uniqueKeysWithValues: units.map {
                ($0.key, ChatSearchMatcher.ranges(of: request.query, in: $0.text, limit: ChatSearchEngine.perUnitLimit))
            })
            hits = result.matches.compactMap { match in
                guard let meta = metadata[match.key], let text = textByKey[match.key],
                      let ranges = rangesByKey[match.key], ranges.indices.contains(match.ordinal) else { return nil }
                return Hit(id: match, messageId: meta.jumpId, role: meta.role, createdAt: meta.createdAt,
                           snippet: Self.snippet(text, range: ranges[match.ordinal]))
            }
            currentIndex = ChatSearchNavigation.initialIndex(count: hits.count)
            truncated = result.truncated
            isSearching = false
            searchTask = nil
        }
    }

    @MainActor
    private static func snapshot(messages: [ChatMessage], canJump: Bool) -> [Snapshot] {
        var out: [Snapshot] = []
        for message in messages where !message.isInternalBridge {
            let jumpId = canJump ? message.id : nil
            let role = message.role == .user ? "user" : "assistant"
            func append(_ text: String, blockId: UUID? = nil, markdown: Bool = false) {
                guard !text.isEmpty else { return }
                out.append(Snapshot(key: ChatSearchUnitKey(messageId: message.id, blockId: blockId, field: .body),
                                    text: text, markdown: markdown, role: role,
                                    createdAt: message.timestamp, jumpId: jumpId))
            }
            if message.role == .assistant && !message.blocks.isEmpty {
                // Text only: thinking, tool output and question-card JSON stay hidden.
                for block in message.blocks where block.kind == .text {
                    append(block.content, blockId: block.id, markdown: true)
                }
            } else {
                append(RawMessage.stripSystemReminders(message.content), markdown: message.role == .assistant)
            }
        }
        return out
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
    }

    private var resultList: some View {
        ScrollViewReader { proxy in
            List(hits) { hit in
                Button {
                    guard let messageId = hit.messageId else { return }
                    onSelect(MessageSearchJump(messageId: messageId, nonce: Int.random(in: 1...Int.max)))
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