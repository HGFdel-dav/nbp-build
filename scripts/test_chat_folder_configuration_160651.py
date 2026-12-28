#!/usr/bin/env python3
"""Source + extracted SQLite contracts only; no Swift build, app or device run."""
from pathlib import Path
import json
import re
import sqlite3
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[1]
STORE = (ROOT / "src/ios/Agent/Chat/ChatStore.swift").read_text()
VIEW = (ROOT / "src/ios/Views/ContentView.swift").read_text()
SYNC = (ROOT / "src/ios/Agent/Sync/V2/SyncedTypes.swift").read_text()
DDL = re.search(r"CREATE TABLE IF NOT EXISTS folders \([\s\S]*?\n            \)", STORE)[0]
UPDATE = re.search(r'let sql = "(UPDATE folders SET configuration_json[^"\n]+)"', STORE)[1]
REMOTE = re.search(r'INSERT INTO folders \(id, name, icon, color, origin, sort_index, pinned_at,[\s\S]*?updated_at = excluded.updated_at', STORE)[0]
EDITOR = VIEW.split("private struct ChatFolderSettingsSheet: View {", 1)[1].split("/// A pending \"move sessions", 1)[0]
SAVE = STORE.split("func saveFolderConfiguration(", 1)[1].split("/// Create a folder", 1)[0]


class SourceContracts(unittest.TestCase):
    def test_backward_compatible_defaults(self):
        for text in ("var configuration: ChatFolderConfiguration?", "configuration: ChatFolderConfiguration? = nil",
                     "var skillDefaults: [String: Bool] = [:]", "var soulPrompt: String? = nil",
                     "var memoryPolicy: ChatFolderMemoryPolicy = .global", "var readsGlobalMemory: Bool = false",
                     "guard let json else { return .default }"):
            self.assertIn(text, STORE)
        self.assertEqual(STORE.count("try values.decodeIfPresent("), 6)
        self.assertIn('soulMode = try values.decodeIfPresent(String.self, forKey: .soulMode)', STORE)
        self.assertIn('column: "configuration_json", definition: "TEXT"', STORE)
        self.assertLess(STORE.index("CREATE TABLE IF NOT EXISTS folders ("), STORE.index('column: "configuration_json"'))

    def test_save_checks_and_no_runtime_side_effects(self):
        for text in ("guard current == expected", "SoulStore.isOverLimit(body)", "throw ChatFolderConfigurationError.soulTooLong",
                     "sqlite3_step(stmt) == SQLITE_DONE", "sqlite3_changes(db) == 1", "throw ChatFolderConfigurationError.conflict",
                     "sqlite3_bind_text(stmt", "sqlite3_destructor_type.self"):
            self.assertIn(text, SAVE)
        for text in ("markDirty(", "updated_at =", "setSessionOverride(", "SoulStore.save("):
            self.assertNotIn(text, SAVE)
        folder_sync = SYNC.split("struct SyncedFolder:", 1)[1].split("enum SyncedTypesBootstrap", 1)[0]
        self.assertNotIn("configuration", folder_sync)

    def test_editor_is_draft_only_and_honest(self):
        for text in ("SkillStore.shared", "skills.skills", "skillSelection(skill.id)", ".tag(-1)", ".tag(1)", ".tag(0)",
                     "draft.skillDefaults.removeValue(forKey: id)", "SoulStore.bodyTokenLimit", "SoulStore.tokenCount(",
                     'Button("取消") { dismiss() }', "expected: original", "catch {", "failure = error.localizedDescription",
                     "仅在本机保存分组配置", "候选功能，需独立测试", "不等于安全沙箱或隔离保证"):
            self.assertIn(text, EDITOR)
        self.assertEqual(EDITOR.count("saveFolderConfiguration("), 1)
        for text in ("AIChatViewModel", "setEnabled(", "setSessionOverride(", "SoulStore.save(", "UserDefaults", ".onChange("):
            self.assertNotIn(text, EDITOR)
        self.assertIn(".sheet(item: $folderToConfigure)", VIEW)
        self.assertIn("folderToConfigure = folder", VIEW)

    def test_runtime_context_is_bounded_and_decode_errors_propagate(self):
        resolver = STORE.split("func resolveFolderRuntimeContext(", 1)[1].split("private func folderConfigurationJSON", 1)[0]
        self.assertIn("for sessionId: String", resolver)
        self.assertIn("for _ in 0..<16", resolver)
        self.assertIn("visited.insert(cursor).inserted", resolver)
        self.assertIn("let session = getSession(cursor)", resolver)
        self.assertLess(resolver.index("session.parentSessionId"), resolver.index("session.folderId"))
        self.assertIn("cursor = parentId", resolver)
        self.assertIn("throw ChatFolderConfigurationError.invalidSessionHierarchy", resolver)
        self.assertIn("try getFolderConfiguration(folderId)", resolver)
        self.assertIn("catch ChatFolderConfigurationError.missingFolder", resolver)
        self.assertEqual(resolver.count("catch"), 1)
        self.assertNotIn("try?", resolver)

    def test_draft_folder_is_forwarded_before_run(self):
        chat = (ROOT / "src/ios/Views/Chat/AIChatView.swift").read_text()
        self.assertIn("draft.initialFolderId = initialFolderId", chat)
        self.assertIn("CachedViewModel(sessionId: sessionId, initialFolderId: initialFolderId)", chat)
        self.assertEqual(VIEW.count("initialFolderId: initialFolderId(forDraft: id)"), 2)
        draft_lookup = VIEW.split("private func initialFolderId(forDraft", 1)[1].split("/// UI bookkeeping", 1)[0]
        self.assertIn("Self.isNewSessionId(id)", draft_lookup)
        self.assertIn("pending.draftId == id", draft_lookup)
        self.assertIn(".disabled(draft.memoryPolicy != .folder)", EDITOR)
        self.assertNotIn(".disabled(true)", EDITOR)


