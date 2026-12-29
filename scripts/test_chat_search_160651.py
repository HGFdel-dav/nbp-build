#!/usr/bin/env python3
"""Source-contract tests for [T-115-chat-search]: in-chat search + jump.

Flow: AIChatView magnifier -> current-session snapshot + pure occurrence engine
(approved selective official 1.16 contract; --contract legacy reproduces the
three retired SQLite/snippet wiring assertions verbatim) -> onSelect -> deferred
sheet onDismiss -> unchanged V3 nonce-gated scroll and flash.

Hard constraints:
- The jump is applied ONLY after the sheet fully dismisses (onDismiss), so
  the list is visible before it scrolls.
- No changes to streaming, layout or compaction paths.
"""
import argparse
import subprocess
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
BASELINE = '46c1180a5f6aa7b0a8ecc6a440794bd26251b367'
parser = argparse.ArgumentParser(description=__doc__)
parser.add_argument('--contract', choices=('official116', 'legacy'), default='official116',
                    help='legacy retains all original wiring assertions and is expected to fail on the approved port')
args, remaining = parser.parse_known_args()
V3 = (ROOT / 'src/ios/Agent/MessageList/CollectionViewMessageListV3.swift').read_text()
SEARCH = (ROOT / 'src/ios/Views/Chat/ChatSearchView.swift').read_text()
CHAT = (ROOT / 'src/ios/Views/Chat/AIChatView.swift').read_text()
ENGINE = (ROOT / 'src/ios/Agent/Chat/ChatSearchEngine.swift').read_text()


def official_contract(test):
    # Same source gates as the official-port bad-variant harness, not a second
    # weaker token list. Retired checks remain runnable under --contract legacy.
    import test_official_chat_search_port_20261213 as port
    sources = {key: (ROOT / path).read_text() for key, path in port.FILES.items()}
    for label, ok in port.guards(sources).items():
        with test.subTest(contract=label):
            test.assertTrue(ok, label)
    for path in ('src/ios/Views/Chat/AIChatView.swift',
                 'src/ios/Agent/MessageList/CollectionViewMessageListV3.swift',
                 'src/ios/Agent/Chat/ChatStore.swift'):
        old = subprocess.check_output(['git', 'show', BASELINE + ':' + path], cwd=ROOT)
        actual = (ROOT / path).read_bytes()
        if path == port.FILES['chat']:
            for bad in (actual + b'// unrelated\n', old,
                        actual.replace(b'guard menuOwnsTakeover else', b'guard true else', 1),
                        actual.replace(b'if vm.browserTakeoverActive { vm.resumeFromBrowserTakeover() }', b'vm.browserTakeoverActive = false', 1)):
                with test.assertRaises(AssertionError):
                    port.before_browser_menu(bad)
            actual = port.before_browser_menu(actual)
        if path.endswith('CollectionViewMessageListV3.swift'):
            # Undo ONLY the two independently locked 428 layers (tool-details
            # display + receipt rendering), then require byte equality to 426.
            import hashlib, json, tempfile
            from test_completion_projection_20261215 import project_completion428
            after_receipt = project_completion428(path, actual.decode()).encode()
            patch = ''.join(json.loads((ROOT / 'scripts/fixtures/receipt428-v3.json').read_text())).encode()
            test.assertEqual(hashlib.sha256(patch).hexdigest(), '11597cecae2c9c0e6c85dc76cc492eee9d9badd37a000af5b55f410f5a563526')
            test.assertEqual(hashlib.sha256(old).hexdigest(), 'f273fba099eafadc2a53a3d3a36bdf6e7a867156d78fef15025e0659220f61b8')
            with tempfile.TemporaryDirectory() as tmp:
                f = Path(tmp) / path
                f.parent.mkdir(parents=True)
                f.write_bytes(old)
                subprocess.run(['git', 'apply', '-'], input=patch, cwd=tmp, check=True)
                test.assertEqual(f.read_bytes(), after_receipt, path + ' unapproved receipt/details delta')
                subprocess.run(['git', 'apply', '--reverse', '-'], input=patch, cwd=tmp, check=True)
                actual = f.read_bytes()
        if path.endswith('ChatStore.swift'):
            # 433 only adds the official user_ask history classifier here.
            # Strip exactly that pinned change, then keep the original 426-byte identity check.
            from test_completion_projection_20261215 import fixture433, undo_layer
            from test_completion_projection_20261215 import project_build438_chat
            actual = project_build438_chat(path,actual.decode()).encode()
            row = fixture433()['files'][path]
            projected = undo_layer(path, actual.decode(), row, 'completion433', check_file=True).encode()
            test.assertEqual(projected, old, path + ' has unapproved changes outside the 433 fixture')
            # Prove the projection does not bless nearby or extra edits.
            after, before = row['hunks'][0]
            bad = actual.decode().replace(after, after + '\\n// unapproved change\\n', 1)
            with test.assertRaises(AssertionError):
                undo_layer(path, bad, row, 'completion433', check_file=True)
            continue
        test.assertEqual(actual, old, path + ' must remain byte-identical')


