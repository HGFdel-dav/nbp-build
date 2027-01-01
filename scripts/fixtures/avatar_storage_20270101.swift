// Avatar-only runtime fixtures. Compiled with unchanged production definitions.
// On Linux only UIKit image decoding is a labelled exact-fixture adapter.
final class AvatarNotificationCounter: @unchecked Sendable { var value = 0 }

@main
struct AvatarStorageFixture {
    @MainActor
    static func main() async throws {
        var checks: [[String: Any]] = []
        func check(_ name: String, _ passed: Bool, _ group: String = "Foundation") {
            checks.append(["name": name, "passed": passed, "group": group])
        }
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("avatar-storage-" + UUID().uuidString)
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }
        AIChatViewModel.minisMemoryPersistentDir = root.appendingPathComponent("live")
        try fm.createDirectory(at: AIChatViewModel.minisMemoryPersistentDir, withIntermediateDirectories: true)
        let iconField = SoulProfileField.userIcon
        check("normalize_empty_is_explicit_clear", iconField.normalized("") == "")
        for glyph in ["🙂", "🇯🇵", "👩🏽‍💻", "1️⃣"] {
            check("normalize_emoji_" + glyph, iconField.normalized("  " + glyph + "  ") == glyph)
        }
        for input in [" ", "a", "1", "#", "hello", "🙂🙂", "SOUL.icon.png", "SOUL.user-icon.png", "../file.png", "https://example.com/a.png", "data:image/png;base64,!!"] {
            check("reject_non_avatar_" + input, iconField.normalized(input) == nil)
        }
        let imageA = SoulIconImage.dataURI(fromPNG: pngA)
        let imageB = SoulIconImage.dataURI(fromPNG: pngB)
        check("fixture_image_normalized", iconField.normalized(imageA) == imageA, "fixture-only image adapter")
        check("reject_nonsquare_fixture", iconField.normalized(SoulIconImage.dataURI(fromPNG: pngWide)) == nil, "fixture-only image adapter")
        check("reject_over96_fixture", iconField.normalized(SoulIconImage.dataURI(fromPNG: pngLarge)) == nil, "fixture-only image adapter")
        let corrupted = Data([137, 80, 78, 71, 13, 10, 26, 10, 255])
        check("reject_bad_png_fixture", iconField.normalized(SoulIconImage.dataURI(fromPNG: corrupted)) == nil, "fixture-only image adapter")
        check("reject_overlong_image_before_decode", iconField.normalized("data:image/png;base64," + String(repeating: "A", count: SoulIconSource.maxStoredChars)) == nil)
        let legacy = "---\nname: \"Legacy\"\nstyle: \"\"\nlang: \"auto\"\n---\n\nold body\n"
        let old = SoulMDParser.parse(legacy)
        check("legacy_missing_field_no_clear", old.metadata.userIcon.isEmpty && old.metadata.profileRevisions.isEmpty)
        let blank = SoulMDParser.parse(legacy.replacingOccurrences(of: "style:", with: "user-icon: \"\"\nstyle:"))
        check("legacy_blank_no_clear", blank.metadata.profileRevisions.isEmpty)
        let clear = SoulMDParser.parse(legacy.replacingOccurrences(of: "style:", with: "user-icon-cleared: 20\nstyle:"))
        check("explicit_clear_parser", clear.metadata.userIcon.isEmpty && clear.metadata.profileRevisions[.userIcon] == 20)
        let crlf = SoulMDParser.parse(legacy.replacingOccurrences(of: "style:", with: "user-icon: \"🙂\"\nuser-icon-edited: 10\nstyle:").replacingOccurrences(of: "\n", with: "\r\n"))
        check("crlf_avatar_parser", crlf.metadata.userIcon == "🙂" && crlf.metadata.profileRevisions[.userIcon] == 10)
        for raw in ["-1", "0", "253402300800000000", "invalid"] {
            let parsed = SoulMDParser.parse(legacy.replacingOccurrences(of: "style:", with: "user-icon: \"🙂\"\nuser-icon-edited: " + raw + "\nstyle:"))
            check("invalid_revision_" + raw, parsed.metadata.userIcon == "🙂" && parsed.metadata.profileRevisions.isEmpty)
        }
        let invalid = SoulMDParser.parse(legacy.replacingOccurrences(of: "style:", with: "user-icon: \"bad-value\"\nuser-icon-edited: 999\nstyle:"))
        check("invalid_value_drops_revision_not_clear", invalid.metadata.userIcon.isEmpty && invalid.metadata.profileRevisions.isEmpty)
        check("untouched_schema_no_avatar_fields", !SoulMDParser.serialize(SoulFile(metadata: .default, body: "")).contains("user-icon"))
        let clearWire = SoulMDParser.serialize(clear)
        check("clear_serializer_has_tombstone", clearWire.contains("user-icon-cleared: 20") && !clearWire.contains("user-icon: \"\""))
        check("clear_roundtrip", SoulMDParser.parse(clearWire).metadata == clear.metadata)
        func metadata(_ value: String, _ revision: Int64?) -> SoulMetadata {
            var m = SoulMetadata.default
            m.userIcon = value
            m.profileRevisions[.userIcon] = revision
            return m
        }
        let cases: [(String, String, Int64?, String, Int64?, Bool, String, Int64?)] = [
            ("missing_newer_file_preserves_edit", "🙂", 10, "", nil, true, "🙂", 10),
            ("missing_preserves_clear", "", 20, "", nil, true, "", 20),
            ("stale_value_does_not_revive_clear", "", 20, "🙂", 10, true, "", 20),
            ("unversioned_value_does_not_revive_clear", "", 20, "🙂", nil, true, "", 20),
            ("newer_clear_wins_older_file", "🙂", 10, "", 20, false, "", 20),
            ("newer_edit_wins_older_file", "🙂", 10, "🐈", 30, false, "🐈", 30),
            ("older_clear_does_not_erase_edit", "🐈", 30, "", 20, true, "🐈", 30),
            ("equal_revision_clear_wins", "🙂", 20, "", 20, true, "", 20),
            ("equal_revision_value_cannot_revive_clear", "", 20, "🙂", 20, true, "", 20),
            ("unversioned_legacy_into_empty", "", nil, "🙂", nil, false, "🙂", nil),
            ("unversioned_legacy_newer_file", "🙂", nil, "🐈", nil, true, "🐈", nil),
            ("unversioned_legacy_older_file", "🙂", nil, "🐈", nil, false, "🙂", nil),
            ("versioned_clear_beats_legacy", "🙂", nil, "", 20, false, "", 20),
            ("unversioned_blank_never_erases_legacy", "🙂", nil, "", nil, true, "🙂", nil),
        ]
        for (name, value, revision, incomingValue, incomingRevision, preferIncoming, expected, expectedRevision) in cases {
            var m = metadata(value, revision)
            m.mergeProfile(from: metadata(incomingValue, incomingRevision), preferIncoming: preferIncoming)
            check(name, m.userIcon == expected && m.profileRevisions[.userIcon] == expectedRevision)
        }
        var editing = SoulMetadata.default
        editing.editProfile(.userIcon, value: "🙂")
        let firstRevision = editing.profileRevisions[.userIcon]!
        editing.editProfile(.userIcon, value: "")
        check("explicit_edit_revision_monotonic", firstRevision > 0 && editing.profileRevisions[.userIcon]! > firstRevision)
        let counter = AvatarNotificationCounter()
        let observer = NotificationCenter.default.addObserver(forName: .soulMdChanged, object: nil, queue: nil) { _ in counter.value += 1 }
        defer { NotificationCenter.default.removeObserver(observer) }
        var local = SoulFile(metadata: .default, body: "private personality")
        local.metadata.icon = "🦉"
        local.metadata.editProfile(.userIcon, value: "🙂")
        try SoulStore.save(local)
        check("save_readback_emoji", SoulStore.load()?.metadata.userIcon == "🙂")
        check("save_assistant_independent", SoulStore.load()?.metadata.icon == "🦉")
        check("save_updates_cache", SoulStore.cachedMetadata == SoulStore.load()?.metadata)
        check("save_posts_notification", counter.value == 1)
        let committed = try Data(contentsOf: SoulStore.fileURL)
        let committedTime = SoulStore.latestModification([SoulStore.fileURL])!
        var canceledDraft = local
        canceledDraft.metadata.editProfile(.userIcon, value: "🐈")
        check("uncommitted_draft_changes_only_memory", canceledDraft.metadata.userIcon == "🐈" && SoulStore.cachedMetadata.userIcon == "🙂")
        check("cancel_boundary_no_disk_or_clock_change", try Data(contentsOf: SoulStore.fileURL) == committed && SoulStore.latestModification([SoulStore.fileURL]) == committedTime)
        check("cancel_boundary_no_notification", counter.value == 1)
        var stale = local
        var remote = local
        remote.metadata.userIcon = ""
        remote.metadata.profileRevisions[.userIcon] = local.metadata.profileRevisions[.userIcon]! + 100
        remote.body = "remote assistant body"
        SoulStore.applyRemoteContent(SoulMDParser.serialize(remote), remoteUpdatedAt: committedTime.addingTimeInterval(5))
        stale.metadata.style = "new local style"
        try SoulStore.save(stale)
        check("stale_editor_preserves_synced_clear", SoulStore.cachedMetadata.userIcon.isEmpty && SoulStore.cachedMetadata.profileRevisions[.userIcon] == remote.metadata.profileRevisions[.userIcon])
        check("stale_editor_still_saves_assistant_style", SoulStore.cachedMetadata.style == "new local style")
        var imageFile = SoulStore.load()!
        imageFile.metadata.editProfile(.userIcon, value: imageA)
        try SoulStore.save(imageFile)
        check("image_bytes_in_independent_png", try Data(contentsOf: SoulStore.userIconFileURL) == pngA, "fixture-only image adapter")
        check("image_markdown_is_reference_not_base64", try String(contentsOf: SoulStore.fileURL, encoding: .utf8).contains("user-icon: \"SOUL.user-icon.png\"") && !String(contentsOf: SoulStore.fileURL, encoding: .utf8).contains(imageA), "fixture-only image adapter")
        check("image_load_and_cache_resolve", SoulStore.load()?.metadata.userIcon == imageA && SoulStore.cachedMetadata.userIcon == imageA, "fixture-only image adapter")
        let wire = SoulStore.serializedForWire(SoulStore.load()!)
        check("wire_has_inline_bytes_not_filename", wire.contains(imageA) && !wire.contains("SOUL.user-icon.png"), "fixture-only image adapter")
        let beforeEcho = counter.value
        let echoTime = SoulStore.latestModification([SoulStore.fileURL])!
        SoulStore.applyRemoteContent(wire, remoteUpdatedAt: echoTime.addingTimeInterval(5))
        check("sync_echo_no_notification_or_clock_change", counter.value == beforeEcho && SoulStore.latestModification([SoulStore.fileURL]) == echoTime)
        let promptA = SystemPromptBuilder.identitySection()
        var changedImage = SoulStore.load()!
        changedImage.metadata.editProfile(.userIcon, value: imageB)
        try SoulStore.save(changedImage)
        check("avatar_never_changes_prompt", SystemPromptBuilder.identitySection() == promptA && !promptA.contains("data:image") && !promptA.contains("user-icon"), "fixture-only image adapter")
        let backup = root.appendingPathComponent("backup")
        try fm.createDirectory(at: backup, withIntermediateDirectories: true)
        let backupSoul = backup.appendingPathComponent("SOUL.md")
        try Data(legacy.utf8).write(to: backupSoul)
        _ = try SoulStore.restoreBackupSoul(from: backupSoul)
        SoulStore.refreshCache()
        check("legacy_backup_keeps_avatar", SoulStore.cachedMetadata.userIcon == imageB, "fixture-only image adapter")
        var backed = SoulStore.load()!
        backed.metadata.userIcon = SoulIconImage.userSidecarName
        backed.metadata.profileRevisions[.userIcon] = SoulStore.cachedMetadata.profileRevisions[.userIcon]! + 100
        try Data(SoulMDParser.serialize(backed).utf8).write(to: backupSoul)
        try pngA.write(to: backup.appendingPathComponent(SoulIconImage.userSidecarName))
        _ = try SoulStore.restoreBackupSoul(from: backupSoul)
        check("backup_replaces_changed_png_with_same_filename", SoulStore.load()?.metadata.userIcon == imageA, "fixture-only image adapter")
        var cleared = SoulStore.load()!
        cleared.metadata.icon = imageB
        cleared.metadata.editProfile(.userIcon, value: "")
        try SoulStore.save(cleared)
        check("clear_deletes_only_user_png", try !fm.fileExists(atPath: SoulStore.userIconFileURL.path) && SoulStore.cachedMetadata.icon == imageB && Data(contentsOf: SoulStore.iconFileURL) == pngB)
        _ = try SoulStore.restoreBackupSoul(from: backupSoul)
        check("old_backup_cannot_revive_clear", SoulStore.load()?.metadata.userIcon == "" && !fm.fileExists(atPath: SoulStore.userIconFileURL.path))
        let current = SoulStore.load()!
        var newerAvatar = current
        newerAvatar.metadata.userIcon = "🐈"
        newerAvatar.metadata.profileRevisions[.userIcon] = current.metadata.profileRevisions[.userIcon]! + 50
        newerAvatar.body = "stale assistant body"
        // Use exactly representable timestamps: no nanosecond round-trip
        // ambiguity in Foundation's file-attribute Date bridge.
        let fixedClock = Date(timeIntervalSince1970: 1_800_000_000)
        for url in [SoulStore.fileURL, SoulStore.iconFileURL, SoulStore.userIconFileURL] where fm.fileExists(atPath: url.path) {
            try fm.setAttributes([.modificationDate: fixedClock], ofItemAtPath: url.path)
        }
        let nowTime = SoulStore.latestModification([SoulStore.fileURL])!
        SoulStore.applyRemoteContent(SoulMDParser.serialize(newerAvatar), remoteUpdatedAt: nowTime.addingTimeInterval(-30))
        check("older_remote_file_merges_newer_avatar", SoulStore.cachedMetadata.userIcon == "🐈")
        check("older_remote_file_keeps_assistant_body", SoulStore.load()?.body == current.body)
        check("older_remote_merge_keeps_lww_clock", SoulStore.latestModification([SoulStore.fileURL]) == nowTime)
        let beforeBad = SoulStore.load()!
        var bad = beforeBad
        bad.metadata.userIcon = "data:image/png;base64,!!"
        do { try SoulStore.save(bad); check("bad_save_throws", false) }
        catch { check("bad_save_throws", true) }
        check("bad_save_keeps_committed_value", SoulStore.load() == beforeBad)
        // Execute the actual exporter and importer functions, not an analog.
        let backupIO = AvatarBackupFixture()
        let package = root.appendingPathComponent("package")
        let dataDir = package.appendingPathComponent("data")
        var bothPictures = beforeBad
        bothPictures.metadata.icon = imageB
        bothPictures.metadata.editProfile(.userIcon, value: imageA)
        try SoulStore.save(bothPictures)
        try Data("do not export".utf8).write(to: AIChatViewModel.minisMemoryPersistentDir.appendingPathComponent("stray.png"))
        try Data("global".utf8).write(to: AIChatViewModel.minisMemoryPersistentDir.appendingPathComponent("GLOBAL.md"))
        let stats = try await backupIO.export(dataDir: dataDir)
        let packageMemory = dataDir.appendingPathComponent("memory")
        check("actual_export_counts_known_memory_files", stats.entries == 4)
        check("actual_export_user_png", try Data(contentsOf: packageMemory.appendingPathComponent(SoulIconImage.userSidecarName)) == pngA, "fixture-only image adapter")
        check("actual_export_assistant_png_independent", try Data(contentsOf: packageMemory.appendingPathComponent(SoulIconImage.sidecarName)) == pngB, "fixture-only image adapter")
        check("actual_export_excludes_stray_png", !fm.fileExists(atPath: packageMemory.appendingPathComponent("stray.png").path))
        let sameReport = try await backupIO.restore(root: package)
        check("actual_import_identical_skips", sameReport.imported == 0 && sameReport.unreadable == 0 && sameReport.skipped == 3)
        var packageClear = SoulStore.load()!
        packageClear.metadata.userIcon = ""
        packageClear.metadata.profileRevisions[.userIcon] = packageClear.metadata.profileRevisions[.userIcon]! + 100
        try Data(SoulMDParser.serialize(packageClear).utf8).write(to: packageMemory.appendingPathComponent("SOUL.md"))
        _ = try await backupIO.restore(root: package)
        check("actual_import_orphan_png_cannot_override_clear", SoulStore.cachedMetadata.userIcon == "" && !fm.fileExists(atPath: SoulStore.userIconFileURL.path))
        try Data(legacy.utf8).write(to: packageMemory.appendingPathComponent("SOUL.md"))
        _ = try await backupIO.restore(root: package)
        check("actual_legacy_import_keeps_clear_and_ignores_orphan", SoulStore.cachedMetadata.userIcon == "" && !fm.fileExists(atPath: SoulStore.userIconFileURL.path))
        // Restore the prior baseline for the malformed sidecar tests below.
        try Data(SoulMDParser.serialize(beforeBad).utf8).write(to: SoulStore.fileURL)
        SoulStore.refreshCache()
        var ref = beforeBad
        ref.metadata.userIcon = SoulIconImage.userSidecarName
        ref.metadata.profileRevisions[.userIcon] = 999
        try Data(SoulMDParser.serialize(ref).utf8).write(to: SoulStore.fileURL)
        try? fm.removeItem(at: SoulStore.userIconFileURL)
        check("missing_sidecar_no_tombstone", SoulStore.load()?.metadata.userIcon == "" && SoulStore.load()?.metadata.profileRevisions[.userIcon] == nil)
        try Data("broken image".utf8).write(to: SoulStore.userIconFileURL)
        check("damaged_sidecar_no_tombstone", SoulStore.load()?.metadata.userIcon == "" && SoulStore.load()?.metadata.profileRevisions[.userIcon] == nil)
        try fm.removeItem(at: SoulStore.userIconFileURL)
        let target = root.appendingPathComponent("outside.png")
        try pngA.write(to: target)
        try fm.createSymbolicLink(at: SoulStore.userIconFileURL, withDestinationURL: target)
        check("symlink_sidecar_not_read", SoulStore.load()?.metadata.userIcon == "" && SoulStore.load()?.metadata.profileRevisions[.userIcon] == nil)
        try fm.removeItem(at: SoulStore.userIconFileURL)
        try Data(repeating: 0, count: SoulIconSource.maxStoredChars + 1).write(to: SoulStore.userIconFileURL)
        check("oversize_sidecar_not_read", SoulStore.load()?.metadata.userIcon == "" && SoulStore.load()?.metadata.profileRevisions[.userIcon] == nil)
        try fm.removeItem(at: SoulStore.userIconFileURL)
        // A sidecar-looking wire value must not accidentally bind local bytes.
        try Data(SoulMDParser.serialize(beforeBad).utf8).write(to: SoulStore.fileURL)
        try pngB.write(to: SoulStore.userIconFileURL)
        SoulStore.applyRemoteContent(SoulMDParser.serialize(ref), remoteUpdatedAt: nowTime.addingTimeInterval(100))
        check("wire_reference_not_bound_to_local_png", SoulStore.cachedMetadata.userIcon == "🐈")
        // Force an actual Foundation write failure without mocking the file
        // manager: SOUL.md is temporarily a directory, while the PNG exists.
        let beforeFailureCache = SoulStore.cachedMetadata
        let beforeFailureNotifications = counter.value
        let savedMarkdown = try Data(contentsOf: SoulStore.fileURL)
        try fm.removeItem(at: SoulStore.fileURL)
        try fm.createDirectory(at: SoulStore.fileURL, withIntermediateDirectories: false)
        try pngB.write(to: SoulStore.userIconFileURL)
        var failedImage = SoulFile(metadata: beforeFailureCache, body: "must not commit")
        failedImage.metadata.editProfile(.userIcon, value: imageA)
        do { try SoulStore.save(failedImage); check("png_transaction_write_failure_throws", false) }
        catch { check("png_transaction_write_failure_throws", true) }
        check("png_transaction_rolls_back_previous_bytes", try Data(contentsOf: SoulStore.userIconFileURL) == pngB, "fixture-only image adapter")
        var failedClear = failedImage
        failedClear.metadata.editProfile(.userIcon, value: "")
        do { try SoulStore.save(failedClear); check("clear_transaction_write_failure_throws", false) }
        catch { check("clear_transaction_write_failure_throws", true) }
        check("failed_clear_keeps_previous_png", try Data(contentsOf: SoulStore.userIconFileURL) == pngB)
        check("failed_writes_do_not_publish_cache_or_notification", SoulStore.cachedMetadata == beforeFailureCache && counter.value == beforeFailureNotifications)
        try fm.removeItem(at: SoulStore.fileURL)
        try savedMarkdown.write(to: SoulStore.fileURL)
        SoulStore.refreshCache()
        let seedBefore = SoulStore.load()!
        let seedNotifications = counter.value
        let seedClock = SoulStore.latestModification([SoulStore.fileURL, SoulStore.iconFileURL, SoulStore.userIconFileURL])!
        SoulStore.applyRemoteContent(SoulStore.defaultContent, remoteUpdatedAt: seedClock.addingTimeInterval(500))
        check("original_exact_seed_does_not_replace_customized_file", SoulStore.load() == seedBefore)
        check("original_exact_seed_does_not_notify", counter.value == seedNotifications)
        // Whitespace variants were NOT blocked by the original exact-seed
        // policy. Avatar adaptation must not silently broaden that policy.
        SoulStore.applyRemoteContent(SoulStore.defaultContent + "\n  \n", remoteUpdatedAt: seedClock.addingTimeInterval(501))
        check("legacy_whitespace_seed_policy_unchanged", SoulStore.load()?.body.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == true && SoulStore.load()?.metadata.name == SoulMetadata.default.name)
        check("legacy_whitespace_seed_still_preserves_new_avatar_field", SoulStore.load()?.metadata.userIcon == seedBefore.metadata.userIcon && SoulStore.load()?.metadata.profileRevisions == seedBefore.metadata.profileRevisions)
        let failures = checks.filter { $0["passed"] as? Bool != true }.count
        let result: [String: Any] = ["checks": checks, "passed": checks.count - failures, "total": checks.count, "failed": failures, "image_validation": "Fixture adapter on Linux, not UIKit decode verification"]
        let output = try JSONSerialization.data(withJSONObject: result, options: [.prettyPrinted, .sortedKeys])
        print(String(data: output, encoding: .utf8)!)
    }
}
