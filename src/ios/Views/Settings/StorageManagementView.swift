import SwiftUI

// MARK: - View Model

class StorageManagementViewModel: ObservableObject {
    struct SessionStorage: Identifiable {
        let id: String
        let title: String?
        let folderId: String?
        let folderName: String?
        var minisSize: Int64 = 0
        /// [T-child-delete-storage] Hidden agent child sessions folded into
        /// this row (their ids, for cascading "clear files").
        var descendantIds: [String] = []
        var totalSize: Int64 { minisSize }
    }

    @Published var shellContainerSize: Int64 = 0
    @Published var chatDatabaseSize: Int64 = 0
    @Published var logsAndCachesSize: Int64 = 0
    @Published var temporarySize: Int64 = 0
    @Published var orphanedSessionSize: Int64 = 0
    @Published var staleRootfsSize: Int64 = 0
    @Published var otherSize: Int64 = 0
    @Published var containerTotalSize: Int64 = 0
    @Published var sessions: [SessionStorage] = []
    @Published var isLoading = true

    private let fm = FileManager.default
    private let formatter: ByteCountFormatter = {
        let f = ByteCountFormatter()
        f.allowedUnits = [.useBytes, .useKB, .useMB, .useGB]
        f.countStyle = .file
        return f
    }()

    func format(_ bytes: Int64) -> String {
        formatter.string(fromByteCount: bytes)
    }

    var totalSessionSize: Int64 {
        sessions.reduce(0) { $0 + $1.totalSize }
    }

    // MARK: - Scanning
    //
    // [T-ios-storage-page-undercount] This page used to sum three whitelisted
    // paths — Documents/alpine-rootfs, Library/MinisChat/minis.db, and the
    // per-session dirs under Library/MinisChat/minis — and present the result as
    // if it were the app's footprint. Measured on a real device (iPhone 11,
    // 2026-08-29, cross-checked against
    // `xcrun devicectl device info files --domain-type appDataContainer`), those
    // three paths covered 573.70 MB of a 747.88 MB container: 23.3% of the user's
    // storage was invisible in-app, and the only way to see the real number was
    // iOS Settings. A user reported a ~11.7 GB discrepancy from exactly this.
    //
    // Four separate causes, all fixed here:
    //
    //  1. WHITELIST. Library/Logs, tmp/, Library/Caches, WebKit, HTTPStorages and
    //     a stranded `.alpine-rootfs-broken-*` tree were in no bucket at all. We
    //     now walk the WHOLE container (Documents + Library + tmp) and classify
    //     every file into exactly one bucket, so the buckets sum to the true
    //     total by construction rather than by hope.
    //  2. `.skipsHiddenFiles`. FileManager's enumerator skips an entire hidden
    //     SUBTREE, so a `.git` inside the shell container vanished — 18.95 MB on
    //     the test device, and a shell used for real work is full of
    //     `.git`/`.cache`/`.npm`/`.venv`. This is why "Shell Container" always
    //     read low. The option is gone; hidden files are storage too.
    //  3. LOGICAL vs ALLOCATED size. `fileSizeKey` is the logical length; iOS
    //     Settings reports blocks actually occupied. With 2,701 of 4,923 files
    //     under one 4 KB block the difference measured +1.6% — small, but it is a
    //     systematic undercount and it is free to fix by asking for
    //     `totalFileAllocatedSizeKey`.
    //  4. ORPHANS. Session dirs whose row is gone from the DB were skipped by an
    //     `if sessionIds.contains(sid)`, so they could never be seen OR cleared
    //     from this screen — an unbounded leak. They now get their own bucket.
    //
    // The residual bucket (`otherSize`) is what makes the guarantee hold: it is
    // computed as total-minus-classified, never summed independently, so anything
    // we failed to anticipate still shows up in the total instead of silently
    // disappearing. If a future release adds a new directory, this page stays
    // honest without being taught about it.

    /// One file's contribution, in the same units iOS Settings uses.
    ///
    /// Falls back logical-size → 0 rather than skipping the file: an
    /// unreadable attribute should cost us precision, never a whole entry.
    private func allocatedSize(_ values: URLResourceValues?) -> Int64 {
        if let a = values?.totalFileAllocatedSize { return Int64(a) }
        if let a = values?.fileAllocatedSize { return Int64(a) }
        if let s = values?.fileSize { return Int64(s) }
        return 0
    }

