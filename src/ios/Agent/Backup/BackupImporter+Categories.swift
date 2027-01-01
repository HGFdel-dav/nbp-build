import Foundation

private let logger = AppLogger(category: "Backup")

/// What was captured before a category was touched, so it can be undone.
///
/// §8.1 says the snapshot covers "only the categories that will be modified".
/// For file-tree categories that means copying the affected directories aside;
/// for DB-backed categories a full row-level snapshot would be prohibitive on a
/// 100k-message database, so those record no file snapshot and rely on
/// per-record LWW being idempotent (re-running a Merge import is a no-op).
struct BackupRollbackSnapshot {
    let category: BackupCategory
    /// live directory → saved copy
    var directories: [(live: URL, saved: URL)] = []
    /// live file → saved copy, for categories backed by a single file rather
    /// than a tree (provider-config.json).
    var files: [(live: URL, saved: URL)] = []
}

extension BackupImporter {

    // MARK: - File index

    func readFileIndex(at root: URL, warnings: inout [String]) -> [BackupFileIndexEntry] {
        let url = root.appendingPathComponent("files.index.jsonl")
        guard FileManager.default.fileExists(atPath: url.path) else { return [] }
        guard let data = try? Data(contentsOf: url) else {
            warnings.append("无法读取文件索引，未恢复索引中的文件。")
            return []
        }
        let decoder = JSONDecoder()
        var out: [BackupFileIndexEntry] = []
        var count = 0, samples: [String] = []
        for (offset, line) in data.split(separator: 0x0A, omittingEmptySubsequences: false).enumerated() where !line.isEmpty {
            if let e = try? decoder.decode(BackupFileIndexEntry.self, from: Data(line)) {
                out.append(e)
            } else {
                count += 1
                if samples.count < 5 { samples.append(String(offset + 1)) }
            }
        }
        if count > 0 {
            let lines = samples.joined(separator: "、")
            warnings.append("文件索引有 \(count) 行格式错误，已跳过。行号示例：\(lines)。")
        }
        return out
    }

    // MARK: - Rollback

    func snapshotForRollback(category: BackupCategory, staging: URL) throws -> BackupRollbackSnapshot {
        var snap = BackupRollbackSnapshot(category: category)
        let fm = FileManager.default

        // Only directory-backed categories get a copy-aside. Chats is excluded
        // deliberately: snapshotting every session directory could mean copying
        // gigabytes to undo a merge that is itself idempotent.
        let liveDirs: [URL]
        switch category {
        case .sharedFiles: liveDirs = [AIChatViewModel.minisSharedPersistentDir]
        case .memory: liveDirs = [AIChatViewModel.minisMemoryPersistentDir]
        case .mcpServers: liveDirs = [MCPStore.syncFileURL.deletingLastPathComponent()]
        // [review B3] Providers had NO rollback at all. It is a single JSON
        // file rather than a directory, so it is snapshotted via a dedicated
        // file-level entry instead of the directory copy-aside used above.
        case .providers: liveDirs = []
        // Environment variables merge into the live store rather than
        // replacing a file, so there is nothing to snapshot.
        case .chats, .skills, .voiceCorrections, .environmentVariables:
            liveDirs = []
        }

        // File-backed categories: snapshot the single file.
        if category == .providers {
            let live = ProviderConfigStore.configFileURLForBackup
            if fm.fileExists(atPath: live.path) {
                let saved = staging.appendingPathComponent("providers-provider-config.json")
                try? fm.removeItem(at: saved)
                try fm.copyItem(at: live, to: saved)
                // [review I4] Record the live target in a sidecar. Directory
                // snapshots put a `.live-path` file INSIDE themselves, which a
                // plain file cannot do — so without this, reconcileAtLaunch
                // skipped the providers snapshot entirely and a crash mid
                // provider-restore left it unrecoverable.
                try? Data(live.path.utf8).write(
                    to: staging.appendingPathComponent(
                        "providers-provider-config.json"
                        + BackupRestoreJournal.fileSnapshotSidecarSuffix),
                    options: .atomic)
                snap.files.append((live: live, saved: saved))
            }
        }

        for live in liveDirs where fm.fileExists(atPath: live.path) {
            let saved = staging.appendingPathComponent(
                "\(category.rawValue)-\(live.lastPathComponent)", isDirectory: true)
            try? fm.removeItem(at: saved)
            try fm.copyItem(at: live, to: saved)
            // Record where this came from, so a launch-time reconcile after a
            // crash can restore it without re-deriving the mapping.
            try? Data(live.path.utf8).write(
                to: saved.appendingPathComponent(".live-path"), options: .atomic)
            snap.directories.append((live: live, saved: saved))
        }
        return snap
    }

    func rollback(_ snapshot: BackupRollbackSnapshot) throws {
        let fm = FileManager.default
        for pair in snapshot.directories {
            try fm.createDirectory(at: pair.live.deletingLastPathComponent(),
                                   withIntermediateDirectories: true)
            // Atomic swap rather than remove-then-copy: the old pair left the
            // user's directory deleted and not yet replaced if the process died
            // between the two steps — for shared files that is the entire
            // directory.
            try BackupRestoreJournal.atomicReplace(directory: pair.saved, onto: pair.live)
        }
        for pair in snapshot.files {
            _ = try? FileManager.default.replaceItemAt(pair.live, withItemAt: pair.saved)
        }
        // A file-level provider rollback only rewrites the JSON on disk; the
        // in-memory store still holds the merged config, so it must be reloaded
        // or the UI would keep showing state that is no longer persisted.
        if !snapshot.files.isEmpty {
            Task { @MainActor in await ProviderConfigStore.shared.reloadFromDisk() }
        }
        logger.info("[Restore] rolled back \(snapshot.category.rawValue) (\(snapshot.directories.count) dir(s))")
    }

    // MARK: - Dispatch

    func importCategory(_ category: BackupCategory,
                        root: URL,
                        fileIndex: [BackupFileIndexEntry],
                        options: Options) async throws -> CategoryReport {
        switch category {
        case .chats: return try await importChats(root: root, fileIndex: fileIndex, options: options)
        case .sharedFiles: return try importSharedFiles(root: root, fileIndex: fileIndex)
        case .skills: return try await importSkills(root: root, fileIndex: fileIndex)
        case .memory: return try await importMemory(root: root)
        case .providers:
            // Pass an immutable value snapshot across the actor hop.
            return try await importProviders(root: root)
        case .mcpServers: return try await importMCPServers(root: root)
        case .voiceCorrections: return try await importVoiceCorrections(root: root)
        case .environmentVariables:
            return try await importEnvironmentVariables(root: root)
        }
    }

    // MARK: - Chats