class SQLiteContracts(unittest.TestCase):
    def setUp(self):
        self.db = sqlite3.connect(":memory:")
        self.db.execute(DDL)
        self.db.execute("INSERT INTO folders(id,name,created_at,updated_at) VALUES ('a','Work',1,2),('b','Work',1,2)")
        self.value = json.dumps({"skillDefaults": {"x": False}, "soulPrompt": "test", "memoryPolicy": "folder", "readsGlobalMemory": False})

    def tearDown(self):
        self.db.close()

    def test_defaults_and_old_database_migration(self):
        self.assertEqual(self.db.execute("SELECT configuration_json FROM folders").fetchall(), [(None,), (None,)])
        old = sqlite3.connect(":memory:")
        self.addCleanup(old.close)
        old.execute(DDL.replace("configuration_json TEXT,", ""))
        for _ in range(2):
            if "configuration_json" not in [row[1] for row in old.execute("PRAGMA table_info(folders)")]:
                old.execute("ALTER TABLE folders ADD COLUMN configuration_json TEXT")
        self.assertEqual([row[1] for row in old.execute("PRAGMA table_info(folders)")].count("configuration_json"), 1)

    def test_uuid_scoping_and_same_named_folders(self):
        self.assertEqual(self.db.execute(UPDATE, (self.value, "a", None)).rowcount, 1)
        self.assertEqual(self.db.execute("SELECT configuration_json FROM folders WHERE id='b'").fetchone(), (None,))
        self.assertEqual(self.db.execute("SELECT updated_at FROM folders WHERE id='a'").fetchone(), (2,))

    def test_stale_snapshot_and_deleted_folder_cannot_save(self):
        self.db.execute(UPDATE, (self.value, "a", None))
        self.assertEqual(self.db.execute(UPDATE, ("{}", "a", None)).rowcount, 0)
        self.assertEqual(self.db.execute(UPDATE, ("{}", "a", self.value)).rowcount, 1)
        self.db.execute("DELETE FROM folders WHERE id='a'")
        self.assertEqual(self.db.execute(UPDATE, (self.value, "a", "{}")).rowcount, 0)

    def test_commit_survives_database_reopen(self):
        # Only test-owned tempfile storage is touched; no app/user database.
        with tempfile.TemporaryDirectory() as directory:
            path = Path(directory) / "chat.db"
            db = sqlite3.connect(path)
            db.execute(DDL)
            db.execute("INSERT INTO folders(id,name,created_at,updated_at) VALUES ('a','Work',1,2)")
            db.execute(UPDATE, (self.value, "a", None))
            db.commit()
            db.close()
            reopened = sqlite3.connect(path)
            try:
                self.assertEqual(reopened.execute("SELECT configuration_json FROM folders WHERE id='a'").fetchone(), (self.value,))
            finally:
                reopened.close()

    def test_remote_rename_preserves_local_configuration(self):
        self.db.execute(UPDATE, (self.value, "a", None))
        self.db.execute(REMOTE, ("a", "Renamed", None, None, "manual", 0, None, "desc", 1, 9))
        self.assertEqual(self.db.execute("SELECT name,configuration_json FROM folders WHERE id='a'").fetchone(), ("Renamed", self.value))