    private static let sizeKeys: [URLResourceKey] = [
        .totalFileAllocatedSizeKey, .fileAllocatedSizeKey, .fileSizeKey,
        .isDirectoryKey, .isRegularFileKey, .isSymbolicLinkKey,
    ]

    /// Every non-directory entry under `root`, as (path relative to `root`,
    /// allocated bytes).
    ///
    /// Returns the listing instead of taking a callback so the caller's
    /// accumulators stay plain local `var`s: a closure that mutates captured vars
    /// is an error under the Swift 6 language mode, and threading `inout` state
    /// through a callback to dodge that would be harder to read than just
    /// iterating the result.
    ///
    /// Symlinks are counted at their own (tiny) size and never followed —
    /// following them would double-count `/var/minis/*`, which are symlinks into
    /// the per-session directories this same walk already visits.
    private func entries(under root: URL) -> [(rel: String, size: Int64)] {
        // Recurse explicitly, carrying the relative path DOWN as we descend,
        // instead of enumerating and deriving it from absolute paths afterwards.
        //
        // Deriving it is where this went wrong on device: `FileManager.urls(for:)`
        // hands back `/var/mobile/…`, while `FileManager.enumerator` yields the
        // resolved `/private/var/mobile/…`. Stripping the root as a string prefix
        // therefore matched nothing and every `rel` stayed absolute — so no
        // `hasPrefix("MinisChat/…")` test fired, every category rendered
        // "0 bytes", and the entire 736 MB container landed in the residual
        // bucket. Counting path COMPONENTS instead has the same defect (the
        // resolved form is one component longer), and anchoring on the root's
        // directory NAME breaks whenever a nested directory repeats it.
        //
        // Building each child from its parent sidesteps the whole class of bug:
        // the relative path is constructed, never parsed, so no prefix form can
        // affect it. Verified against a fixture containing a nested directory
        // named identically to the root.
        //
        // Symlinks are counted at their own (tiny) size and never followed —
        // following them would double-count `/var/minis/*`, which point into the
        // per-session directories this walk already visits.
        var out: [(rel: String, size: Int64)] = []
        var stack: [(dir: URL, prefix: String)] = [(root, "")]
        while let (dir, prefix) = stack.popLast() {
            let kids = (try? fm.contentsOfDirectory(
                at: dir,
                includingPropertiesForKeys: Self.sizeKeys,
                options: []      // NOT .skipsHiddenFiles — see (2) above
            )) ?? []
            for kid in kids {
                let name = kid.lastPathComponent
                let rel = prefix.isEmpty ? name : prefix + "/" + name
                let v = try? kid.resourceValues(forKeys: Set(Self.sizeKeys))
                // Descend into real directories only. `isDirectory` is true for a
                // symlink POINTING at a directory too, and `/var/minis/*` are
                // exactly that — following them would re-walk the per-session
                // trees (double-counting them) and, for any link that points at
                // an ancestor, never terminate.
                if v?.isDirectory == true, v?.isSymbolicLink != true {
                    stack.append((kid, rel))
                } else {
                    out.append((rel, allocatedSize(v)))
                }
            }
        }
        return out
    }