    private func importChats(root: URL, fileIndex: [BackupFileIndexEntry],
                             options: Options) async throws -> CategoryReport {
        var report = CategoryReport(category: BackupCategory.chats.rawValue)
        let store = ChatStore.shared
        let dataDir = root.appendingPathComponent("data", isDirectory: true)

        // Folders first: sessions carry a folderId, and applying the folder
        // beforehand means the reference resolves immediately.
        for env in readJSONL(dataDir, base: "folders", as: ChatFolder.self) {
            await store.applyRemoteFolder(env)
        }

        // Sessions before messages — restoreMessage requires the parent row.
        var restoredSessionIds: [String] = []
        var running = Set<String>()
        struct SessionRecord: Codable {
            let session: ChatSession
            let memoryEnabled: Bool
            let modelBinding: String?
        }
        for rec in readJSONL(dataDir, base: "sessions", as: SessionRecord.self) {
            let sid = rec.session.id
            // Refuse rather than silently skip: a running agent loop owns its
            // message list, and writing under it would scramble sort_order.
            if await store.isSessionRunning(sid) {
                running.insert(sid)
                report.skippedRunning += 1
                report.skipped += 1
                continue
            }
            await store.clearRestoreTombstone(sessionId: sid)
            let outcome = await store.restoreSession(rec.session,
                                                     memoryEnabled: rec.memoryEnabled,
                                                     modelBinding: rec.modelBinding)
            switch outcome {
            case .inserted: report.imported += 1; restoredSessionIds.append(sid)
            case .updated: report.updated += 1; restoredSessionIds.append(sid)
            case .skippedLocalNewer: report.localNewer += 1; report.skipped += 1; restoredSessionIds.append(sid)
            case .skippedNoParent: report.missingParent += 1; report.skipped += 1
            }
        }

        for msg in readJSONL(dataDir, base: "messages", as: RawMessage.self) {
            guard !running.contains(msg.sessionId) else { continue }
            guard let partsJson = encodeParts(msg.parts) else {
                report.unreadable += 1
                continue
            }
            let outcome = await store.restoreMessage(
                id: msg.id, sessionId: msg.sessionId, role: msg.role.rawValue,
                partsJson: partsJson, createdAt: msg.createdAt,
                tokenUsageJson: encodeTokenUsage(msg.tokenUsage), sortOrder: msg.sortOrder,
                reasoningContent: msg.reasoningContent,
                streamInterruptCount: msg.streamInterruptCount,
                updatedAt: msg.createdAt,
                // [T-token-attribution-snapshot] RawMessage decodes these
                // straight from the package; nil for older packages.
                modelId: msg.modelId, modelDisplayName: msg.modelDisplayName,
                providerType: msg.providerType,
                providerInstanceId: msg.providerInstanceId)
            switch outcome {
            case .inserted: report.imported += 1
            case .updated: report.updated += 1
            case .skippedLocalNewer: report.localNewer += 1; report.skipped += 1
            case .skippedNoParent: report.missingParent += 1; report.skipped += 1
            }
        }

        for marker in readJSONL(dataDir, base: "compact_markers", as: CompactMarker.self) {
            guard !running.contains(marker.sessionId) else { continue }
            switch await store.restoreCompactMarker(marker) {
            case .inserted: report.imported += 1
            case .updated: report.updated += 1
            case .skippedLocalNewer: report.localNewer += 1; report.skipped += 1
            case .skippedNoParent: report.missingParent += 1; report.skipped += 1
            }
        }

        // Session file trees: rebuild <sid>/ wholesale (§8.3).
        let files = try restoreFileTree(
            root: root, fileIndex: fileIndex.filter { entry in
                guard !running.isEmpty, entry.category == BackupCategory.chats.rawValue else { return true }
                let parts = entry.path.split(separator: "/", maxSplits: 2)
                return parts.count < 2 || !running.contains(String(parts[1]))
            }, category: .chats,
            destinationFor: { path in
                // "chats/<sid>/<rel…>" → Library/MinisChat/minis/<sid>/<rel…>
                let parts = path.split(separator: "/", maxSplits: 2).map(String.init)
                guard parts.count >= 3, parts[0] == "chats" else { return nil }
                return AIChatViewModel.minisPersistentBase
                    .appendingPathComponent(parts[1], isDirectory: true)
                    .appendingPathComponent(parts[2])
            })
        report.filesWritten = files.written
        report.bytesWritten = files.bytes
        report.missingBlobs = files.missingBlobs
        report.unsafePaths = files.rejected
        report.failedWrites = files.failed

        // §8.3: restored rows go through NORMAL dirty marking so the local sync
        // engine re-uploads them under this device's identity. They carry no
        // inbound sync state, and nothing here writes sync_pushed_records.
        for sid in restoredSessionIds {
            await store.markDirty(recordType: "Session", recordId: sid)
        }
        return report
    }

    // MARK: - Shared files

    private func importSharedFiles(root: URL, fileIndex: [BackupFileIndexEntry]) throws
        -> CategoryReport {
        var report = CategoryReport(category: BackupCategory.sharedFiles.rawValue)
        let base = AIChatViewModel.minisSharedPersistentDir
        let files = try restoreFileTree(
            root: root, fileIndex: fileIndex, category: .sharedFiles,
            destinationFor: { path in
                guard path.hasPrefix("shared/") else { return nil }
                return base.appendingPathComponent(String(path.dropFirst("shared/".count)))
            })
        report.filesWritten = files.written
        report.bytesWritten = files.bytes
        report.missingBlobs = files.missingBlobs
        report.unsafePaths = files.rejected
        report.failedWrites = files.failed
        // Per §3.2 no meta.db write is needed: every mount re-walks this
        // directory and re-registers rows, so the guest sees the files after the
        // next boot.
        return report
    }

    // MARK: - Skills

    private func importSkills(root: URL, fileIndex: [BackupFileIndexEntry]) async throws
        -> CategoryReport {
        var report = CategoryReport(category: BackupCategory.skills.rawValue)
        let dataDir = root.appendingPathComponent("data", isDirectory: true)

        struct SkillRecord: Codable {
            let id: String, name: String, description: String, version: String
            let isEnabled: Bool, installedAt: Date, updatedAt: Date, body: String
            let sourceURL: String?
        }
        for rec in readJSONL(dataDir, base: "skills", as: SkillRecord.self) {
            // importSkillFromSync preserves the id and applies its own LWW,
            // which is exactly Merge semantics; it also skips markDirty, so the
            // rescan below stages the changes instead.
            // [T-skill-restore-untitled] Pass the name the backup recorded.
            // It is only consulted if parsing rec.body fails to yield one —
            // a skill whose SKILL.md has malformed frontmatter would otherwise
            // restore as "Untitled Skill" despite the backup knowing better.
            let applied = await MainActor.run {
                SkillStore.shared.importSkillFromSync(
                    skillId: rec.id, content: rec.body, source: .file,
                    isEnabled: rec.isEnabled, installedAt: rec.installedAt,
                    updatedAt: rec.updatedAt, fallbackName: rec.name)
            }
            if applied { report.imported += 1 } else { report.skipped += 1 }
        }

        let files = try restoreFileTree(
            root: root, fileIndex: fileIndex, category: .skills,
            destinationFor: { path in
                let parts = path.split(separator: "/", maxSplits: 2).map(String.init)
                guard parts.count >= 3, parts[0] == "skills" else { return nil }
                return AIChatViewModel.minisSkillsPersistentDir
                    .appendingPathComponent(parts[1], isDirectory: true)
                    .appendingPathComponent(parts[2])
            })
        report.filesWritten = files.written
        report.bytesWritten = files.bytes
        report.missingBlobs = files.missingBlobs
        report.unsafePaths = files.rejected
        report.failedWrites = files.failed

        // [T-ios-skill-backup-fakefs] Make the restored bundled files visible
        // to the guest NOW. restoreFileTree only copies blobs into the App
        // Group directory; unlike SKILL.md (importSkillFromSync → syncToRootfs
        // → ensureFakefsMetadata) nothing above registered these paths in
        // iSH's meta.db. Shared Files can skip that because every mount
        // re-walks its directory (see importSharedFiles) — but a skill's
        // scripts have to run right after the restore, not after the next
        // cold start. Same per-file registration importFromArchive and the
        // GitHub importer do, batched per skill directory; idempotent, so
        // skills whose files already had rows are unaffected.
        if files.written > 0 {
            let restoredSkillIds = Set(fileIndex.lazy
                .filter { $0.category == BackupCategory.skills.rawValue }
                .compactMap { entry -> String? in
                    let parts = entry.path.split(separator: "/", maxSplits: 2).map(String.init)
                    guard parts.count >= 3, parts[0] == "skills" else { return nil }
                    return parts[1]
                })
            var registered = 0
            for skillId in restoredSkillIds.sorted() {
                let hostDir = AIChatViewModel.minisSkillsPersistentDir
                    .appendingPathComponent(skillId, isDirectory: true)
                guard FileManager.default.fileExists(atPath: hostDir.path) else { continue }
                registered += await ISHExecutionCoordinator.shared.registerFakefsMetadataRecursively(
                    for: hostDir,
                    linuxPrefix: "\(AIChatViewModel.minisSkillsLinuxDir)/\(skillId)")
            }
            logger.info("[Backup] skills: registered \(registered) meta.db entries for \(restoredSkillIds.count) restored skill dir(s)")
        }
        return report
    }

