#!/usr/bin/env python3
"""Official upstream (OpenMinis 91901db / ios-v1.17-beta-build16) tool folding
port checks. Source checks run locally; Swift tests run on macOS CI with the
extracted upstream ToolFoldPlanner and ToolFoldKey blocks. No fake Swift.
"""
import hashlib
import json
import os
import re
import shutil
import subprocess
import tempfile
import textwrap
import unittest
from pathlib import Path
from unittest import mock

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


# Provenance: OpenMinis 91901db ToolFoldPlannerTests.swift, SHA256
# ce032236eb787ca7712135b22837d2d191f6e0ea0c2b4b3882b83d5e142195e1,
# git blob 00a680973fe5910721d9266a8f7a4f39e71f76f3. Digests ignore only
# line-edge whitespace, not labels, predicates, literals, comments or operators.
GENERATOR_SHA256 = 'af4c0e4218b0338d223a4a5a5aa1827d9334b6e887bdb71646d68bfd4686f485'
ASSERTIONS_SHA256 = '0e8e6fafa408603454323cd7ea923b152bef65019971636cc04c601888b88281'
SCAFFOLD_SHA256 = '489906bc2fbd8b9744e1873734eb246f24be1a733af4344b1e990c7e9474ada4'


def _digest(text):
    canonical = '\n'.join(line.strip() for line in text.splitlines()).strip()
    return hashlib.sha256(canonical.encode()).hexdigest()


def _region(text, label):
    begin, end = '// BEGIN ' + label, '// END ' + label
    if text.count(begin) != 1 or text.count(end) != 1:
        raise ValueError('missing/duplicate source boundary: ' + label)
    return textwrap.dedent(text.split(begin, 1)[1].split(end, 1)[0]).strip('\n') + '\n'


def fixture_contract(text):
    """Source-only preservation/entry proof; never substitutes for compilation."""
    generator = _region(text, 'upstream generator')
    scaffold = text
    labels = ['upstream helper ' + n for n in ('parse', 'show', 'running', 'hb')]
    for name, label in zip(('parse', 'show', 'running', 'hb'), labels):
        helper = _region(text, label)
        if not helper.startswith('static func ' + name + '('):
            raise ValueError('upstream helper must be an actor-isolated static method')
        helper = helper.replace('static func ' + name, 'func ' + name, 1)
        marker = '// UPSTREAM_HELPER ' + name + '\n'
        if generator.count(marker) != 1:
            raise ValueError('missing/duplicate helper placeholder')
        generator = generator.replace(marker, helper)
    generator = generator.replace('// UPSTREAM_STATE probed\n', 'var probed = 0\n')
    assertions = _region(text, 'upstream assertions')
    for label in labels + ['upstream generator', 'upstream assertions']:
        begin, end = '// BEGIN ' + label, '// END ' + label
        start, stop = scaffold.index(begin) + len(begin), scaffold.index(end)
        scaffold = scaffold[:start] + '\n<UPSTREAM>\n' + scaffold[stop:]
    for label, actual, expected in (
            ('official generator', _digest(generator), GENERATOR_SHA256),
            ('all 75 official assertions', _digest(assertions), ASSERTIONS_SHA256),
            ('MainActor entry and strict receipt scaffold', _digest(scaffold), SCAFFOLD_SHA256)):
        if actual != expected:
            raise ValueError(label + ' changed')
    cases = re.findall(r'^\s*\("([^"]+)", "([^"]+)"\),$', generator, re.M)
    other = re.findall(r'^print\("([A-Za-z0-9]+)=', generator, re.M)
    checks = re.findall(r'^check\("([^"\n]+)"', assertions, re.M)
    has_calls = re.findall(r'\bhas\("', assertions)
    names = [name for name, _ in cases]
    tags = set(names) | {'end_' + name for name in names} | set(other)
    if (len(cases), len(set(names)), len(other), len(set(other)), len(tags),
            len(checks), len(set(checks)), len(has_calls)) != (45, 45, 52, 52, 142, 75, 75, 120):
        raise ValueError('official coverage changed')
    return {'generator': generator, 'assertions': assertions, 'cases': cases,
            'other_tags': other, 'tags': tags, 'check_labels': checks, 'has_calls': len(has_calls)}


def require_swift():
    swift = shutil.which('swiftc')
    if not swift:
        if os.environ.get('V64R_REQUIRE_SWIFT') == '1':
            raise AssertionError('V64R_REQUIRE_SWIFT=1 set, but swiftc unavailable')
        raise unittest.SkipTest('swiftc unavailable; native NOTRUN; CI requires V64R_REQUIRE_SWIFT=1')
    return swift


def native_compile_command(swift, mode, source, binary):
    return [swift, '-parse-as-library', '-swift-version', mode, str(source), '-o', str(binary)]