class ChatSearchViewSource(unittest.TestCase):
    """[T-115-chat-search] The search sheet."""

    def test_sheet_exists_and_contract(self):
        self.assertIn('struct ChatSearchView: View', SEARCH)
        self.assertIn('let onSelect: (MessageSearchJump) -> Void', SEARCH)
        self.assertIn('TextField(AppLocalized("Search current chat…"), text: $query)', SEARCH)
        if args.contract == 'official116':
            self.assertIn('Button(AppLocalized("Done")) {\n                        isActive = false\n                        invalidateSearch()\n                        dismiss()', SEARCH)
            return
        self.assertIn('Button(AppLocalized("Done")) { dismiss() }', SEARCH)

    def test_uses_existing_store_search_only(self):
        if args.contract == 'official116':
            official_contract(self)
            self.assertIn('loadMessages(sessionId: request.sessionId)', SEARCH)
            self.assertNotIn('searchMessages(', SEARCH)
            self.assertIn('static let perUnitLimit = 200', ENGINE)
            self.assertIn('static let totalLimit = 2000', ENGINE)
            return
        # Reuses ChatStore.searchMessages (SQLite LIKE + snippet) — no new
        # query engine, scoped to the current session.
        self.assertIn('await ChatStore.shared.searchMessages(', SEARCH)
        self.assertIn('sessionIds: sid.map { [$0] }', SEARCH)
        self.assertIn('keywords: keywords', SEARCH)
        self.assertIn('limit: 50', SEARCH)

    def test_result_maps_to_uuid_jump(self):
        if args.contract == 'official116':
            self.assertIn('canJump ? message.id : nil', SEARCH)
            self.assertIn('canJump: false', SEARCH)
            self.assertIn('guard let messageId = hit.messageId else { return }', SEARCH)
            self.assertIn('.disabled(hit.messageId == nil)', SEARCH)
            self.assertIn('MessageSearchJump(messageId: messageId, nonce: Int.random', SEARCH)
            self.assertNotIn('UUID(uuidString: r.messageId)', SEARCH)
            return
        self.assertIn('UUID(uuidString: r.messageId)', SEARCH)
        self.assertIn('MessageSearchJump(\n                    messageId: hit.id', SEARCH)
        self.assertIn('nonce: Int.random', SEARCH)


class MessageSearchJumpSource(unittest.TestCase):
    """[T-115-chat-search] The jump type."""

    def test_jump_type_equatable_with_nonce(self):
        self.assertIn('struct MessageSearchJump: Equatable {', V3)
        self.assertIn('let messageId: UUID', V3)
        self.assertIn('let nonce: Int', V3)
        self.assertIn('nonce-gated', V3)