    // MARK: - Memory & Soul

    private func importMemory(root: URL) async throws -> CategoryReport {
        var report = CategoryReport(category: BackupCategory.memory.rawValue)
        let fm = FileManager.default
        let src = root.appendingPathComponent("data/memory", isDirectory: true)
        guard fm.fileExists(atPath: src.path) else { return report }
        let dst = AIChatViewModel.minisMemoryPersistentDir
        try fm.createDirectory(at: dst, withIntermediateDirectories: true)

        // Restore the user's PNG only as part of SOUL.md's field merge.
        // ZIP entry order and an orphan PNG cannot override a newer clear.
        for name in (try? fm.contentsOfDirectory(atPath: src.path)) ?? []
        where name.hasSuffix(".md")
            || name == SoulIconImage.sidecarName
            || name == SoulIconImage.userSidecarName {
            let from = src.appendingPathComponent(name)
            let to = dst.appendingPathComponent(name)

            if name == SoulIconImage.userSidecarName { continue }
            if name == "SOUL.md" {
                do {
                    let changed = try await MainActor.run { try SoulStore.restoreBackupSoul(from: from) }
                    if changed { report.imported += 1 } else { report.skipped += 1 }
                } catch {
                    report.unreadable += 1
                }
                continue
            }

            // Identical content is a skip, not an import.
            //
            // mtime cannot decide this: ZIP timestamps have 2-second
            // resolution and extraction does not preserve the original mtime
            // at all, so the package copy's date is meaningless. Restoring a
            // package onto the device that produced it was reporting all five
            // memory files as freshly "imported" — a report the user would
            // read as "5 files changed" when nothing did. These files are
            // small (a few KB), so hashing them is cheap and exact.
            if let localData = try? Data(contentsOf: to),
               let pkgData = try? Data(contentsOf: from),
               localData == pkgData {
                report.skipped += 1
                continue
            }
            try? fm.removeItem(at: to)
            do {
                try fm.copyItem(at: from, to: to)
                report.imported += 1
            } catch {
                report.unreadable += 1
            }
        }

        // SOUL.md is cached in memory; a raw file write leaves that cache stale
        // until something else refreshes it.
        await MainActor.run { SoulStore.refreshCache() }
        return report
    }

    // MARK: - Providers

    private func importProviders(root: URL) async throws -> CategoryReport {
        var report = CategoryReport(category: BackupCategory.providers.rawValue)
        let url = root.appendingPathComponent("data/provider_config.json")
        guard let data = try? Data(contentsOf: url) else { return report }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        guard let config = try? decoder.decode(ProviderConfig.self, from: data) else {
            report.unreadable += 1
            return report
        }
        // Check credentials before publishing a new provider configuration.
        // The actual key writer still validates mode, type, slot and readback.
        let sectionURL = root.appendingPathComponent("secrets.json")
        if FileManager.default.fileExists(atPath: sectionURL.path) {
            let section = try JSONDecoder().decode(BackupSecrets.self, from: Data(contentsOf: sectionURL))
            let owners = Set(config.instances.map(\.id))
            guard section.providers.allSatisfy({ owners.contains($0.instanceId) }) else {
                throw BackupProviderMerge.Conflict.invalidIdentity
            }
        }
        let merged = try await MainActor.run { try BackupProviderMerge.apply(config) }

        // [T-backup-thinking-rules] AFTER the instance merge, never before: a
        // rule's `instance_id` points at a ProviderInstance, so importing rules
        // first would attach them to instances that do not exist yet and they
        // would resolve to nothing, silently.
        //
        // Absent in packages written by older builds — that is not an error,
        // the file simply isn't there and `readJSONL` returns [].
        let rules = readJSONL(root.appendingPathComponent("data", isDirectory: true),
                              base: "thinking_rules", as: BackupThinkingRuleRecord.self)
        if !rules.isEmpty {
            let outcome = await Self.importThinkingRules(rules)
            report.imported += outcome.written
            report.skipped += outcome.skipped
        }

        // [T-subagent-own-store] Also after the instance merge: a definition's
        // modelGroupId points at a model group that the merge above may have
        // just restored. Absent in packages written before sub agents moved out
        // of provider_config.json — readJSONL returns [] and that is not an error.
        let agents = BackupProviderMerge.rewriteSubAgents(
            readJSONL(root.appendingPathComponent("data", isDirectory: true),
                      base: "sub_agents", as: BackupSubAgentRecord.self), merged.groupIdRewrites)
        if !agents.isEmpty {
            let outcome = await Self.importSubAgents(agents)
            report.imported += outcome.written
            report.skipped += outcome.skipped
        }

        // §3.3: credentials belong to this category and restore with it.
        // Absent for a "share copy" package, which is why nil is not an error.
        let credentials = try await BackupSecretsImporter.restoreForBackup(from: root)
        if let creds = credentials {
            report.apiKeysInBackup = creds.apiKeysInBackup
            report.apiKeysRestored = creds.apiKeysRestored
            report.apiKeysKept = creds.apiKeysKept
            report.apiKeysFailed = creds.apiKeysFailed
            report.unreadable += creds.apiKeysFailed
            report.credentialsRestored = creds.providersRestored
            report.credentialsKept = creds.providersSkippedExisting
                + creds.envVarsSkippedExisting + creds.mcpOAuthSkippedExisting
        }
        let counts = BackupProviderMerge.counts(merged, packageInstanceIds: config.instances.map(\.id),
                                                credentialsWritten: credentials?.providerIdsWritten ?? [])
        report.imported += counts.imported
        report.updated += counts.updated
        report.skipped += counts.skipped
        return report
    }