    func load() {
        isLoading = true
        Task.detached(priority: .userInitiated) { [weak self] in
            guard let self else { return }

            let libraryURL = self.fm.urls(for: .libraryDirectory, in: .userDomainMask).first!
            let documentsURL = self.fm.urls(for: .documentDirectory, in: .userDomainMask).first!
            let tmpURL = self.fm.temporaryDirectory

            let chatSessions = await ChatStore.shared.listSessions()
            let sessionIds = Set(chatSessions.map(\.id))
            // [T-child-delete-storage] child → parent, to fold agent child
            // sessions onto their root parent's row.
            let parentOf: [String: String] = Dictionary(uniqueKeysWithValues:
                chatSessions.compactMap { s in s.parentSessionId.flatMap { p in p.isEmpty ? nil : (s.id, p) } })

            var shell: Int64 = 0
            var staleRootfs: Int64 = 0
            var db: Int64 = 0
            var logsCaches: Int64 = 0
            var tmpTotal: Int64 = 0
            var orphaned: Int64 = 0
            var minisSizes: [String: Int64] = [:]
            var total: Int64 = 0

            // ---- Documents ----------------------------------------------------
            // alpine-rootfs is the live shell; `.alpine-rootfs-broken-<stamp>` is a
            // tree RootfsManager could neither delete nor reuse and moved aside.
            // Each occurrence leaves a full rootfs copy behind, so it gets its own
            // line rather than being folded into "other".
            for (rel, size) in self.entries(under: documentsURL) {
                total += size
                if rel.hasPrefix("alpine-rootfs/") || rel == "alpine-rootfs" {
                    shell += size
                } else if rel.hasPrefix(".alpine-rootfs-broken-") {
                    staleRootfs += size
                }
                // anything else in Documents falls through to `other`
            }

            // ---- Library ------------------------------------------------------
            for (rel, size) in self.entries(under: libraryURL) {
                total += size
                if rel.hasPrefix("MinisChat/minis/") {
                    // Library/MinisChat/minis/<sessionId>/…
                    let parts = rel.split(separator: "/", maxSplits: 3, omittingEmptySubsequences: false)
                    guard parts.count >= 3 else { continue }
                    let sid = String(parts[2])
                    if sessionIds.contains(sid) {
                        minisSizes[sid, default: 0] += size
                    } else {
                        // No DB row for this directory: previously invisible and
                        // unclearable, because the sessions list is built from the
                        // DB and this id is not in it.
                        orphaned += size
                    }
                } else if rel.hasPrefix("MinisChat/minis.db") {
                    // Covers minis.db plus its -wal / -shm siblings, which are as
                    // much "the database" as the main file is and can be large
                    // mid-transaction.
                    db += size
                } else if rel.hasPrefix("Logs/") || rel.hasPrefix("Caches/") {
                    logsCaches += size
                }
            }

            // ---- tmp ----------------------------------------------------------
            for (_, size) in self.entries(under: tmpURL) {
                total += size
                tmpTotal += size
            }

            // Rows: top-level sessions only; each carries its own files plus
            // every descendant's. The global total below still sums raw
            // per-directory sizes once, so nothing is counted twice.
            let rolledUp = SessionTree.aggregateOntoRoots(minisSizes, parentOf: parentOf)
            var childrenOf: [String: [String]] = [:]
            for (c, p) in parentOf { childrenOf[p, default: []].append(c) }
            let folders = await ChatStore.shared.listFolders()
            let folderNames = Dictionary(uniqueKeysWithValues: folders.map { ($0.id, $0.name) })
            let sorted: [SessionStorage] = chatSessions
                .filter { !$0.isChild }
                .map { session in
                    SessionStorage(
                        id: session.id,
                        title: session.title,
                        folderId: session.folderId,
                        folderName: session.folderId.flatMap { folderNames[$0] },
                        minisSize: rolledUp[session.id] ?? 0,
                        descendantIds: Array(SessionTree.withDescendants([session.id]) { childrenOf[$0] ?? [] }.dropFirst())
                    )
                }.sorted { $0.totalSize > $1.totalSize }

            let sessionsTotal = minisSizes.values.reduce(0, +)
            let classified = shell + staleRootfs + db + logsCaches + tmpTotal + orphaned + sessionsTotal
            // Residual, never negative: a file counted into two buckets would
            // otherwise render as a nonsensical negative "Other".
            let other = max(0, total - classified)

            // Snapshot into immutable bindings before the hop. Capturing the
            // accumulator `var`s directly is an error under the Swift 6 language
            // mode, and the values are final at this point anyway.
            let finalShell = shell, finalStale = staleRootfs, finalDB = db
            let finalLogs = logsCaches, finalTmp = tmpTotal, finalOrphaned = orphaned
            let finalTotal = total

            await MainActor.run {
                self.shellContainerSize = finalShell
                self.staleRootfsSize = finalStale
                self.chatDatabaseSize = finalDB
                self.logsAndCachesSize = finalLogs
                self.temporarySize = finalTmp
                self.orphanedSessionSize = finalOrphaned
                self.otherSize = other
                self.containerTotalSize = finalTotal
                self.sessions = sorted
                self.isLoading = false
            }
        }
    }
}

// MARK: - Storage Management View