def validate_native_output(stdout, stderr, mode, contract):
    receipt = ('OFFICIAL_TOOL_FOLD_PLANNER_PASS swift=' + mode +
               ' cases=45 live=45 ended=45 other=52 generated=142 unique=142 checks=75 has=120 failures=0')
    rows = stdout.splitlines()
    if stderr or len(rows) != 143 or rows[-1] != receipt:
        raise ValueError('missing/incorrect native receipt, row count, actual language mode or clean stderr')
    generated = rows[:-1]
    tags = [row.partition('=')[0] for row in generated]
    if len(set(generated)) != 142 or len(set(tags)) != 142 or set(tags) != contract['tags']:
        raise ValueError('missing, duplicate or unexpected generator tags')
    # The real Swift checks cover values; this checks every emitted tag and receipt.
    return mode


class OfficialToolFoldingFixtureSource(unittest.TestCase):
    def test_complete_official_generator_and_assertions(self):
        contract = fixture_contract(OFFICIAL_TESTS.read_text())
        self.assertEqual(len(contract['cases']), 45)
        self.assertEqual(len(contract['tags']), 142)
        self.assertEqual(len(contract['check_labels']), 75)
        self.assertEqual(contract['has_calls'], 120)

    def test_actor_entry_and_native_compiler_modes(self):
        text = OFFICIAL_TESTS.read_text()
        fixture_contract(text)  # Pins the entire non-upstream scaffold, including state/counters.
        self.assertIn('@MainActor\n@main\nenum OfficialToolFoldTests {', text)
        self.assertEqual(text.count('    static func main() {'), 1)
        for name in ('print', 'hb', 'has', 'check'):
            self.assertIn('    static func ' + name + '(', text)
        for mode in ('5', '6'):
            command = native_compile_command('swiftc', mode, Path('main.swift'), Path('toolfold'))
            self.assertEqual(command, ['swiftc', '-parse-as-library', '-swift-version', mode,
                                       'main.swift', '-o', 'toolfold'])

    def test_guard_rejects_former_top_level_actor_calls(self):
        contract = fixture_contract(OFFICIAL_TESTS.read_text())
        previous = ('var _out: [String] = []\n@MainActor func print(_ items: Any...) {}\n' +
                    contract['generator'].replace('func hb(', '@MainActor func hb(') +
                    'let lines = Set(_out)\n@MainActor func has(_ l: String) -> Bool { lines.contains(l) }\n' +
                    '@MainActor func check(_ l: String, _ ok: Bool) {}\n' + contract['assertions'])
        with self.assertRaises(ValueError):
            fixture_contract(previous)

    def test_guard_rejects_entry_coverage_and_predicate_regressions(self):
        text = OFFICIAL_TESTS.read_text()
        for old, new in (('@MainActor\n@main', '@main'), ('static func main()', 'static func run()'),
                         ('("three", "TTTt"),', ''), ('print("single1=', 'print("removed='),
                         ('check("3 tools + reply fold", has("three=0-2:3/0/0"))', ''),
                         ('has("three=0-2:3/0/0")', 'true'),
                         ('checkCount += 1', 'checkCount += 0')):
            with self.subTest(mutation=old):
                self.assertIn(old, text)
                with self.assertRaises(ValueError):
                    fixture_contract(text.replace(old, new, 1))

    def test_missing_compiler_skip_and_required_fail_without_execution(self):
        with mock.patch.object(shutil, 'which', return_value=None), mock.patch.dict(os.environ, {'V64R_REQUIRE_SWIFT': '0'}):
            with self.assertRaises(unittest.SkipTest):
                require_swift()
        with mock.patch.object(shutil, 'which', return_value=None), mock.patch.dict(os.environ, {'V64R_REQUIRE_SWIFT': '1'}):
            with self.assertRaisesRegex(AssertionError, 'swiftc unavailable'):
                require_swift()


def native_evidence_directory():
    override = os.environ.get('V64R_TOOL_FOLD_EVIDENCE_DIR')
    if override:
        path = Path(override)
        return path if path.is_absolute() else ROOT / path
    if os.environ.get('V64R_REQUIRE_SWIFT') == '1':
        return ROOT / 'ci-evidence/batch432/tool-fold-native'
    return None


def _write_evidence(directory, name, record):
    if directory is not None:
        directory.mkdir(parents=True, exist_ok=True)
        (directory / (name + '.json')).write_text(json.dumps(record, indent=2) + '\n')
        for stream in ('stdout', 'stderr'):
            if stream in record:
                (directory / (name + '.' + stream + '.log')).write_text(record[stream])