    /// [T-subagent-own-store] Merge restored sub agents into SubAgentStore.
    ///
    /// Delegates to `SubAgentRoster.merge`, the same function the iCloud
    /// hydrator uses, rather than writing a second merge. That gives the
    /// restore the same properties for free:
    ///   * a LOCAL definition with a newer `updatedAt` wins, so restoring an
    ///     older package cannot roll back an agent edited since;
    ///   * a package agent whose NAME collides with a local one collapses
    ///     deterministically instead of producing two entries the model cannot
    ///     tell apart;
    ///   * `normalize` still bounds the count and keeps the built-in first.
    ///
    /// Nothing is deleted — merge is a union, which is what the restore
    /// confirmation promises.
    @MainActor
    private static func importSubAgents(
        _ agents: [BackupSubAgentRecord]
    ) async -> (written: Int, skipped: Int) {
        let store = SubAgentStore.shared
        let before = store.subAgents
        let incoming = agents.map { r in
            SubAgentDefinition(
                id: r.id,
                name: r.name,
                description: r.subAgentDescription,
                instructions: r.instructions,
                modelGroupId: r.modelGroupId,
                // [T-subagent-thinking-override] Absent in a package written
                // before the field existed → nil → "not set".
                thinkingLevelOverride: r.thinkingLevelOverride
                    .flatMap { ThinkingLevel(rawValue: $0) },
                isBuiltIn: false,
                sortOrder: r.sortOrder,
                updatedAt: r.updatedAt
            )
        }
        let merged = SubAgentRoster.merge(local: before, remote: incoming) {
            logger.info("[Restore] sub agents: \($0)")
        }
        let beforeIds = Set(before.map(\.id))
        let written = merged.filter { !beforeIds.contains($0.id) }.count
        let skipped = max(0, agents.count - written)
        if merged != before {
            store.applyMergedFromSync(merged)
            // Push the restored roster to this device's peers, the same way a
            // local edit would.
            store.markAllDirty()
        }
        logger.info("[Restore] sub agents: \(written) applied, \(skipped) skipped (local newer or unchanged)")
        return (written, skipped)
    }

    /// [T-backup-thinking-rules] Merge restored thinking rules into the
    /// provider DB.
    ///
    /// Deliberately delegates to `upsertThinkingRuleFromInbound`, the same call
    /// the iCloud sync hydrator uses, rather than writing a second merge:
    ///   * conflict is resolved by id (`ON CONFLICT(id) DO UPDATE`);
    ///   * a LOCAL row with an equal-or-newer `updated_at` wins, so restoring
    ///     an older package cannot roll back a rule edited since;
    ///   * it hard-codes `is_builtin = 0`, so nothing arriving from a package
    ///     can ever masquerade as a built-in rule.
    ///
    /// Returns (written, skipped) so the caller reports what actually changed
    /// rather than counting every record in the file as an import — the same
    /// distinction [T-backup-provider-false-updated] restored for instances.
    @MainActor
    private static func importThinkingRules(
        _ rules: [BackupThinkingRuleRecord]
    ) async -> (written: Int, skipped: Int) {
        guard let db = ProviderConfigStore.shared.db else { return (0, 0) }
        var written = 0
        var skipped = 0
        for r in rules {
            let applied = await db.upsertThinkingRuleFromInbound(
                id: r.id,
                instanceId: r.instanceId,
                sortOrder: r.sortOrder,
                scopeKind: r.scopeKind,
                scopePattern: r.scopePattern,
                wireFormatJson: r.wireFormatJson,
                echoField: r.echoField,
                echoTiming: r.echoTiming,
                label: r.label,
                createdAt: r.createdAt.timeIntervalSince1970,
                updatedAt: r.updatedAt.timeIntervalSince1970
            )
            if applied { written += 1 } else { skipped += 1 }
        }
        // The resolver reads rules through a process-wide cache, so a restore
        // that only touched SQLite would not affect the next request until the
        // app restarted.
        await ProviderConfigStore.shared.reloadThinkingRuleCache()
        logger.info("[Restore] thinking rules: \(written) applied, \(skipped) skipped (local newer or unchanged)")
        return (written, skipped)
    }

    /// Union-by-id provider merge for iOS 16, where `CloudSyncEngine` (iOS 17+,
    /// CloudKit-backed) is unavailable.
    ///
    /// Deliberately conservative and additive: local wins for anything already
    /// present, backup-only items are appended, and every per-device pointer
    /// field is left alone. It does NOT reimplement the sync merger's
    /// Suffix restored model groups whose name is already taken locally.
    ///
    /// Returns the config unchanged when there is no collision — the suffix is
    /// a disambiguator, not a label for "this came from a backup", so a group
    /// that lands on a device without a same-named one keeps its original
    /// name. A group already present BY ID is skipped too: that is the same
    /// group coming home, not a duplicate.
    @MainActor
    static func disambiguateGroupNames(_ remote: ProviderConfig) -> ProviderConfig {
        let local = ProviderConfigStore.shared.config
        let localIds = Set(local.modelGroups.map(\.id))
        var takenNames = Set(local.modelGroups.map(\.name))
        guard !takenNames.isEmpty else { return remote }

        var copy = remote
        var renamed = 0
        for i in copy.modelGroups.indices {
            let group = copy.modelGroups[i]
            // Same id => the very same group, which merge will skip entirely.
            guard !localIds.contains(group.id) else { continue }
            guard takenNames.contains(group.name) else {
                takenNames.insert(group.name)
                continue
            }
            let base = AppLocalized("\(group.name) (from backup)")
            var candidate = base
            var n = 2
            while takenNames.contains(candidate) {
                candidate = "\(base) \(n)"
                n += 1
            }
            copy.modelGroups[i].name = candidate
            takenNames.insert(candidate)
            renamed += 1
        }
        if renamed > 0 {
            logger.info("[Restore] renamed \(renamed) model group(s) whose names collided with local ones")
        }
        return copy
    }

    /// model-entry overlay or tombstone reconciliation — those matter for
    /// device-to-device convergence, not for "put my backup back" — but it
    /// must never delete, which is the property that was broken.
    @MainActor
    static func mergeProviderConfigFallback(_ remote: ProviderConfig) {
        let store = ProviderConfigStore.shared
        var local = store.config

        // [T-backup-restore-order] Restore the BACKUP's order, then keep
        // local-only items after it.
        //
        // Appending backup items to the end preserved neither side's
        // arrangement: the provider list is drag-reorderable and its order
        // lives in the array itself (ProviderConfigDB writes the array index
        // into `sort_order`), so a restore used to leave the list looking
        // shuffled — the reported "恢复会把服务商、分组的排序全部打乱".
        //
        // Local wins on CONTENT for an id present on both sides (this path is
        // deliberately additive and never overwrites), but the package decides
        // POSITION for the items it carries.
        var instanceIds = Set(local.instances.map(\.id))
        var orderedInstances: [ProviderInstance] = []
        var placedInstances = Set<String>()
        for ri in remote.instances {
            if let existing = local.instances.first(where: { $0.id == ri.id }) {
                orderedInstances.append(existing)
            } else {
                orderedInstances.append(ri)
                instanceIds.insert(ri.id)
            }
            placedInstances.insert(ri.id)
        }
        for li in local.instances where !placedInstances.contains(li.id) {
            orderedInstances.append(li)
        }
        local.instances = orderedInstances
        var entryIds = Set(local.modelEntries.map(\.id))
        for entry in remote.modelEntries where !entryIds.contains(entry.id) {
            local.modelEntries.append(entry)
            entryIds.insert(entry.id)
        }
        // [T-backup-restore-order] Same ordering rule as instances above:
        // groups are drag-reorderable too, so the package decides the position
        // of what it carries and local-only groups follow.
        var orderedGroups: [ModelGroup] = []
        var placedGroups = Set<String>()
        for rg in remote.modelGroups {
            if let existing = local.modelGroups.first(where: { $0.id == rg.id }) {
                orderedGroups.append(existing)
            } else {
                orderedGroups.append(rg)
            }
            placedGroups.insert(rg.id)
        }
        for lg in local.modelGroups where !placedGroups.contains(lg.id) {
            orderedGroups.append(lg)
        }
        local.modelGroups = orderedGroups
        // agent-loop bindings are additive sets; per-device pointers
        // (defaultPrimaryGroupId, voice*/visionGroupId, sessionBindings,
        // sessionInferenceConfigs) are intentionally NOT touched.
        local.agentLoopModelEntryIds = Array(
            Set(local.agentLoopModelEntryIds).union(remote.agentLoopModelEntryIds))
        local.agentLoopGroupIds = Array(
            Set(local.agentLoopGroupIds).union(remote.agentLoopGroupIds))

        store.applyConfig(local)
        logger.info("[Restore] provider merge (iOS16 path): instances=\(local.instances.count) entries=\(local.modelEntries.count) groups=\(local.modelGroups.count)")
    }