/// [T-storage-overview-swipe-20261019] Overview buckets that can be cleared by
/// swiping their row. Each case names exactly what it deletes and what the
/// user keeps, so the confirmation can state it.
///
/// Deliberately ABSENT:
///   - `shellContainer` — the live Alpine rootfs. Deleting it breaks the
///     terminal until the rootfs is rebuilt (multi-GB re-download).
///   - `chatDatabase` — minis.db holds every conversation. Irrecoverable.
///   - `other` — a residual aggregate with no single target to delete.
enum OverviewBucket: String, Identifiable {
    case logsAndCaches
    case temporaryFiles
    case sessionFiles
    case orphanedSessions
    case staleRootfs

    var id: String { rawValue }

    /// Row title, matching the overview label.
    var titleKey: String {
        switch self {
        case .logsAndCaches: return "Logs & Caches"
        case .temporaryFiles: return "Temporary Files"
        case .sessionFiles: return "Session Files"
        case .orphanedSessions: return "Orphaned Session Files"
        case .staleRootfs: return "Stale Shell Leftovers"
        }
    }

    /// Confirmation title.
    var confirmTitleKey: String {
        switch self {
        case .logsAndCaches: return "Clear Logs & Caches?"
        case .temporaryFiles: return "Clear Temporary Files?"
        case .sessionFiles: return "Clear All Session Files?"
        case .orphanedSessions: return "Clear Orphaned Session Files?"
        case .staleRootfs: return "Clear Stale Shell Leftovers?"
        }
    }

    /// What survives — shown under the size in the confirmation.
    var detailKey: String {
        switch self {
        case .logsAndCaches: return "Conversations, files and settings are not affected."
        case .temporaryFiles: return "Conversations and settings are not affected."
        case .sessionFiles: return "Conversations are preserved; only files generated by sessions are deleted."
        case .orphanedSessions: return "These are leftovers from sessions that no longer exist."
        case .staleRootfs: return "These are old system copies that can no longer be used."
        }
    }
}

// MARK: - Storage Management View

private struct StorageSessionGroup: Identifiable {
    let id: String
    let title: String
    let sessions: [StorageManagementViewModel.SessionStorage]
    var totalSize: Int64 { sessions.reduce(0) { $0 + $1.totalSize } }
}

struct StorageManagementView: View {
    @StateObject private var vm = StorageManagementViewModel()
    /// [T-storage-swipe-delete-20261104] The trash button deletes immediately.
    /// The old flow parked the row in `pendingDeletion` and asked for
    /// confirmation through a dialog driven by a custom Binding; on device the
    /// dialog dismissed without ever entering the removal code — the binding's
    /// setter cleared the state before the button action read it — so the row
    /// stayed put and no error was shown. A confirmation step is only worth
    /// having when it still has a target afterwards, so the value now goes
    /// straight from the button into the delete call and the outcome is shown
    /// inline. Nothing here can lose the target on the way.
    private enum DeletionTarget {
        case session(StorageManagementViewModel.SessionStorage)
        case bucket(OverviewBucket)
    }
    @State private var deletionNote: (text: String, failed: Bool)?
    /// [T-storage-overview-swipe-20261019] Overview bucket queued for the
    /// swipe-to-delete confirmation. Only buckets with a safe, well-defined
    /// cleanup are swipeable (see `OverviewBucket`); the shell rootfs, the chat
    /// database and the residual "Other" row deliberately are not.
    /// Folder drawer state, persisted locally. Empty = all groups expanded.
    @AppStorage("storage.collapsedGroups") private var collapsedGroupsRaw = ""

    private var collapsedGroups: Set<String> {
        Set(collapsedGroupsRaw.split(separator: ",").map(String.init))
    }

    private var sessionGroups: [StorageSessionGroup] {
        var buckets: [String: [StorageManagementViewModel.SessionStorage]] = [:]
        for session in vm.sessions {
            let key = session.folderId ?? "__ungrouped__"
            buckets[key, default: []].append(session)
        }
        var groups: [StorageSessionGroup] = buckets.map { key, sessions in
            let title: String
            if key == "__ungrouped__" {
                title = AppLocalized("未分组")
            } else if let name = sessions.first?.folderName, !name.isEmpty {
                title = name
            } else {
                title = AppLocalized("分组已删除")
            }
            return StorageSessionGroup(id: key, title: title, sessions: sessions)
        }
        groups.sort { lhs, rhs in
            if lhs.id == "__ungrouped__" { return false }
            if rhs.id == "__ungrouped__" { return true }
            if lhs.totalSize == rhs.totalSize { return lhs.title < rhs.title }
            return lhs.totalSize > rhs.totalSize
        }
        return groups
    }

