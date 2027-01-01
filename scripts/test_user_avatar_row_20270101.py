#!/usr/bin/env python3
"""Narrow source contracts only: no UIKit render, SDK typecheck or device claim."""
from pathlib import Path
import hashlib, json, re, unittest
ROOT = Path(__file__).resolve().parents[1]
F = ROOT / 'scripts/fixtures/user_avatar_row_20270101.json'
ROW = 'src/ios/Views/Chat/ChatMessageViews.swift'
LIST = 'src/ios/Agent/MessageList/CollectionViewMessageListV3.swift'
sha = lambda s: hashlib.sha256(s.encode()).hexdigest()

def between(s, a, b):
    return s.split(a, 1)[1].split(b, 1)[0]

class UserAvatarRowContract(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.f = json.loads(F.read_text())
        cls.row = (ROOT / ROW).read_text()
        cls.lst = (ROOT / LIST).read_text()

    def test_exact_local_sources(self):
        for p, h in self.f['after_sha256'].items():
            self.assertEqual(sha((ROOT / p).read_text()), h, p)

    def test_bubble_content_search_attachments_and_menu_unchanged(self):
        content = between(self.row, '    private var userBubbleContent: some View {\n', '\n    }\n\n    private var userRow:')
        self.assertEqual(content, self.f['original_bubble_content'])
        for s in ['searchBody(userDisplayText)', 'UserAttachmentList(', 'QueuedAttachmentPreview(', 'onWithdraw()', 'onCopyScreenshot()', 'showDeleteFromConfirm = true', 'onCompact()']:
            self.assertIn(s, content)

    def test_no_avatar_keeps_original_stack_defaults(self):
        row = between(self.row, '    private var userRow: some View {', '    // MARK: Assistant Row')
        empty = between(row, 'if userIcon.isEmpty {', '} else {')
        self.assertIn('HStack {\n                    Spacer(minLength: 60)\n                    userBubbleContent', empty)
        self.assertNotIn('spacing:', empty)
        self.assertNotIn('UserAvatarView', empty)
        self.assertIn(self.f['original_row_tail'], row)

    def test_avatar_geometry_and_no_extra_identity(self):
        row = between(self.row, '    private var userRow: some View {', '    // MARK: Assistant Row')
        for s in ['Spacer(minLength: 24)', 'HStack(alignment: .bottom, spacing: 8)', 'UserAvatarView(icon: userIcon, size: 28, showsPlaceholder: true)']:
            self.assertIn(s, row)
        self.assertNotIn('userName', row)
        self.assertNotIn('userCall', row)
        self.assertEqual(60, 24 + 8 + 28)
        self.assertIn('@State private var userIcon: String = SoulStore.cachedMetadata.userIcon', self.row)

    def test_refresh_only_actual_user_icon_changes(self):
        sub = between(self.lst, '// 7a.', '// 7b.')
        for s in ['.soulMdChanged', '.map { _ in SoulStore.cachedMetadata.userIcon }', '.prepend(SoulStore.cachedMetadata.userIcon)', '.removeDuplicates()', '.dropFirst()', 'refreshUserAvatarRows()']:
            self.assertIn(s, sub)
        self.assertNotIn('reconfigureAllCells', sub)

    def test_index_key_and_cell_layers_with_anchor(self):
        refresh = between(self.lst, 'private func refreshUserAvatarRows() {', 'private func reconfigureAllCells()')
        for s in ['userBubbleHeightCache.removeAll()', '$0.role == .user && $0.agentCallback == nil', '.wholeMessage(let id)', 'performHostingHeightChange(preserveVisibleAnchor: true)', 'invalidateMemo(forKey: key)', 'invalidateHeight(at: ip.item, discardPrecalc: true)', 'snapshot.reconfigureItems(items)']:
            self.assertIn(s, refresh)
        self.assertEqual(refresh.count('clearCachedHeight()'), 2)
        for s in ['clearHeightCache()', 'reconfigureVisibleCells()', 'scrollToBottom', 'asyncAfter']:
            self.assertNotIn(s, refresh)

    def test_widths_unchanged_and_avatar_only_minimum(self):
        height = between(self.lst, 'static func measureUserBubbleHeight(', 'let font = UIFont.systemFont')
        self.assertIn('cvWidth - 32 /*cell*/ - 60 /*Spacer*/ - 28 /*bubble pad*/ - withdrawButtonWidth', height)
        self.assertIn('availableWidth: cvWidth - 32 /*cell*/ - 60 /*Spacer*/', height)
        self.assertIn('let avatarHeight: CGFloat = SoulStore.cachedMetadata.userIcon.isEmpty ? 0 : 28', height)
        self.assertIn('if avatarHeight > 0 { return max(attachH, avatarHeight + 8) + receiptHeight }', height)
        self.assertIn('(avatarHeight > 0 ? "|avatar" : "")', height)
        for width in [320, 390, 768]:
            for queued in [False, True]:
                original = width - 32 - 60 - 28 - (28 if queued else 0)
                avatar = width - 32 - 24 - 8 - 28 - 28 - (28 if queued else 0)
                self.assertEqual(original, avatar)
        self.assertEqual(max(0, 28 + 8), 36)
        self.assertEqual(max(70, 28 + 8), 70)

    def test_other_session_memos_distinguish_avatar_presence(self):
        content = between(self.lst, 'static func contentKey(', '/// Legacy 3-arg')
        self.assertIn('&& !SoulStore.cachedMetadata.userIcon.isEmpty ? ":avatar" : ""', content)
        self.assertIn('+ avatarSuffix', content)

    def test_retry_prefix_and_non_avatar_paths_unchanged(self):
        self.assertEqual(sha(self.lst.split('// 7a.', 1)[0]), self.f['list_prefix_sha256'])
        for a, b, h in self.f['protected_sections']:
            self.assertEqual(sha(between(self.row, a, b)), h)

if __name__ == '__main__':
    unittest.main(verbosity=2)