    // MARK: - MCP servers

    private func importMCPServers(root: URL) async throws -> CategoryReport {
        var report = CategoryReport(category: BackupCategory.mcpServers.rawValue)
        let src = root.appendingPathComponent("data/mcp_servers.json")
        guard FileManager.default.fileExists(atPath: src.path) else { return report }
        let dst = MCPStore.syncFileURL
        try FileManager.default.createDirectory(at: dst.deletingLastPathComponent(),
                                                withIntermediateDirectories: true)
        try? FileManager.default.removeItem(at: dst)
        try FileManager.default.copyItem(at: src, to: dst)
        // The store caches servers in memory; scanExternalChanges reloads from
        // disk, stamps updatedAt and marks each changed server dirty.
        await MainActor.run { MCPStore.shared.scanExternalChanges() }
        report.imported = 1
        return report
    }

    // MARK: - Environment variables

    /// MERGE, never replace.
    ///
    /// Restoring must not cost the user variables this device already has —
    /// including ones created after the backup was taken. So an existing key is
    /// left exactly as it is (entry AND value), and only genuinely new keys are
    /// added. That also makes restoring the same package twice a no-op.
    ///
    /// Values arrive separately, via secrets.json under the credential policy,
    /// and only in an encrypted package. A variable restored without its value
    /// is created with an empty one: visible in the list, flagged by its own
    /// empty state, and waiting to be filled in — which is far better than the
    /// variable not existing at all and the user not knowing it is missing.
    private struct EnvironmentRecord: Decodable {
        var key: String
        var note: String?
        var enabled: Bool?
    }
    private struct EnvironmentSection: Decodable {
        var envVars: [BackupSecrets.EnvVarSecret]?
    }

    private func importEnvironmentVariables(root: URL) async throws -> CategoryReport {
        let src = root.appendingPathComponent("data/env_vars.json")
        guard FileManager.default.fileExists(atPath: src.path) else {
            return CategoryReport(category: BackupCategory.environmentVariables.rawValue)
        }
        let incoming = try JSONDecoder().decode([EnvironmentRecord].self, from: Data(contentsOf: src))
        let secretURL = root.appendingPathComponent("secrets.json")
        let fields: [BackupSecrets.EnvVarSecret]
        if FileManager.default.fileExists(atPath: secretURL.path) {
            fields = try JSONDecoder().decode(EnvironmentSection.self, from: Data(contentsOf: secretURL)).envVars ?? []
        } else { fields = [] }
        let byName = Dictionary(grouping: fields, by: { $0.name.uppercased() })
        let names = Dictionary(grouping: incoming, by: { $0.key.uppercased() })
        try Task.checkCancellation()
        return await MainActor.run {
            var report = CategoryReport(category: BackupCategory.environmentVariables.rawValue)
            for entry in incoming {
                if Task.isCancelled { report.failed = "恢复已中止，部分项目可能已写入。"; break }
                let key = entry.key.uppercased()
                guard names[key]?.count == 1, (byName[key]?.count ?? 0) <= 1,
                      entry.key.unicodeScalars.allSatisfy({ $0.isASCII }) else { report.unreadable += 1; continue }
                var value: String?
                if let encoded = byName[key]?.first?.value {
                    guard let data = Data(base64Encoded: encoded), let text = String(data: data, encoding: .utf8) else {
                        report.unreadable += 1; continue
                    }
                    value = text
                }
                switch EnvVarStore.shared.restoreMissingVariable(key: key, incoming: value,
                          note: entry.note ?? "", enabled: entry.enabled ?? true) {
                case .kept: report.skipped += 1
                case .added: report.imported += 1
                case .noValue: report.imported += 1; report.envWithoutValue += 1
                case .failed: report.unreadable += 1
                }
            }
            return report
        }
    }

    // MARK: - Voice corrections

    private func importVoiceCorrections(root: URL) async throws -> CategoryReport {
        var report = CategoryReport(category: BackupCategory.voiceCorrections.rawValue)
        let dataDir = root.appendingPathComponent("data", isDirectory: true)
        guard let db = VoiceCorrectionDB.shared else {
            report.failed = "voice-correction DB unavailable"
            return report
        }

        struct ConfusionRecord: Codable {
            let id: String, phoneticKey: String, variants: [String], correctedTerm: String
            let locale: String, frequency: Int, negativeFeedbackCount: Int
            let confidence: Double, lastSeen: Double, source: String
        }
        struct VocabularyRecord: Codable {
            let id: String, term: String, phoneticKey: String, locale: String
            let posTag: String?, frequency: Int, distinctDays: Int
            let backgroundRank: Int?, lastSeen: Double, source: String
        }

        // NOTE: the DB exposes only aggregate upserts (they BUMP frequency
        // rather than setting it), so counters are not restored verbatim —
        // a restored dictionary keeps its terms but its frequencies re-converge
        // through use. Faithful counter restore needs a set-exact API; recorded
        // as a known limitation rather than silently pretending otherwise.
        for rec in readJSONL(dataDir, base: "voice_correction", as: ConfusionRecord.self)
        where !rec.correctedTerm.isEmpty {
            await db.upsertConfusion(
                phoneticKey: rec.phoneticKey,
                originalVariant: rec.variants.first ?? rec.correctedTerm,
                correctedTerm: rec.correctedTerm, locale: rec.locale,
                contextSample: nil, asrProvider: "restore", source: rec.source)
            report.imported += 1
        }
        for rec in readJSONL(dataDir, base: "voice_correction", as: VocabularyRecord.self)
        where !rec.term.isEmpty {
            await db.upsertVocabulary(
                term: rec.term, phoneticKey: rec.phoneticKey, locale: rec.locale,
                posTag: rec.posTag, backgroundRank: rec.backgroundRank,
                occurrences: max(rec.frequency, 1),
                day: Self.dayKey(from: rec.lastSeen))
            report.imported += 1
        }
        return report
    }

    private static func dayKey(from epoch: Double) -> String {
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd"
        f.locale = Locale(identifier: "en_US_POSIX")
        return f.string(from: Date(timeIntervalSince1970: epoch))
    }

    // MARK: - Shared helpers

    /// The directory a category's restored files must stay inside.
    ///
    /// Single source of truth for the containment check below, kept next to it
    /// so a new category cannot be added with a destination mapping but no
    /// bound.
    func containmentRoot(for category: BackupCategory) -> URL {
        switch category {
        case .chats: return AIChatViewModel.minisPersistentBase
        case .sharedFiles: return AIChatViewModel.minisSharedPersistentDir
        case .skills: return AIChatViewModel.minisSkillsPersistentDir
        case .memory: return AIChatViewModel.minisMemoryPersistentDir
        case .providers, .mcpServers, .voiceCorrections, .environmentVariables:
            // These write single known files, not index-driven trees; give them
            // the app-group root so the check is still meaningful if one ever
            // starts using restoreFileTree.
            return AIChatViewModel.minisAppGroupRoot
        }
    }