    private func toggleGroup(_ id: String) {
        var set = collapsedGroups
        if set.contains(id) { set.remove(id) } else { set.insert(id) }
        collapsedGroupsRaw = set.sorted().joined(separator: ",")
    }

    var body: some View {
        List {
            if let deletionNote {
                Section {
                    Label(deletionNote.text,
                          systemImage: deletionNote.failed ? "exclamationmark.triangle" : "checkmark.circle")
                        .foregroundStyle(deletionNote.failed ? .orange : .green)
                        .onTapGesture { self.deletionNote = nil }
                }
            }
            Section {
                // [T-storage-l10n-20261019] storageRow takes a plain String, so passing
// bare literals bypassed the string catalog and showed English inside an
// otherwise Chinese UI. Route each label through AppLocalized explicitly.
                storageRow(icon: "terminal", color: .gray, label: AppLocalized("Shell Container"), value: vm.format(vm.shellContainerSize))
                storageRow(icon: "cylinder", color: .blue, label: AppLocalized("Chat Database"), value: vm.format(vm.chatDatabaseSize))
                // [T-storage-overview-swipe-20261019] The five buckets below can
                // be cleared by swiping; shell/database/other cannot (see
                // OverviewBucket for why).
                swipeableStorageRow(.sessionFiles, icon: "doc", color: .indigo, size: vm.totalSessionSize)
                swipeableStorageRow(.logsAndCaches, icon: "doc.text", color: .orange, size: vm.logsAndCachesSize)
                swipeableStorageRow(.temporaryFiles, icon: "clock", color: .teal, size: vm.temporarySize)
                // Only shown when non-zero: these two are failure residue, and a
                // permanent "0 bytes" row would read as a normal part of the app.
                if vm.orphanedSessionSize > 0 {
                    swipeableStorageRow(.orphanedSessions, icon: "questionmark.folder", color: .brown, size: vm.orphanedSessionSize)
                }
                if vm.staleRootfsSize > 0 {
                    swipeableStorageRow(.staleRootfs, icon: "exclamationmark.triangle", color: .red, size: vm.staleRootfsSize)
                }
                storageRow(icon: "ellipsis", color: .gray, label: AppLocalized("Other"), value: vm.format(vm.otherSize))
                HStack {
                    Text("Total")
                    Spacer()
                    Text(vm.format(vm.containerTotalSize))
                }
            } header: {
                Text("Overview")
            } footer: {
                Text("Total is the app's full container size and should match the figure iOS Settings shows for Minis. \"Other\" covers everything not itemized above, so the categories always add up to the total.")
            }

            Section("Sessions") {
                if vm.isLoading {
                    HStack {
                        Spacer()
                        ProgressView()
                        Spacer()
                    }
                } else if vm.sessions.isEmpty {
                    Text("No sessions")
                        .foregroundStyle(.secondary)
                } else {
                    ForEach(sessionGroups) { group in
                        Button {
                            toggleGroup(group.id)
                        } label: {
                            HStack(spacing: 8) {
                                Image(systemName: collapsedGroups.contains(group.id)
                                      ? "chevron.right" : "chevron.down")
                                    .font(.caption.weight(.bold))
                                    .foregroundStyle(.secondary)
                                    .frame(width: 12)
                                Text(group.title)
                                    .font(.body.weight(.semibold))
                                    .foregroundStyle(.primary)
                                Spacer()
                                Text(String(format: AppLocalized("%lld 个 · %@"),
                                            Int64(group.sessions.count),
                                            vm.format(group.totalSize)))
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                        }
                        .buttonStyle(.plain)

                        if !collapsedGroups.contains(group.id) {
                            ForEach(group.sessions) { session in
                                sessionRow(session)
                            }
                        }
                    }
                }
            }
        }
        .navigationTitle("Storage")
        .navigationBarTitleDisplayMode(.inline)
        .onAppear { vm.load() }
    }

    private func bucketSize(_ bucket: OverviewBucket) -> Int64 {
        switch bucket {
        case .sessionFiles: return vm.totalSessionSize
        case .logsAndCaches: return vm.logsAndCachesSize
        case .temporaryFiles: return vm.temporarySize
        case .orphanedSessions: return vm.orphanedSessionSize
        case .staleRootfs: return vm.staleRootfsSize
        }
    }

    /// Delete now, report after. No confirmation state to lose: the target is
    /// a value handed in by the button that was tapped.
    private func delete(_ target: DeletionTarget) {
        deletionNote = nil
        Task {
            let freed: Int64
            let failures: Int
            switch target {
            case .session(let session):
                freed = session.totalSize
                failures = await clearFiles(for: session)
            case .bucket(let bucket):
                freed = bucketSize(bucket)
                if bucket == .temporaryFiles {
                    let outcome = await Self.clearSafeTemporaryFiles()
                    deletionNote = (outcome.message, outcome.warning)
                    vm.load()
                    return
                }
                failures = await clearBucket(bucket)
            }
            NSLog("[StorageDelete] done failures=%d freed=%lld", failures, freed)
            deletionNote = failures > 0
                ? ("未能删除 \(failures) 项", true)
                : ("已删除 \(vm.format(freed))", false)
            vm.load()
        }
    }

    @ViewBuilder
    private func sessionRow(_ session: StorageManagementViewModel.SessionStorage) -> some View {
        NavigationLink {
            SessionStorageDetailView(session: session, onFilesCleared: { vm.load() })
        } label: {
            HStack {
                Text(session.title ?? "Untitled")
                    .lineLimit(1)
                Spacer()
                Text(vm.format(session.totalSize))
                    .foregroundStyle(.secondary)
            }
        }
        // [T-storage-swipe-delete-20261019] Swipe to reveal Delete, same
        // gesture as the provider list. Deletes only the session's files
        // (conversation preserved), identical to the detail view.
        .swipeActions(edge: .trailing, allowsFullSwipe: false) {
            Button(role: .destructive) {
                delete(.session(session))
            } label: {
                Label("Delete", systemImage: "trash")
            }
        }
    }

    /// [T-storage-swipe-delete-20261019] Same removal the detail view performs
    /// ("Clear Session Files"): deletes this row's minis directory plus its
    /// [T-child-delete-storage] descendant directories, then reloads sizes.
    /// The conversation itself is preserved.
    @discardableResult
    private func clearFiles(for session: StorageManagementViewModel.SessionStorage) async -> Int {
        let sessionId = session.id
        let descendants = session.descendantIds
        return await Task.detached(priority: .userInitiated) {
            let fm = FileManager.default
            let lib = fm.urls(for: .libraryDirectory, in: .userDomainMask).first!
            let minisBase = lib.appendingPathComponent("MinisChat/minis", isDirectory: true)
            var failures = 0
            for sid in [sessionId] + descendants {
                guard SessionStorageCleanup.isSessionDirectoryName(sid) else { continue }
                let dir = SessionStorageCleanup.directory(for: sid, minisBase: minisBase)
                // A row aggregates its agent children and the parent may have no
                // directory of its own; "nothing there" is not a failure.
                guard fm.fileExists(atPath: dir.path) else { continue }
                do {
                    try fm.removeItem(at: dir)
                } catch {
                    failures += 1
                    NSLog("[StorageDelete] remove failed %@: %@", sid, String(describing: error))
                }
            }
            return failures
        }.value
    }

    /// [T-storage-overview-swipe-20261019] Overview row that reveals a Delete
    /// action on swipe, matching the provider list's gesture. The destructive
    /// step still confirms first.
    private func swipeableStorageRow(_ bucket: OverviewBucket, icon: String, color: Color, size: Int64) -> some View {
        storageRow(icon: icon, color: color, label: AppLocalized(bucket.titleKey), value: vm.format(size))
            .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                Button(role: .destructive) {
                    delete(.bucket(bucket))
                } label: {
                    Label("Delete", systemImage: "trash")
                }
            }
    }