def _native_process(command, phase, mode, timeout, directory):
    record = {'phase': phase, 'requested_mode': mode, 'actual_mode': None,
              'command': command, 'timeout_seconds': timeout}
    try:
        result = subprocess.run(command, capture_output=True, text=True, timeout=timeout)
        record.update(returncode=result.returncode, stdout=result.stdout, stderr=result.stderr, timed_out=False)
    except subprocess.TimeoutExpired as exc:
        decode = lambda s: s.decode(errors='replace') if isinstance(s, bytes) else (s or '')
        record.update(returncode=None, stdout=decode(exc.stdout), stderr=decode(exc.stderr), timed_out=True)
    except OSError as exc:
        record.update(returncode=None, stdout='', stderr=str(exc), launch_error=True, timed_out=False)
    if phase == 'run':
        match = re.search(r'^OFFICIAL_TOOL_FOLD_PLANNER_PASS swift=(\S+)', record['stdout'], re.M)
        record['actual_mode'] = match.group(1) if match else None
    _write_evidence(directory, phase + '-swift' + mode, record)
    return record


class OfficialToolFoldingReceiptSource(unittest.TestCase):
    def test_receipt_rejects_missing_wrong_mode_and_partial_output(self):
        contract = fixture_contract(OFFICIAL_TESTS.read_text())
        # Malformed protocol strings only: these are NOT native execution results.
        for mode in ('5', '6'):
            for output in ('', 'OFFICIAL_TOOL_FOLD_PLANNER_PASS\n',
                           'OFFICIAL_TOOL_FOLD_PLANNER_PASS swift=' + mode + ' checks=142\n'):
                with self.subTest(mode=mode, malformed=output):
                    with self.assertRaises(ValueError):
                        validate_native_output(output, '', mode, contract)

    def test_evidence_is_opt_in_or_required_ci_only(self):
        with mock.patch.dict(os.environ, {}, clear=True):
            self.assertIsNone(native_evidence_directory())
        with mock.patch.dict(os.environ, {'V64R_REQUIRE_SWIFT': '1'}, clear=True):
            self.assertEqual(native_evidence_directory(), ROOT / 'ci-evidence/batch432/tool-fold-native')
        with mock.patch.dict(os.environ, {'V64R_TOOL_FOLD_EVIDENCE_DIR': 'custom/fold'}, clear=True):
            self.assertEqual(native_evidence_directory(), ROOT / 'custom/fold')


class OfficialToolFoldingRealSwift(unittest.TestCase):
    def test_upstream_planner_matrix_in_swift(self):
        directory = native_evidence_directory()
        summary = {'status': 'NOTRUN', 'requested_modes': ['5', '6'], 'actual_modes': [],
                   'native_execution': False, 'modes': []}
        try:
            swift = require_swift()
            infra = INFRA.read_text()
            planner = infra[infra.index('enum ToolFoldPlanner {'):infra.index('// END ToolFoldPlanner')]
            key_block = infra[infra.index('// BEGIN ToolFoldKey'):infra.index('// END ToolFoldKey')]
            fixture = OFFICIAL_TESTS.read_text()
            contract = fixture_contract(fixture)
            harness = 'import Foundation\n' + planner + '\n' + key_block + '\n' + fixture
            summary['harness_sha256'] = hashlib.sha256(harness.encode()).hexdigest()
            if directory is not None:
                directory.mkdir(parents=True, exist_ok=True)
                (directory / 'harness.swift').write_text(harness)
            with tempfile.TemporaryDirectory(prefix='toolfold-official-') as tmp:
                src = Path(tmp) / 'main.swift'
                src.write_text(harness)
                for mode in ('5', '6'):
                    binary = Path(tmp) / ('toolfold-swift' + mode)
                    built = _native_process(native_compile_command(swift, mode, src, binary),
                                            'compile', mode, 120, directory)
                    self.assertEqual(built['returncode'], 0, 'Swift ' + mode + ' compile: ' + built['stderr'])
                    ran = _native_process([str(binary)], 'run', mode, 60, directory)
                    # A compile success or an attempted spawn is not execution.
                    # A started process may fail or time out; a launch error may not.
                    summary['native_execution'] = summary['native_execution'] or not ran.get('launch_error', False)
                    self.assertEqual(ran['returncode'], 0, ran['stdout'] + ran['stderr'])
                    actual = validate_native_output(ran['stdout'], ran['stderr'], mode, contract)
                    summary['actual_modes'].append(actual)
                    summary['modes'].append({'requested_mode': mode, 'actual_mode': actual,
                                             'checks': 75, 'has': 120, 'generated': 142, 'status': 'PASS'})
            self.assertEqual(summary['actual_modes'], ['5', '6'])
            summary['status'] = 'PASS'
        except unittest.SkipTest as exc:
            summary.update(status='NOTRUN', reason=str(exc))
            raise
        except Exception as exc:
            summary.update(status='FAIL', reason=str(exc))
            raise
        finally:
            _write_evidence(directory, 'summary', summary)


if __name__ == '__main__':
    unittest.main(verbosity=2)