    /// True when `url` really resolves inside `root`.
    ///
    /// Compares STANDARDIZED, SYMLINK-RESOLVED paths and requires a trailing
    /// separator on the prefix, so `/a/b-evil` is not accepted as being inside
    /// `/a/b`.
    ///
    /// The two steps are complementary and both are needed:
    ///   - `standardizedFileURL` is purely lexical — it collapses `.`, `..` and
    ///     redundant separators without touching the filesystem, and explicitly
    ///     does NOT resolve symlinks.
    ///   - `resolvingSymlinksInPath()` is the filesystem half. Without it a
    ///     symlink anywhere in the path (a parent component inside the root, or
    ///     the leaf itself) could point outside `root` while the lexical form
    ///     still looked contained. `minisAppGroupRoot`'s shared/skills/memory
    ///     are exposed to iOS Files via the FileProvider extension, so their
    ///     contents are not solely under this app's control.
    ///
    /// [T-ios-restore-symlink-containment] BOTH sides must be resolved, and
    /// resolving only one is worse than resolving neither. On iOS `/var` is a
    /// symlink to `/private/var`, and the container APIs
    /// (`containerURL(forSecurityApplicationGroupIdentifier:)`,
    /// `urls(for:.documentDirectory)`) hand back the UNRESOLVED `/var/…` form.
    /// Resolve just the target and it becomes `/private/var/…` while the base
    /// stays `/var/…`; the prefix test is then always false and every file in
    /// every category is rejected — i.e. restore silently stops working
    /// entirely. Resolving both keeps them in the same form.
    ///
    /// Note `resolvingSymlinksInPath()` leaves a non-existent trailing
    /// component untouched (it only resolves the portion that exists), so the
    /// normal case — writing a file that is not there yet — is unaffected.
    func isContained(_ url: URL, within root: URL) -> Bool {
        let base = root.standardizedFileURL.resolvingSymlinksInPath().path
        let target = url.standardizedFileURL.resolvingSymlinksInPath().path
        return target == base || target.hasPrefix(base.hasSuffix("/") ? base : base + "/")
    }

    /// Write a category's files back out of `blobs/` using the index.
    /// - Parameter containmentRootOverride: the root that destinations must
    ///   stay inside. Defaults to `containmentRoot(for:)`, i.e. the real
    ///   category directory — production never passes this. It exists so tests
    ///   can exercise the blob-accounting logic against a temp directory
    ///   WITHOUT weakening the [B1] path-traversal guard, which would otherwise
    ///   reject every test destination before the code under test is reached.
    ///   The guard still runs; only the root it enforces is injectable.
    func restoreFileTree(root: URL,
                         fileIndex: [BackupFileIndexEntry],
                         category: BackupCategory,
                         containmentRootOverride: URL? = nil,
                         destinationFor: (String) -> URL?)
        throws -> (written: Int, bytes: Int64, missingBlobs: Int, rejected: Int, failed: Int) {
        let fm = FileManager.default
        var written = 0
        var bytes: Int64 = 0
        var rejectedPaths = 0
        var failedWrites = 0
        var missingBlobs = 0

        for entry in fileIndex where entry.category == category.rawValue {
            // §3.4 tombstones carry no content by design — counted, not written.
            if entry.skipped != nil { continue }
            guard !entry.path.hasPrefix("/"), !entry.path.split(separator: "/").contains(".."),
                  let dest = destinationFor(entry.path) else { rejectedPaths += 1; continue }

            // [T-ios-backup-restore-path-traversal] `entry.path` comes from
            // files.index.jsonl INSIDE the package, which is attacker-controlled
            // whenever a user restores a file someone sent them — and this
            // feature exists to accept packages from AirDrop / Files / share
            // links. `URL.appendingPathComponent` does not standardize, and
            // `copyItem` lets the kernel resolve `..`, so a path like
            // "chats/<sid>/../../../evil" resolved to <sandbox>/Library/evil
            // and wrote attacker bytes outside the intended directory.
            //
            // Note the ZIP extractor's own traversal guard does NOT cover this:
            // the archive's entry names are all benign (`blobs/<xx>/<sha>`) and
            // the malicious path lives in the index CONTENT.
            //
            // Containment is checked on the standardized path, which is what
            // the filesystem will actually use.
            guard isContained(dest, within: containmentRootOverride ?? containmentRoot(for: category)) else {
                logger.error("[Restore] REJECTED path escaping its category root: \(entry.path)")
                rejectedPaths += 1
                continue
            }

            if entry.isDirectory == true {
                do { try fm.createDirectory(at: dest, withIntermediateDirectories: true) }
                catch { failedWrites += 1 }
                continue
            }
            guard let sha = entry.sha256, sha.utf8.count == 64,
                  sha.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) || (65...70).contains($0) })
                else { rejectedPaths += 1; continue }
            let blob = root.appendingPathComponent("blobs")
                .appendingPathComponent(String(sha.prefix(2)))
                .appendingPathComponent(sha)
            // [review S7] The index says this file is in the package, but its
            // content blob isn't there. The export is not a snapshot: a file
            // written between the index pass and the blob copy can be recorded
            // and then not stored. This used to `continue` silently — the file
            // simply never appeared and the restore still reported success,
            // which is the one outcome a backup tool must never produce.
            // Counted here and surfaced in the report instead.
            guard fm.fileExists(atPath: blob.path) else {
                logger.warning("[Restore] index references a blob that is not in the package: \(entry.path) sha=\(sha.prefix(12))")
                missingBlobs += 1
                continue
            }

            try? fm.createDirectory(at: dest.deletingLastPathComponent(),
                                    withIntermediateDirectories: true)
            do {
                // [review I2] Stage next to the destination and swap, rather
                // than removeItem-then-copyItem. That pair left the user's file
                // NON-EXISTENT for the whole duration of the copy, so a jetsam
                // kill or crash in that window deleted it permanently with
                // nothing written back. The window was entered once per file,
                // and `.chats` / `.skills` / `.voiceCorrections` take no
                // rollback snapshot (snapshotForRollback excludes them so a
                // merge doesn't have to copy gigabytes aside), so for those
                // categories launch reconcile had nothing to restore and the
                // deletion was simply final. Merge idempotency does not help a
                // file that was deleted and never rewritten.
                let staged = dest.deletingLastPathComponent()
                    .appendingPathComponent(".restore-\(UUID().uuidString).tmp")
                try? fm.removeItem(at: staged)
                try fm.copyItem(at: blob, to: staged)
                if fm.fileExists(atPath: dest.path) {
                    _ = try fm.replaceItemAt(dest, withItemAt: staged)
                } else {
                    try fm.moveItem(at: staged, to: dest)
                }
                written += 1
                bytes += entry.size
            } catch {
                failedWrites += 1
                logger.warning("[Restore] write failed \(entry.path): \(error.localizedDescription)")
            }
        }
        if rejectedPaths > 0 {
            logger.error("[Restore] \(rejectedPaths) path(s) in \(category.rawValue) were rejected for escaping their root")
        }
        if missingBlobs > 0 {
            logger.error("[Restore] \(category.rawValue): \(missingBlobs) file(s) referenced by the index are MISSING from the package")
        }
        return (written, bytes, missingBlobs, rejectedPaths, failedWrites)
    }

    /// Read every shard of a JSONL stream, unwrapping the `t`/`v`/`d` envelope.
    func readJSONL<T: Codable>(_ dir: URL, base: String, as type: T.Type) -> [T] {
        let fm = FileManager.default
        let names = ((try? fm.contentsOfDirectory(atPath: dir.path)) ?? [])
            .filter { $0 == "\(base).jsonl" || ($0.hasPrefix("\(base)-") && $0.hasSuffix(".jsonl")) }
            .sorted()

        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        var out: [T] = []
        for name in names {
            guard let data = try? Data(contentsOf: dir.appendingPathComponent(name)) else { continue }
            for line in data.split(separator: 0x0A) where !line.isEmpty {
                // Per-line tolerance (§2.2 rule 3): a record this build cannot
                // parse is skipped, and the rest of the file still imports.
                if let env = try? decoder.decode(BackupRecordEnvelope<T>.self, from: Data(line)) {
                    out.append(env.d)
                }
            }
        }
        return out
    }

    private func encodeParts(_ parts: [ContentPart]) -> String? {
        let e = JSONEncoder()
        e.dateEncodingStrategy = .iso8601
        guard let d = try? e.encode(parts) else { return nil }
        return String(data: d, encoding: .utf8)
    }

    private func encodeTokenUsage(_ usage: StoredTokenUsage?) -> String? {
        guard let usage else { return nil }
        let e = JSONEncoder()
        guard let d = try? e.encode(usage) else { return nil }
        return String(data: d, encoding: .utf8)
    }

    // MARK: - Store reloads (§8.1)

    func reloadStores(for categories: Set<BackupCategory>) async {
        if categories.contains(.skills) {
            await MainActor.run { SkillStore.shared.reload() }
        }
        if categories.contains(.chats) {
            // One batch signal is enough to refresh everything chat-related.
            await MainActor.run {
                NotificationCenter.default.post(name: .cloudSyncDidFetchChanges, object: nil)
            }
        }
    }
}