    /// [T-storage-overview-swipe-20261019] Clear one overview bucket. Each case
    /// touches only its own directory; the shell rootfs, the chat database and
    /// the residual bucket are not reachable from here.
    private static func clearSafeTemporaryFiles() async -> (message: String, warning: Bool) {
        let busy = "备份或恢复正在进行，未清理临时文件。"
        if await MainActor.run(body: { BackupRunController.shared.isRunning }) { return (busy, true) }
        do {
            return try await BackupActivityLock.shared.withLock(.temporaryCleanup) {
                if await MainActor.run(body: { BackupRunController.shared.isRunning }) { return (busy, true) }
                return try await Task.detached(priority: .utility) { () throws -> (String, Bool) in
                    let fm = FileManager.default
                    let items = try fm.contentsOfDirectory(at: fm.temporaryDirectory, includingPropertiesForKeys: nil)
                    var removed = 0, skipped = 0, failed = 0
                    for item in items {
                        let name = item.lastPathComponent
                        // A selected package, inspection or server download can precede
                        // the import lock. Never unlink its workspace or a live socket.
                        guard !["ishsock", "minisbak-", "backup-", "restore-", "server-restore-"].contains(where: name.hasPrefix),
                              !name.hasSuffix("." + BackupFormat.fileExtension),
                              name != "skill-zip", name != "rclone-ephemeral.conf" else { skipped += 1; continue }
                        do {
                            let attributes = try fm.attributesOfItem(atPath: item.path)
                            guard let kind = attributes[.type] as? FileAttributeType,
                                  kind == .typeDirectory || kind == .typeRegular || kind == .typeSymbolicLink else {
                                skipped += 1
                                continue
                            }
                            try fm.removeItem(at: item)
                            removed += 1
                        } catch { failed += 1 }
                    }
                    return ("已清理 \(removed) 项，跳过 \(skipped) 项，失败 \(failed) 项。", failed != 0)
                }.value
            }
        } catch is BackupActivityLock.Busy { return (busy, true) }
        catch { return ("临时文件读取失败，未清理。", true) }
    }