class FilingOriginSQL(unittest.TestCase):
    """Run candidate SQL against an old, synthetic database, never app data."""
    def setUp(self):
        self.db = sqlite3.connect(':memory:')
        self.addCleanup(self.db.close)
        self.q = self.db.execute
        self.db.executescript("""
            CREATE TABLE sessions(id TEXT PRIMARY KEY, title, model_id, category, created_at, updated_at,
                 source, last_synced_at, remote_origin_device_id, pinned_at, folder_id TEXT,
                 parent_session_id, parent_tool_use_id, preview_text, preview_sort_order,
                 memory_enabled, model_binding);
            CREATE TABLE messages(session_id, role, parts_json, part_flags, sort_order);
            CREATE TABLE folders(id TEXT PRIMARY KEY);
            INSERT INTO folders VALUES ('a'),('b');
            INSERT INTO sessions(id,folder_id) VALUES ('legacy','a'),('chat',NULL),('other','b');
        """)
        self.assertIn('addColumnIfMissing(table: "sessions", column: "folder_source", definition: "TEXT")', STORE)
        self.q('ALTER TABLE sessions ADD COLUMN folder_source TEXT')
        def statement(method):
            body = STORE.split('func '+method+'(', 1)[1].split('\n    }', 1)[0]
            return re.search(r'"(UPDATE sessions SET folder_id = [^"]+)"', body)[1]
        self.auto, self.move, self.undo, self.clear = map(statement, (
            'setFolderIfUnfiled', 'setFolder', 'removeAutomaticFiling', 'dissolveFolder'))

    def row(self, sid='chat'):
        return self.q('SELECT folder_id,folder_source FROM sessions WHERE id=?', (sid,)).fetchone()

    def test_initial_folder_is_manual_and_only_if_unfiled(self):
        body = STORE.split('func setInitialFolderIfUnfiled(', 1)[1].split('\n    }', 1)[0]
        initial = re.search(r'"(UPDATE sessions SET folder_id = [^"]+)"', body)[1]

        self.assertEqual(self.q(initial, ('gone', 'chat')).rowcount, 0)
        self.assertEqual(self.row(), (None, None))
        self.assertEqual(self.q(initial, ('a', 'chat')).rowcount, 1)
        self.assertEqual(self.row(), ('a', 'manual'))
        self.assertEqual(self.q(self.undo, ('chat', 'a')).rowcount, 0)
        self.assertEqual(self.row(), ('a', 'manual'))

        for sid, source in (('chat', 'manual'), ('legacy', None)):
            self.assertEqual(self.q(initial, ('b', sid)).rowcount, 0)
            self.assertEqual(self.row(sid), ('a', source))

    def test_old_and_missing_are_not_automatic(self):
        self.assertEqual(self.row('legacy'), ('a', None))
        self.assertEqual(self.q(self.undo, ('legacy','a')).rowcount, 0)
        self.assertEqual(self.q(self.auto, ('gone','chat')).rowcount, 0)
        self.assertEqual(self.q(self.auto, ('a','gone')).rowcount, 0)
        self.assertEqual(self.row(), (None, None))

    def test_manual_in_same_or_another_group_wins(self):
        self.assertEqual(self.q(self.auto, ('a','chat')).rowcount, 1)
        self.assertEqual(self.row(), ('a','auto'))
        for target in ('a','b'):
            self.q(self.move, (target, 'chat'))
            self.assertEqual(self.q(self.undo, ('chat','a')).rowcount, 0)
            self.assertEqual(self.q(self.auto, ('a','chat')).rowcount, 0)
            self.assertEqual(self.row(), (target,'manual'))
        self.q(self.move, (None,'chat'))
        self.assertEqual(self.row(), (None,None))

    def test_undo_bound_to_row_group_and_role(self):
        self.q(self.auto, ('a','chat'))
        self.assertEqual(self.q(self.undo, ('chat','b')).rowcount, 0)
        self.q("UPDATE sessions SET parent_session_id='parent' WHERE id='chat'")
        self.assertEqual(self.q(self.undo, ('chat','a')).rowcount, 0)
        self.q("UPDATE sessions SET parent_session_id=NULL WHERE id='chat'")
        self.assertEqual(self.q(self.undo, ('chat','a')).rowcount, 1)
        self.assertEqual(self.q(self.undo, ('chat','a')).rowcount, 0)
        self.assertEqual(self.row(), (None,None))
        self.assertEqual(self.row('other'), ('b',None))
        self.q(self.auto, ('b','chat'))
        self.q(self.clear, ('b',))
        self.assertEqual(self.row(), (None,None))
        self.assertEqual(self.row('other'), (None,None))

    def test_same_column_indexes_in_both_list_routes_and_detail(self):
        self.q(self.auto, ('a','chat'))
        self.q("UPDATE sessions SET preview_text='hello',preview_sort_order=17 WHERE id='chat'")
        raw = STORE.split('func sessionListSQL(', 1)[1].split('"""', 2)[1]
        sql = raw.replace(r'\(asstMask)', '3').replace(r'\(userMask)', '1')
        for where, args in [('',()), (' WHERE s.id = ?',('chat',))]:
            rows = {x[0]:x for x in self.q(sql.replace(r'\(whereClause)',where), args)}
            self.assertEqual(rows['chat'][14:], ('a', None, None,'hello',17,'auto'))
        detail = STORE.split('func getSession(_ id: String)',1)[1].split('let sql = "',1)[1].split('"',1)[0]
        self.assertEqual(self.q(detail,('chat',)).fetchone()[8:], ('a',None,None,'auto'))

    def test_remote_update_invalidates_only_on_membership_change(self):
        sql = STORE.split('func mergeRemoteSession(',1)[1].split('let sql = remoteHasFolderField',1)[1].split('"',2)[1]
        self.q(self.move, ('a','chat'))
        for folder, origin in [('a','manual'),('b',None),(None,None)]:
            self.assertEqual(self.q(sql,('name','cat',5,1,None,None,folder,'chat')).rowcount,1)
            self.assertEqual(self.row(),(folder,origin))
        self.assertEqual(self.row('other'), ('b',None))

    def test_backup_parameter_order_and_unknown_legacy_origin(self):
        block = STORE.split('func restoreSession(',1)[1]
        update, insert = re.findall(r'let sql = """(.*?)"""',block,re.S)[:2]
        self.q(insert, ('restored','R','cat','model',1,2,1,None,None,'b',None,None,'auto'))
        self.assertEqual(self.row('restored'), ('b','auto'))
        self.q(update, ('S','cat','model',3,1,None,None,'a',None,None,None,'restored'))
        self.assertEqual(self.row('restored'), ('a',None))
        self.assertEqual(self.q(self.undo, ('restored','a')).rowcount, 0)
        self.assertEqual(self.row('legacy'), ('a',None))


    def test_internal_drag_compare_and_move(self):
        move = STORE.split('func moveSidebarChat(',1)[1].split('let sql = "',1)[1].split('"',1)[0]
        for before in (None,'a','b'):
            for snapshot in (None,'a','b'):
                for target in (None,'a','b','gone'):
                    for parent in (None,'parent'):
                        for origin in ('manual','auto',None):
                            initial = (before, origin if before else None)
                            self.q("UPDATE sessions SET folder_id=?,folder_source=?,parent_session_id=? WHERE id='chat'", initial+(parent,))
                            should_move = parent is None and before == snapshot and target != before and target != 'gone'
                            changed = self.q(move,('chat',snapshot,target)).rowcount
                            self.assertEqual(changed,int(should_move))
                            wanted = (target,'manual' if target else None) if should_move else initial
                            self.assertEqual(self.row(),wanted)
                            self.assertEqual(self.row('legacy'),('a',None))
        self.assertEqual(self.q(move,('deleted',None,'a')).rowcount,0)

    def test_examples_rank_after_exclusion_and_can_hide_titles(self):
        selected = ('other','legacy','chat')
        rows = [(f'{f}{i}',f,str(i),'auto',i,None) for f in ['a','b'] for i in range(1,16)]
        rows.extend([('manual','a','manual first','manual',0,None),
                     ('child','b','hidden','manual',123,'parent'),('locked','b','hidden','manual',999,None),
                     ('empty','a','   ','manual',123,None),('untitled','b',None,None,100,None)])
        self.db.executemany('INSERT INTO sessions(id,folder_id,title,folder_source,updated_at,parent_session_id) VALUES (?,?,?,?,?,?)',rows)
        raw = STORE.split('func recentFilingExamples(',1)[1].split('"""',2)[1]
        excluded = selected + ('locked',)
        sql = raw.replace(r'\(omit)', 'AND id NOT IN (' + ','.join('?' for _ in excluded) + ')')
        hits = self.q(sql, (1,)+excluded+(12,)).fetchall()
        self.assertEqual(len(hits),24)
        self.assertEqual([r[2] for r in hits[:3]], ['manual first','15','14'])
        self.assertEqual([r[2] for r in hits[12:14]], ['15','14'])
        self.assertTrue(all(r[4]==15 and r[1] not in excluded for r in hits))
        self.assertEqual([r[2] for r in self.q(sql,(0,)+excluded+(1,))],['',''])


if __name__ == "__main__":
    unittest.main(verbosity=2)