// Official backup-first merge, adapted for this branch’s credential and sync stores.
enum BackupProviderMerge {
    struct Outcome {
        var config: ProviderConfig
        /// Backup group id → the same-named local group id it merged into.
        var groupIdRewrites: [String: String] = [:]
        /// Backup instances this device did not have.
        var instancesAdded: Set<String> = []
        /// Instances already here whose content the backup really changed:
        /// their own fields, or one of their model entries (added, or its
        /// parameters / hidden state replaced). One the backup matched exactly
        /// is not in here.
        var instancesChanged: Set<String> = []
        /// Backup groups this device did not have (by id or by name).
        var groupsAdded = 0
        /// Groups already here whose content the backup changed, plus every
        /// same-name merge.
        var groupsChanged = 0
        var entriesAdded = 0
        var entriesUpdated = 0
    }

    /// What the restore page shows for the providers category.
    struct RestoreCounts: Equatable {
        var imported: Int
        var updated: Int
        var skipped: Int
    }

    /// [T-b01-restore-counts] The providers category's restore counts, by what
    /// really changed (same rule as Android `BackupProviderMerge.counts`). The
    /// unit is the package's instances: one not on this device is `imported`;
    /// one whose content the backup changed - its fields, one of its model
    /// entries, or a credential written over a different value
    /// (`credentialsWritten`) - is `updated`, once however many of those
    /// happened; one the backup matched exactly is `skipped` ("Already up to
    /// date"). Groups are counted on top: a restored group is `imported`, a
    /// changed or same-name-merged one `updated`; an unchanged group is not
    /// counted.
    ///
    /// The two false readings this sits between: restoring a package onto the
    /// device that produced it said "Updated 9" while changing nothing
    /// (93cad55ae), and after B01 every present instance was "skipped" even
    /// when the backup had rewritten it.
    static func counts(_ outcome: Outcome, packageInstanceIds: [String],
                       credentialsWritten: Set<String>) -> RestoreCounts {
        let pkg = Set(packageInstanceIds)
        let added = outcome.instancesAdded.intersection(pkg)
        let changed = outcome.instancesChanged.union(credentialsWritten).intersection(pkg).subtracting(added)
        return RestoreCounts(imported: added.count + outcome.groupsAdded,
                             updated: changed.count + outcome.groupsChanged,
                             skipped: pkg.count - added.count - changed.count)
    }

    private static func survivingRestore(_ local: [ProviderConfigTombstone], restoring ids: Set<String>) -> [ProviderConfigTombstone] {
        local.filter { !ids.contains($0.id) }
    }

    enum Conflict: LocalizedError {
        case invalidIdentity, persistence
        var errorDescription: String? {
            switch self {
            case .invalidIdentity: return "服务商标识重复、账号归属冲突或同一标识的服务器不同。未把密钥交给其他服务商。"
            case .persistence: return "服务商配置未能安全保存并读回，已停止该分类的凭据恢复。"
            }
        }
    }

    // No automatic reassignment of an existing credential to another service.
    static func validate(_ config: ProviderConfig) throws {
        func unique(_ ids: [String]) -> Bool {
            Set(ids).count == ids.count && !ids.contains(where: { $0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty })
        }
        guard unique(config.instances.map(\.id)), unique(config.modelEntries.map(\.id)),
              unique(config.modelGroups.map(\.id)) else { throw Conflict.invalidIdentity }
        let ids = Set(config.instances.map(\.id))
        var slots = Set<String>()
        for provider in config.instances where provider.providerType.isDomesticSubscription {
            try SubscriptionConfigurationStorage.validate(provider)
            for slot in provider.subscriptionAccountSlots {
                guard (slot == provider.id || !ids.contains(slot)), slots.insert(slot).inserted else { throw Conflict.invalidIdentity }
            }
        }
    }

    @MainActor
    static func apply(_ backup: ProviderConfig) throws -> Outcome {
        let store = ProviderConfigStore.shared
        let local = store.config
        try validate(local)
        try validate(backup)
        let byID = Dictionary(uniqueKeysWithValues: local.instances.map { ($0.id, $0) })
        for p in backup.instances {
            guard let existing = byID[p.id] else { continue }
            guard p.providerType == existing.providerType, p.credentialType == existing.credentialType,
                  p.unknownProviderTypeRaw == existing.unknownProviderTypeRaw,
                  (p.customBaseURL ?? "") == (existing.customBaseURL ?? "") else { throw Conflict.invalidIdentity }
        }
        let outcome = merge(local: local, backup: backup, now: Date())
        try validate(outcome.config)
        let expected = try JSONEncoder().encode(outcome.config)
        let priorRevision = store.configRevision
        store.applyConfig(outcome.config)
        do {
            let actual = try Data(contentsOf: ProviderConfigStore.configFileURLForBackup)
            guard store.configRevision != priorRevision,
                  let object = try JSONSerialization.jsonObject(with: actual) as? NSDictionary,
                  object.isEqual(try JSONSerialization.jsonObject(with: expected)) else { throw Conflict.persistence }
        } catch {
            store.applyConfig(local)
            throw Conflict.persistence
        }
        return outcome
    }