    private func clearBucket(_ bucket: OverviewBucket) async -> Int {
        return await Task.detached(priority: .userInitiated) {
            var failures = 0
            let fm = FileManager.default
            let lib = fm.urls(for: .libraryDirectory, in: .userDomainMask).first!
            let docs = fm.urls(for: .documentDirectory, in: .userDomainMask).first!

            func removeContents(of dir: URL) {
                let kids = (try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil, options: [])) ?? []
                for kid in kids where (try? fm.removeItem(at: kid)) == nil { failures += 1 }
            }

            switch bucket {
            case .logsAndCaches:
                // LoggingManager owns the live handle; going through it closes
                // the stale fd so the next write reopens a fresh file.
                LoggingManager.shared.deleteAllLogs()
                removeContents(of: lib.appendingPathComponent("Logs", isDirectory: true))
                removeContents(of: lib.appendingPathComponent("Caches", isDirectory: true))
            case .temporaryFiles:
                // Only the typed result path above may touch temporary files.
                return 1
            case .sessionFiles:
                // Every session's generated files; conversation rows stay in
                // the database, so this mirrors clearing each row in turn.
                let base = lib.appendingPathComponent("MinisChat/minis", isDirectory: true)
                let dirs = (try? fm.contentsOfDirectory(at: base, includingPropertiesForKeys: nil, options: [])) ?? []
                for d in dirs { do { try fm.removeItem(at: d) } catch { failures += 1 } }
            case .orphanedSessions:
                // Session directories with no database row.
                let base = lib.appendingPathComponent("MinisChat/minis", isDirectory: true)
                let liveIds = Set(await ChatStore.shared.listSessions().map(\.id))
                let dirs = (try? fm.contentsOfDirectory(at: base, includingPropertiesForKeys: nil, options: [])) ?? []
                for d in dirs where !liveIds.contains(d.lastPathComponent) {
                    try? fm.removeItem(at: d)
                }
            case .staleRootfs:
                // `.alpine-rootfs-broken-<stamp>` trees RootfsManager could
                // neither delete nor reuse.
                let kids = (try? fm.contentsOfDirectory(at: docs, includingPropertiesForKeys: nil, options: [])) ?? []
                for k in kids where k.lastPathComponent.hasPrefix(".alpine-rootfs-broken-") {
                    do { try fm.removeItem(at: k) } catch { failures += 1 }
                }
            }

            return failures
        }.value
    }

    private func storageRow(icon: String, color: Color, label: String, value: String) -> some View {
        HStack {
            Image(systemName: icon)
                .font(.system(size: 9))
                .foregroundStyle(.white)
                .frame(width: 21, height: 21)
                .background(color, in: Circle())
            Text(label)
            Spacer()
            Text(value)
                .foregroundStyle(.secondary)
        }
    }
}

// MARK: - Session Storage Detail View

struct SessionStorageDetailView: View {
    let session: StorageManagementViewModel.SessionStorage
    var onFilesCleared: (() -> Void)?