class MessageListJumpSource(unittest.TestCase):
    """[T-115-chat-search] List-side consumption."""

    def test_representable_carries_jump(self):
        self.assertIn('var searchJump: MessageSearchJump? = nil', V3)

    def test_update_consumes_nonce_gated(self):
        # Only a NEW nonce fires a jump; re-renders with the same request are
        # no-ops (so the list never re-scrolls on unrelated updates).
        self.assertIn('if let jump = searchJump, jump != coord.lastHandledSearchJump {', V3)
        self.assertIn('coord.lastHandledSearchJump = jump', V3)
        self.assertIn('coord.handleSearchJump(jump)', V3)

    def test_coordinator_has_handler_and_state(self):
        self.assertIn('var lastHandledSearchJump: MessageSearchJump? = nil', V3)
        self.assertIn('func handleSearchJump(_ jump: MessageSearchJump)', V3)

    def test_handler_scrolls_and_flashes(self):
        jump = V3.split('func handleSearchJump(_ jump: MessageSearchJump)',1)[1].split('func scrollToLastItem',1)[0]
        self.assertIn('jump.match.key.messageId == jump.messageId', jump)
        self.assertIn('cv.scrollToItem(at: ip, at: .centeredVertically, animated: false)', jump)
        self.assertIn('self.lastHandledSearchJump == jump', jump)
        self.assertIn('self.searchRect(jump, in: root)', jump)
        self.assertIn('self.searchPaint.current = jump', jump)
        self.assertIn('self.dataSource?.itemIdentifier(for: path) == jump.item', jump)
        self.assertIn('0x5EAC', V3)          # flash overlay tag
        self.assertIn('systemYellow.withAlphaComponent(0.28)', V3)

    def test_handler_miss_is_graceful(self):
        jump = V3.split('func handleSearchJump(_ jump: MessageSearchJump)',1)[1].split('func scrollToLastItem',1)[0]
        self.assertLess(jump.index('let ip = ds.indexPath(for: jump.item) else { return }'), jump.index('cv.scrollToItem('))
        self.assertIn('self.vm?.sessionId == jump.sessionId',jump)
        self.assertEqual(jump.count('ChatSearchLink.allowed(jump.sessionId)'),2)
        self.assertIn('!cv.isDragging else { return }',jump)


class ChatViewIntegrationSource(unittest.TestCase):
    """[T-115-chat-search] AIChatView wiring."""

    def test_state_and_toolbar_button(self):
        self.assertIn('@State private var showChatSearch = false', CHAT)
        self.assertIn('@State private var chatSearchJump: MessageSearchJump? = nil', CHAT)
        self.assertIn('@State private var pendingSearchJump: MessageSearchJump? = nil', CHAT)
        self.assertIn('Image(systemName: "magnifyingglass")', CHAT)

    def test_jump_applied_only_on_dismiss(self):
        # The ONLY place chatSearchJump is written must be the sheet's
        # onDismiss block; the sheet body may only set pendingSearchJump.
        self.assertIn('.sheet(isPresented: $showChatSearch, onDismiss: {', CHAT)
        self.assertIn('chatSearchJump = j', CHAT)
        self.assertIn('pendingSearchJump = jump', CHAT)
        # Negative: the sheet itself must not apply the jump directly.
        sheet_body_zone = CHAT.split('.sheet(isPresented: $showChatSearch', 1)[1]
        sheet_body_zone = sheet_body_zone.split('.sheet(isPresented: $showTokenUsage)', 1)[0]
        self.assertNotIn('chatSearchJump = jump', sheet_body_zone)

    def test_list_instantiation_wires_jump(self):
        self.assertIn('searchJump: chatSearchJump', CHAT)

    def test_toolbar_host_opened_by_search_callback(self):
        self.assertIn('onSearch: {', CHAT)
        self.assertIn('showChatSearch = true', CHAT)
        self.assertIn('let onSearch: () -> Void', CHAT)


if __name__ == '__main__':
    print('SEARCH CONTRACT:', args.contract, '; source only, not Swift runtime', flush=True)
    unittest.main(argv=[str(__file__)] + remaining, verbosity=2)
