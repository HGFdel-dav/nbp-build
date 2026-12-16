#!/usr/bin/env python3
"""Official upstream (OpenMinis 91901db / ios-v1.17-beta-build16) tool folding
port checks. Source checks run locally; Swift tests run on macOS CI with the
extracted upstream ToolFoldPlanner and ToolFoldKey blocks. No fake Swift.
"""
import json
import os
import shutil
import subprocess
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
INFRA = ROOT / 'src/ios/Agent/MessageList/MessageListInfrastructure.swift'
LIST = ROOT / 'src/ios/Agent/MessageList/CollectionViewMessageListV3.swift'
VM = ROOT / 'src/ios/Agent/Chat/AIChatViewModel.swift'
APP = ROOT / 'src/ios/MinisApp.swift'
CONTENT = ROOT / 'src/ios/Views/ContentView.swift'
CATALOG = ROOT / 'src/ios/Localizable.xcstrings'
OFFICIAL_TESTS = ROOT / 'scripts/fixtures/official_tool_fold_tests_91901db.swift'


class OfficialToolFoldingSource(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.infra = INFRA.read_text()
        cls.list = LIST.read_text()
        cls.vm = VM.read_text()
        cls.app = APP.read_text()
        cls.content = CONTENT.read_text()

    def test_upstream_planner_and_keys_present(self):
        self.assertIn('enum ToolFoldPlanner {', self.infra)
        self.assertIn('// END ToolFoldPlanner', self.infra)
        self.assertIn('// BEGIN ToolFoldKey', self.infra)
        self.assertIn('// END ToolFoldKey', self.infra)
        self.assertIn('static let minimumToolCount = 2', self.infra)
        self.assertIn('static let settingsKey = "chat.foldConsecutiveTools"', self.infra)
        self.assertIn('static let defaultValue = true', self.infra)
        self.assertIn('static let separatorMinimumLines = 2', self.infra)
        self.assertIn('case .info, .delegateTool, .questionCard:', self.infra)
        self.assertIn('return .barrier', self.infra)
        self.assertNotIn('enum ToolCallRunPolicy', self.infra + self.list)
        self.assertNotIn('struct ToolCallGroupRowView', self.list)

    def test_official_row_and_height_wiring(self):
        self.assertIn('struct ToolGroupRowView: View {', self.list)
        self.assertIn('static let rowHeight: CGFloat = 28', self.list)
        self.assertIn('Image(systemName: "chevron.right")', self.list)
        self.assertIn('.rotationEffect(.degrees(isExpanded ? 90 : 0))', self.list)
        self.assertIn('AppLocalizedFormat("Ran %lld tools", Int64(toolCount))', self.list)
        self.assertIn('AppLocalizedFormat("%lld failed", Int64(failedCount))', self.list)
        self.assertIn('AppLocalizedFormat("%lld cancelled", Int64(cancelledCount))', self.list)
        self.assertIn('Text(failedText).foregroundStyle(.red)', self.list)
        self.assertIn('NotificationCenter.default.post(name: .toolGroupToggled, object: firstBlockId)', self.list)
        self.assertIn('struct BridgedToolGroupV3: View {', self.list)
        self.assertEqual(self.list.count('ToolGroupRowView.rowHeight'), 2)
        self.assertIn('case .toolCallGroup(let mid, _): return mid', self.list)
        self.assertIn('case .toolCallGroup(let mid, _): return mid == messageId', self.list)

    def test_request_end_browse_hold_and_keep_row_when_expanded(self):
        self.assertIn('var toolFoldRunningMessageId: UUID?', self.vm)
        self.assertIn('var toolFoldSeparators: [UUID: Set<UUID>] = [:]', self.vm)
        self.assertIn('var toolFoldResumedFloor: [UUID: Int] = [:]', self.vm)
        self.assertIn('let toolFoldSeparatorSignal = PassthroughSubject<UUID, Never>()', self.vm)
        self.assertIn('noteToolFoldRequestStarting(messageId: runMsgId)', self.vm)
        self.assertIn('noteToolFoldRequestEnded(messageId: runMsgId, startBlockIds: foldRequestStartBlockIds)', self.vm)
        self.assertIn('ToolFoldPlanner.holdsBack(browsing: browsing,', self.list)
        self.assertIn('resnapshotIfToolFoldsChanged(caller: "toolFold-turnEnd")', self.list)
        self.assertIn('resnapshotIfToolFoldsChanged(caller: "toolFold-requestEnd")', self.list)
        self.assertIn('resnapshotIfToolFoldsChanged(caller: "toolFold-backToBottom")', self.list)
        self.assertIn('newItems.append(.toolCallGroup(message.id, run.firstBlockId))', self.list)
        self.assertIn('if expandedToolGroups.contains(run.key) {', self.list)
        self.assertIn('newItems.append(contentsOf: run.memberIds.map { .assistantBlock(message.id, $0) })', self.list)
        self.assertIn('toggleToolGroup(firstBlockId: firstBlockId)', self.list)
        cleanup = self.vm.split('private func handleUserCancelledCleanup() {', 1)[1].split('\n    }', 1)[0]
        self.assertIn('defer {', cleanup)
        self.assertLess(cleanup.index('toolFoldCleanupSignal.send((stoppedSession, last.id))'), cleanup.index('block.toolStatus = .cancelled'))
        self.assertIn('toolFoldCleanupSignal.send((foldLoopSession, runMsgId))', self.vm)
        self.assertIn('self.vm === vm, vm.sessionId == stopped.0', self.list)
        self.assertIn('resnapshotIfToolFoldsChanged(caller: "toolFold-cancelCleanup")', self.list)
        # Rendering-only: snapshot builder must not mutate message blocks or persistence.
        seg = self.list[self.list.index('let blocks = message.displayBlocks'):self.list.index('// Only emit a footer cell')]
        for forbidden in ('message.blocks.remove', 'agentHistory', 'ChatStore.shared'):
            self.assertNotIn(forbidden, seg)

    def test_default_on_migration_and_localizations(self):
        self.assertIn('UserDefaults.standard.register(defaults: [ToolFoldPlanner.settingsKey: ToolFoldPlanner.defaultValue])', self.app)
        self.assertIn('appearance.collapseConsecutiveTools', self.app)
        self.assertIn('@AppStorage(ToolFoldPlanner.settingsKey) private var collapseConsecutiveToolCalls: Bool = ToolFoldPlanner.defaultValue', self.content)
        self.assertIn('Toggle(AppLocalized("Fold Consecutive Tool Calls"), isOn: $collapseConsecutiveToolCalls)', self.content)
        self.assertIn('name: .messageListNeedsResnapshot', self.content)
        self.assertIn('.onChange(of: collapseConsecutiveToolCalls)', self.content)
        expected = {
            'Ran %lld tools': '已执行 %lld 个工具',
            '%lld failed': '%lld 个失败',
            '%lld cancelled': '%lld 个已取消',
            'Fold Consecutive Tool Calls': '折叠连续的工具调用',
            'Shows each tool call': '显示每次工具调用',
            'Hides the tool calls': '收起工具调用',
        }
        found = {}
        with CATALOG.open() as f:
            for line in f:
                for key in expected:
                    marker = '    "' + key + '" : '
                    if line.startswith(marker):
                        obj = json.loads(line[len(marker):].rstrip().rstrip(','))
                        found[key] = obj['localizations']['zh-Hans']['stringUnit']['value']
        self.assertEqual(found, expected)


class OfficialToolFoldingRealSwift(unittest.TestCase):
    def test_upstream_planner_matrix_in_swift(self):
        swift = shutil.which('swiftc')
        if not swift:
            if os.environ.get('V64R_REQUIRE_SWIFT') == '1':
                self.fail('V64R_REQUIRE_SWIFT=1 set, but swiftc unavailable')
            self.skipTest('swiftc unavailable; CI runs V64R_REQUIRE_SWIFT=1')
        infra = INFRA.read_text()
        planner = infra[infra.index('enum ToolFoldPlanner {'):infra.index('// END ToolFoldPlanner')]
        key_block = infra[infra.index('// BEGIN ToolFoldKey'):infra.index('// END ToolFoldKey')]
        harness = 'import Foundation\n' + planner + '\n' + key_block + '\n' + OFFICIAL_TESTS.read_text()
        with tempfile.TemporaryDirectory(prefix='toolfold-official-') as tmp:
            src = Path(tmp) / 'main.swift'
            exe = Path(tmp) / 'toolfold'
            src.write_text(harness)
            for version in ('5', '6'):
                built = subprocess.run([swift, '-swift-version', version, str(src), '-o', str(exe)],
                                       capture_output=True, text=True, timeout=120)
                self.assertEqual(built.returncode, 0, built.stderr)
                ran = subprocess.run([str(exe)], capture_output=True, text=True, timeout=60)
                self.assertEqual(ran.returncode, 0, ran.stdout + ran.stderr)
                self.assertIn('OFFICIAL_TOOL_FOLD_PLANNER_PASS', ran.stdout)


if __name__ == '__main__':
    unittest.main(verbosity=2)
