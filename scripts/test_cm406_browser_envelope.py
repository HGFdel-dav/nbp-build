#!/usr/bin/env python3
"""Portable source-contract regression for the real 406 ObjC error.
These are source/negative-fixture checks, NOT Apple compilation or device tests.
"""
from pathlib import Path
import json, re, subprocess, sys, unittest
ROOT=Path(__file__).resolve().parents[1]
N=ROOT/'src/ios/NativeOffloads'
SOURCE=(N/'BrowserUseOffload.m').read_text()
HEADER=(N/'NativeOffloadUtils.h').read_text()
IMPL=(N/'NativeOffloadUtils.m').read_text()
MARK='if (argc > 1 && strcmp(argv[1], "capabilities") == 0) {'
EMIT=re.compile(r'noff_emit_json\(stdout_fd,\s*(noff_json_\w+)\(TOOL_NAME,\s*@"capabilities",\s*data\),\s*compact,\s*quiet\);')
def capability(source):
    start=source.index(MARK)
    end=source.index('return NOFF_EXIT_SUCCESS;', start)
    return source[start:end+len('return NOFF_EXIT_SUCCESS;')]
def check_declared_factory(source, header=HEADER):
    branch=capability(source)
    names=EMIT.findall(branch)
    assert len(names)==1, 'one existing compact/quiet emitter required'
    declared=set(re.findall(r'NSDictionary\s*\*\s*(noff_json_\w+)\s*\(',header))
    assert names[0] in declared, 'capabilities success factory must be declared in imported header'
    return names[0]
class BrowserEnvelopeRegression(unittest.TestCase):
    def test_real_error_call_uses_declared_existing_factory(self):
        self.assertEqual(check_declared_factory(SOURCE),'noff_json_envelope')
        self.assertIn('#import "NativeOffloadUtils.h"',SOURCE)
        self.assertRegex(HEADER,r'NSDictionary\s*\*noff_json_envelope\(NSString \*tool, NSString \*action, id data\);')
        self.assertRegex(IMPL,r'NSDictionary\s*\*noff_json_envelope\(NSString \*tool, NSString \*action, id data\)\s*\{')
    def test_old_real_failure_is_rejected_by_same_gate(self):
        fixed='noff_json_envelope(TOOL_NAME, @"capabilities", data)'
        self.assertEqual(SOURCE.count(fixed),1)
        bad=SOURCE.replace(fixed,'noff_json_success(TOOL_NAME, @"capabilities", data)')
        with self.assertRaisesRegex(AssertionError,'must be declared'):
            check_declared_factory(bad)
    def test_all_browser_json_calls_have_existing_declarations(self):
        calls=set(re.findall(r'\b(noff_json_\w+)\s*\(',SOURCE))
        declared=set(re.findall(r'NSDictionary\s*\*\s*(noff_json_\w+)\s*\(',HEADER))
        self.assertLessEqual(calls,declared)
        self.assertNotIn('noff_json_success',SOURCE)
        self.assertIn('noff_json_envelope(TOOL_NAME, action, resultDict)',SOURCE)
    def test_capability_schema_and_output_flags_are_preserved(self):
        branch=capability(SOURCE)
        for item in ['@"success": @YES','@"protocol": @"minis-browser-bound-v1"',
                     '@"session_id": callerSid','@"context_bound": @YES','@"strict_tab_id": @YES',
                     '@"session_scoped_offloads": @YES','@"renderer_loss_fails_closed": @YES',
                     '@"network_engine": @"gecko"','@"local_preview_engine": @"wkwebview"']:
            self.assertIn(item,branch)
        self.assertEqual(len(EMIT.findall(branch)),1)
        self.assertTrue(branch.endswith('return NOFF_EXIT_SUCCESS;'))
    def test_caller_binding_fails_closed_before_capabilities(self):
        before=SOURCE[:SOURCE.index(MARK)]
        self.assertIn('[SessionsOffloadBridge callerSessionIdWithFsContext:fsContext]',before)
        gate=before[before.index('if (!callerSid.length) {'):]
        self.assertIn('noff_json_error(TOOL_NAME, @"execute", NOFF_ERR_INTERNAL_ERROR',gate)
        self.assertIn('return NOFF_EXIT_ERROR;',gate)
        self.assertIn('callerSessionId:callerSid',SOURCE)
    def test_existing_envelope_and_quiet_contract_are_not_reimplemented(self):
        factory=IMPL.split('NSDictionary *noff_json_envelope(',1)[1].split('\n}',1)[0]
        for item in ['@"ok": @YES','@"tool": tool','@"action": action',
                     '@"data": data ?: [NSNull null]','@"timestamp": noff_format_date([NSDate date])']:
            self.assertIn(item,factory)
        emitter=IMPL.split('void noff_emit_json(',1)[1]
        self.assertIn('if ([dict[@"ok"] boolValue])',emitter)
        self.assertIn('output = dict[@"data"];',emitter)
        self.assertIn('output = dict[@"error"];',emitter)
    def test_adjacent_bridge_keeps_caller_and_invocation_scope(self):
        bridge=(N/'BrowserUseOffloadBridge.swift').read_text()
        for item in ['callerSessionId: String?',
                     'guard AgentToolSwitch.browser.isEnabled else',
                     'guard let sid = callerSessionId, !sid.isEmpty else',
                     'inFlight[invocation] = InFlight(sid: sid, tabId: input.tabId, task: nil)',
                     'inFlight.removeValue(forKey: invocation)',
                     'guard let pool = await Self.pool(for: sid) else']:
            self.assertIn(item,bridge)
        self.assertIn('cancelAndReclaimWithInvocation:invocation',SOURCE)
if __name__=='__main__':
    unittest.main()