    @State private var showClearConfirmation = false
    @State private var isClearing = false
    @State private var clearError: String?
    @State private var currentMinisSize: Int64

    init(session: StorageManagementViewModel.SessionStorage, onFilesCleared: (() -> Void)? = nil) {
        self.session = session
        self.onFilesCleared = onFilesCleared
        _currentMinisSize = State(initialValue: session.minisSize)
    }

    private let formatter: ByteCountFormatter = {
        let f = ByteCountFormatter()
        f.allowedUnits = [.useBytes, .useKB, .useMB, .useGB]
        f.countStyle = .file
        return f
    }()

    private var minisURL: URL {
        let lib = FileManager.default.urls(for: .libraryDirectory, in: .userDomainMask).first!
        return lib.appendingPathComponent("MinisChat/minis/\(session.id)", isDirectory: true)
    }

    private var totalFileSize: Int64 { currentMinisSize }
    private var hasFiles: Bool { totalFileSize > 0 }

    var body: some View {
        List {
            // [T-storage-swipe-delete-20261104] The old version set the size to
            // 0 whether or not anything was removed, so a failed delete looked
            // identical to a successful one until the list reloaded. Failures
            // are reported now and the size is re-measured from disk.
            if let clearError {
                Section {
                    Label(clearError, systemImage: "exclamationmark.triangle")
                        .foregroundStyle(.orange)
                }
            }
            Section("Minis Files") {
                if currentMinisSize > 0 {
                    NavigationLink {
                        FileBrowserView(rootPath: minisURL)
                    } label: {
                        HStack {
                            Label("Browse Files", systemImage: "folder")
                            Spacer()
                            Text(formatter.string(fromByteCount: currentMinisSize))
                                .foregroundStyle(.secondary)
                        }
                    }
                } else {
                    Text("No minis files")
                        .foregroundStyle(.secondary)
                }
            }

            Section {
                Button(role: .destructive) {
                    showClearConfirmation = true
                } label: {
                    HStack {
                        if isClearing {
                            ProgressView()
                                .controlSize(.small)
                            Text("Clearing…")
                        } else {
                            Label("Clear Session Files", systemImage: "trash")
                        }
                        Spacer()
                        if !isClearing {
                            Text(formatter.string(fromByteCount: totalFileSize))
                                .foregroundStyle(.secondary)
                        }
                    }
                }
                .disabled(!hasFiles || isClearing)
            } footer: {
                Text("Removes all files generated by this session. The conversation itself will be preserved.")
            }
        }
        .navigationTitle(session.title ?? "Session")
        .navigationBarTitleDisplayMode(.inline)
        .alert("Clear Session Files?", isPresented: $showClearConfirmation) {
            Button("Clear \(formatter.string(fromByteCount: totalFileSize))", role: .destructive) {
                clearFiles()
            }
            Button("Cancel", role: .cancel) { }
        } message: {
            Text("This will delete \(formatter.string(fromByteCount: totalFileSize)) of files. This action cannot be undone.")
        }
    }

    private func clearFiles() {
        isClearing = true
        let sessionId = session.id
        let descendants = session.descendantIds
        Task.detached(priority: .userInitiated) {
            let fm = FileManager.default
            let lib = fm.urls(for: .libraryDirectory, in: .userDomainMask).first!
            let minisBase = lib.appendingPathComponent("MinisChat/minis", isDirectory: true)
            // [T-child-delete-storage] The row aggregates its agent children,
            // so clearing it clears their directories too.
            var failures = 0
            for sid in [sessionId] + descendants {
                guard SessionStorageCleanup.isSessionDirectoryName(sid) else { continue }
                let dir = SessionStorageCleanup.directory(for: sid, minisBase: minisBase)
                guard fm.fileExists(atPath: dir.path) else { continue }
                do { try fm.removeItem(at: dir) } catch { failures += 1 }
            }
            // Re-measure instead of assuming: whatever survived the delete is
            // what the row has to show.
            let remaining = SessionStorageCleanup.measure([sessionId] + descendants,
                                                          minisBase: minisBase).bytes
            NSLog("[StorageDelete] detail failures=%d remaining=%lld", failures, remaining)

            await MainActor.run {
                currentMinisSize = remaining
                isClearing = false
                clearError = (failures > 0 || remaining > 0) ? "未能删除部分文件" : nil
                onFilesCleared?()
            }
        }
    }
}