    static func merge(local: ProviderConfig, backup: ProviderConfig, now: Date) -> Outcome {
        var out = local
        var outcome = Outcome(config: local)

        // Tombstones: the package is the user's intent ([T-backup-restore-tombstone]).
        out.deletedInstances = survivingRestore(
            local.deletedInstances, restoring: Set(backup.instances.map(\.id)))
        out.deletedModelEntries = survivingRestore(
            local.deletedModelEntries, restoring: Set(backup.modelEntries.map(\.id)))

        // Instances.
        let localInstances = Dictionary(local.instances.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        var instances: [ProviderInstance] = []
        var placed = Set<String>()
        for bi in backup.instances where placed.insert(bi.id).inserted {
            guard let li = localInstances[bi.id] else {
                outcome.instancesAdded.insert(bi.id)
                instances.append(bi)
                continue
            }
            // [T-b01-restore-counts] The backup's fields under THIS device's
            // createdAt. The package writes dates as whole seconds, so taking
            // its createdAt made every instance created here (a Date() with a
            // fraction) read as changed, and the truncated value was then saved.
            // createdAt is not part of any sync comparison (v3 LWW uses the
            // row's updated_at), only a creation record.
            // Begin with this device's instance: older packages have no local
            // protocol/mask, check-in, failover or multi-account preferences.
            var merged = li
            merged.label = bi.label
            merged.isEnabled = bi.isEnabled
            merged.appendV1Suffix = bi.appendV1Suffix
            merged.imageEndpointMode = bi.imageEndpointMode
            merged.imageEndpointResolved = bi.imageEndpointResolved
            merged.customUserAgent = bi.customUserAgent
            merged.azureMode = bi.azureMode
            if let mode = bi.chatAPIFormatMode { merged.chatAPIFormatMode = mode }
            if li.providerType.isDomesticSubscription, let slots = bi.subscriptionAccountIds {
                let combined = union(li.subscriptionAccountSlots, slots)
                if combined != li.subscriptionAccountSlots { merged.subscriptionAccountIds = combined }
                if li.subscriptionActiveSlot == nil { merged.subscriptionActiveAccountId = bi.subscriptionActiveAccountId }
            }
            if merged != li { outcome.instancesChanged.insert(bi.id) }
            instances.append(merged)
        }
        for li in local.instances where placed.insert(li.id).inserted { instances.append(li) }
        out.instances = instances

        // Model entries.
        var entries = local.modelEntries
        var index: [String: Int] = [:]
        for (i, e) in entries.enumerated() where index[e.id] == nil { index[e.id] = i }
        for be in backup.modelEntries {
            if let i = index[be.id] {
                var e = entries[i]
                guard e.overrides != be.overrides || e.isHidden != be.isHidden else { continue }
                e.overrides = be.overrides
                e.isHidden = be.isHidden
                // A restore is a local edit: stamp it so the user-modified
                // merge of a peer takes it rather than its older value.
                e.userModifiedAt = now
                entries[i] = e
                outcome.entriesUpdated += 1
                outcome.instancesChanged.insert(e.providerInstanceId)
            } else {
                let e = be
                index[e.id] = entries.count
                entries.append(e)
                outcome.entriesAdded += 1
                // A model added to a provider already here changes it; one
                // arriving with a new provider is part of that arrival.
                if localInstances[e.providerInstanceId] != nil {
                    outcome.instancesChanged.insert(e.providerInstanceId)
                }
            }
        }
        out.modelEntries = entries

        // Groups. Each backup group lands on the local group with its id, or
        // else on the first local group with its name that no id match has
        // claimed (one-to-one, as on Android); that group keeps its id.
        let backupGroupIds = Set(backup.modelGroups.map(\.id))
        let localGroups = Dictionary(local.modelGroups.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        var claimed = backupGroupIds.filter { localGroups[$0] != nil }
        var rewrites: [String: String] = [:]
        var groups: [ModelGroup] = []
        var placedGroups = Set<String>()
        for bg in backup.modelGroups {
            var target = localGroups[bg.id]
            if target == nil, let byName = local.modelGroups.first(where: { $0.name == bg.name && !claimed.contains($0.id) }) {
                target = byName
                claimed.insert(byName.id)
                rewrites[bg.id] = byName.id
            }
            guard placedGroups.insert(target?.id ?? bg.id).inserted else { continue }
            var merged = bg
            if let target {
                if target.id != bg.id {
                    // The local id with every field of the backup's group.
                    merged = target
                    merged.name = bg.name
                    merged.memberEntryIds = bg.memberEntryIds
                    merged.strategy = bg.strategy
                    merged.fallbackStrategy = bg.fallbackStrategy
                    merged.defaultThinkingLevel = bg.defaultThinkingLevel
                    merged.contextLimitTokens = bg.contextLimitTokens
                    merged.lastContextLimitTokens = bg.lastContextLimitTokens
                    merged.addedMembers = bg.addedMembers
                    merged.removedMembers = bg.removedMembers
                }
                var seen = Set(merged.memberEntryIds)
                for m in target.memberEntryIds where seen.insert(m).inserted { merged.memberEntryIds.append(m) }
                merged.addedMembers.merge(target.addedMembers) { max($0, $1) }
                merged.removedMembers.merge(target.removedMembers) { max($0, $1) }
            }
            // Peers keep a member iff its last add is at or after its last
            // removal (per-member stamps, ProviderConfigDB inbound merge). A
            // member this list holds must not read as removed there.
            for m in merged.memberEntryIds {
                if let removed = merged.removedMembers[m], removed >= (merged.addedMembers[m] ?? .distantPast) {
                    merged.addedMembers[m] = max(now, removed)
                }
            }
            groups.append(merged)
            // A same-name merge always counts: the backup's group was folded
            // into this one even when its content matched.
            if let target {
                if merged != target { outcome.groupsChanged += 1 }
            } else {
                outcome.groupsAdded += 1
            }
        }
        for lg in local.modelGroups where placedGroups.insert(lg.id).inserted { groups.append(lg) }
        out.modelGroups = groups
        // A merged-away backup id is not restored, so a deletion this device
        // recorded for it stands; and no tombstone is written for it, since a
        // peer that still uses that id would apply it.
        out.deletedModelGroups = survivingRestore(
            local.deletedModelGroups, restoring: backupGroupIds.subtracting(rewrites.keys))

        // Agent loop: union, local order first.
        out.agentLoopModelEntryIds = union(local.agentLoopModelEntryIds, backup.agentLoopModelEntryIds)
        out.agentLoopGroupIds = union(local.agentLoopGroupIds.map { rewrites[$0] ?? $0 },
                                      backup.agentLoopGroupIds.map { rewrites[$0] ?? $0 })

        // Per-device pointers stay local. Only one that names a merged-away
        // backup id (a group this device does not have) is pointed at the
        // local group it merged into.
        func rw(_ id: String?) -> String? { id.map { rewrites[$0] ?? $0 } }
        out.defaultPrimaryGroupId = rw(local.defaultPrimaryGroupId)
        out.defaultSubGroupId = rw(local.defaultSubGroupId)
        out.voiceInputGroupId = rw(local.voiceInputGroupId)
        out.voiceOutputGroupId = rw(local.voiceOutputGroupId)
        out.visionGroupId = rw(local.visionGroupId)
        if !rewrites.isEmpty {
            func rwSource(_ s: SessionModelSource) -> SessionModelSource {
                if case .group(let gid, let resolved) = s, let new = rewrites[gid] {
                    return .group(groupId: new, resolvedEntryId: resolved)
                }
                return s
            }
            out.sessionBindings = local.sessionBindings.mapValues { b in
                var b = b
                b.primarySource = rwSource(b.primarySource)
                b.subModelSource = b.subModelSource.map(rwSource)
                return b
            }
        }

        outcome.config = out
        outcome.groupIdRewrites = rewrites
        return outcome
    }

    /// The package's sub-agent definitions name the backup's group ids; a
    /// backup group merged into a same-named local one is reached by the
    /// local id.
    static func rewriteSubAgents(_ records: [BackupSubAgentRecord],
                                 _ rewrites: [String: String]) -> [BackupSubAgentRecord] {
        guard !rewrites.isEmpty else { return records }
        return records.map { r in
            var r = r
            r.modelGroupId = r.modelGroupId.map { rewrites[$0] ?? $0 }
            return r
        }
    }

    private static func union(_ a: [String], _ b: [String]) -> [String] {
        var seen = Set<String>()
        return (a + b).filter { seen.insert($0).inserted }
    }
}
// END BackupProviderMerge
