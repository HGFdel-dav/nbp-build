#!/usr/bin/env python3
"""Offline source/mutant contracts + exact production-extracted Swift 5/6 matrix.
No HTTP, models, CI or device operations. Missing swiftc is NOTRUN and exit 1
when invoked directly or with --require-native.
"""
import argparse, hashlib, json, os, re, shutil, subprocess, tempfile
from pathlib import Path
from test_turn_retry_entry_20261212 import declaration
import test_turn_continuation_runtime_20261212 as legacy

ROOT = Path(__file__).resolve().parents[1]
IOS = ROOT / 'src/ios'


def read(path):
    return (IOS / path).read_text()


def contracts(api=None, agent=None, engine=None, capacity=None, vm=None, wire=None):
    api = api if api is not None else read('Providers/ProviderChatAPI.swift')
    agent = agent if agent is not None else read('Providers/OpenAI/OpenAIAgentProvider.swift')
    engine = engine if engine is not None else read('Providers/ProviderTurnCompaction.swift')
    capacity = capacity if capacity is not None else read('Providers/ProviderCapacityRecovery.swift')
    vm = vm if vm is not None else read('Agent/Chat/AIChatViewModel.swift')
    wire = wire if wire is not None else read('Providers/OpenAI/OpenAIProvider.swift')
    raw = wire.split('    func streamRaw(', 1)[1].split('    // MARK: - Request Building', 1)[0]
    envelope = declaration(api, 'struct ProviderChatAPINoReplayFailure:')
    summary, continuation = agent.split('    private func streamWithTurnContinuation(', 1)
    continuation = continuation.split('    private func streamAgentMessageUncompacted(', 1)[0]
    desc = envelope.split('    var description: String {', 1)[1]
    vm_guards = [
        vm.split('} catch let streamError as LLMError where streamError.isRetryable || streamError.isFallbackable {', 1)[1]
          .split('if learnedRun.isRewritingStream()', 1)[0],
        vm.split('} catch let retryError as LLMError where retryError.isFallbackable || retryError.isRetryable {', 1)[1]
          .split('if learnedRun.isRewritingStream()', 1)[0],
    ]
    return {
        'original_error_retained_not_code_only': 'let underlying: Error' in envelope and 'self.underlying = underlying' in envelope,
        'optional_metadata_defaults_ordinary_display': 'recoveryContext: String? = nil, exposedOutput: Bool = false' in envelope and 'guard let recoveryContext else { return original }' in envelope,
        'one_flat_envelope_and_monotonic_events': all(x in envelope for x in ['if let prior = underlying as? Self', 'self.underlying = prior.underlying', 'exposedOutput || prior.exposedOutput', 'recoveryContext ?? prior.recoveryContext']),
        'localized_cause_kept': '(underlying as? LocalizedError)?.errorDescription ?? underlying.localizedDescription' in envelope and '原始错误：\\(safeOriginal)' in envelope,
        'readable_local_not_http_or_provider_code': '本地错误码' in envelope and '不是 HTTP 状态' in envelope and '不代表已有可见正文或工具已执行' in envelope,
        'earlier_refusal_and_current_receive_separate': '先前请求曾被轮数限制拒绝' in envelope and 'stage == "receive"' in envelope and '(200...299).contains($0)' in envelope and '不代表回复已完整成功' in envelope and '（本次 HTTP \\($0)）' in envelope,
        'logs_never_reflect_underlying_or_context': 'CustomStringConvertible, CustomDebugStringConvertible' in envelope and 'var debugDescription: String { description }' in desc and all(x not in desc for x in ['localizedDescription', '\\(underlying)', '\\(recoveryContext)']),
        'legacy_keeps_original_with_receive_metadata': 'ProviderChatAPINoReplayFailure(underlying: error)\n                            .recovering(afterTurnRejection: rejection != nil, exposedOutput: emitted,\n                                stage: info?.stage, httpStatus: status)' in continuation and '.stopped(emitted ? .partialReply : .retryFailed' not in continuation,
        'legacy_typed_guards_retained': all(x in continuation for x in ['failure.afterOutput(emitted)', 'error as? ProviderContextCapacityRejection', 'error is ProviderClientAdmissionRejection', 'Self.isTurnCancellation(error)', 'let noReplay = error as? ProviderChatAPINoReplayFailure']),
        'legacy_existing_envelope_context_not_nested': 'recovering ? noReplay.recovering(afterTurnRejection: rejection != nil,' in continuation and 'info?.http ?? (noReplay.underlying as? LLMError)?.httpStatusCode' in continuation,
        'summary_existing_envelope_does_not_gain_retry': 'if let noReplay = error as? ProviderChatAPINoReplayFailure' in summary and summary.find('if let noReplay = error as? ProviderChatAPINoReplayFailure') < summary.find('if !exposed, run.mayRetryTransient(error),'),
        'only_current_transport_headers': all(x in raw for x in [
            'let turnAttempt = ProviderTurnRun.summaryRequest ?? ProviderTurnRun.continuationRequest',
            'turnAttempt?.beginTransport()',
            'turnAttempt?.step((200..<300).contains(statusCode) ? "receive" : "http_read", http: statusCode)',
        ]) and 0 <= raw.find('turnAttempt?.beginTransport()') < raw.find('try await session.bytes(for: request)') < raw.find('turnAttempt?.step(') < raw.find('if !(200..<300).contains(statusCode)'),
        'summary_attempt_isolated_and_header_or_event_required': all(x in summary for x in [
            'let attempt = ProviderTurnContinuationRequest(rewrite: false)',
            'ProviderTurnRun.$summaryRequest.withValue(attempt)',
            'let info = attempt.diagnostic()',
            'let stage = emitted || info.stage == "receive" ? "receive" : nil',
            'if let status = info.http { return status }',
            'if case let LLMError.transientError(_, code) = $0 { return code }',
            'stage: stage, httpStatus: httpStatus(error)) : noReplay',
        ]) and 'streamOpened' not in summary and 'ProviderTurnRun.$continuationRequest' not in summary,
        'clear_stale_http': all(t in engine for t in ['result.httpStatus = nil', 'reason != .notAttempted && reason != .retryRejected', 'phase = "transport"\n        status = nil', '(100...599).contains(http) ? http : nil']) and 'incomplete.httpStatus = attempt.diagnostic().http' in summary and 'incomplete.httpStatus = request.diagnostic().http' in continuation,
        'typed_cancel_ownership': all(t in summary for t in ['case LLMError.cancelled = cause', 'cause is CancellationError', 'ns.code == NSURLErrorCancelled']) and agent.count('Self.isTurnCancellation(error)') == 3 and 'run.noteStreamEvent()\n                                guard await run.ownsTurn() else { throw CancellationError() }' in continuation,
        'redact_before_bubble_and_no_error_text_in_queue_log': all(t in envelope for t in ['let safeOriginal = Self.safeRecoveryReason(original)', 'static func safeRecoveryReason(', 'bearer|basic', 'authorization|cookie', 'options: .regularExpression']) and 'hasLastErr=' in vm and 'displayDesc.prefix(120)' not in vm and 'blk err=' not in vm and 'queued-drain) error domain_hash=' in vm and 'queued-drain) error: \\(rawDesc)' not in vm and 'ProviderChatAPINoReplayFailure.safeRecoveryReason(' in vm and agent.count('ProviderChatAPINoReplayFailure.safeRecoveryReason(msg, limit: 2048)') == 4 and wire.count('ProviderChatAPINoReplayFailure.safeRecoveryReason(msg, limit: 2048)') == 4,
        'summary_retains_envelope_and_events': 'let noReplay = ProviderChatAPINoReplayFailure(underlying: error, exposedOutput: emitted)' in summary and 'throw recovering ? noReplay.recovering(afterTurnRejection: failure != nil, exposedOutput: emitted,' in summary,
        'summary_no_event_only_same_budget': 'if !exposed, run.mayRetryTransient(error),' in summary and 'let attempt = run.taskBudget.takeTransientRetry()' in summary,
        'any_events_still_close_window': 'exposed = true; emitted = true' in summary and 'exposed = true\n                                emitted = true' in continuation,
        'typed_incomplete_copy_does_not_claim_latest_refusal': 'confirmedServerRejection && [.partialReply, .retryFailed, .retryIncomplete].contains(stop)' in engine and '先前请求曾被轮数限制拒绝；本次恢复未正常完成' in engine and '（本地错误码 \\($0)，不是 HTTP 状态）' in engine and '续接已收到部分内容后中断' not in engine,
        'vm_midstream_guards_preserve_original_llm_error_without_fake_turn_prefix': all(
            'ProviderChatAPINoReplayFailure(underlying:' in g
            and 'learnedRun.hasSpentRecovery() || learnedRun.isRewritingStream()' in g
            and '.recovering(afterTurnRejection: false, exposedOutput: learnedRun.hasStreamEvents(),' in g
            and 'stage: learnedRun.hasStreamEvents() ? "receive" : nil, httpStatus:' in g
            and ': noReplay' in g
            and '.stopped(.partialReply' not in g
            for g in vm_guards
        ),
        'no_replay_kind_unwrap_not_retry_unwrap': 'return kind(failure.underlying)' in capacity and 'error is ProviderChatAPINoReplayFailure { return false }' in capacity,
        'production_no_replay_routing_unchanged': read('Agent/Chat/AIChatViewModel+Fallback.swift').count('error is ProviderChatAPINoReplayFailure') == 2 and 'if error is ProviderChatAPINoReplayFailure || error is ProviderChatAPIError { return .other }' in read('Providers/ProviderMultiKeys.swift'),
    }


def mutants():
    base = dict(
        api=read('Providers/ProviderChatAPI.swift'),
        agent=read('Providers/OpenAI/OpenAIAgentProvider.swift'),
        engine=read('Providers/ProviderTurnCompaction.swift'),
        capacity=read('Providers/ProviderCapacityRecovery.swift'),
        vm=read('Agent/Chat/AIChatViewModel.swift'),
        wire=read('Providers/OpenAI/OpenAIProvider.swift'),
    )
    cases = [
        ('stale-headers', 'wire', 'turnAttempt?.beginTransport()', '// removed'),
        ('fake-headers', 'wire', 'turnAttempt?.step((200..<300).contains(statusCode)', 'turnAttempt?.step(true'),
        ('drop-summary-attempt', 'agent', 'ProviderTurnRun.$summaryRequest.withValue(attempt)', 'ProviderTurnRun.$continuationRequest.withValue(attempt)'),
        ('lose-status', 'agent', 'if let status = info.http { return status }', ''),
        ('drop-mapped-cancellation', 'agent', 'if case LLMError.cancelled = cause', 'if false'),
        ('drop-error-scrubbing', 'api', 'let safeOriginal = Self.safeRecoveryReason(original)', 'let safeOriginal = original'),
        ('log-message', 'vm', 'hasLastErr=', 'displayDesc.prefix(120)'),
        ('retain-stale-400', 'engine', 'result.httpStatus = nil', '// removed'),
        ('drop-original', 'api', 'self.underlying = underlying', 'self.underlying = NSError(domain: "lost", code: 2)'),
        ('nest-wrapper', 'api', 'self.underlying = prior.underlying', 'self.underlying = underlying'),
        ('lose-events', 'api', 'exposedOutput || prior.exposedOutput', 'exposedOutput'),
        ('ordinary-display-changes', 'api', 'guard let recoveryContext else { return original }', 'guard let recoveryContext else { return "changed" }'),
        ('conflate-502-with-200-copy', 'api', '(200...299).contains($0) ? "（本次 HTTP \\($0)，不代表回复已完整成功）" : "（本次 HTTP \\($0)）"', '"（本次 HTTP \\($0)，不代表回复已完整成功）"'),
        ('log-raw-description', 'api', 'var debugDescription: String { description }', 'var debugDescription: String { underlying.localizedDescription }'),
        ('lose-legacy-cause', 'agent', 'stage: info?.stage, httpStatus: status))', 'stage: nil, httpStatus: nil))'),
        ('drop-summary-receive-stage', 'agent', 'let stage = emitted || info.stage == "receive" ? "receive" : nil', 'let stage: String? = nil'),
        ('unlock-transient-after-event', 'agent', 'if !exposed, run.mayRetryTransient(error),', 'if run.mayRetryTransient(error),'),
        ('drop-summary-events', 'agent', 'ProviderChatAPINoReplayFailure(underlying: error, exposedOutput: emitted)', 'ProviderChatAPINoReplayFailure(underlying: error)'),
        ('unlock-no-replay-budget', 'capacity', 'error is ProviderChatAPINoReplayFailure { return false }', 'error is ProviderChatAPIError { return false }'),
        ('misleading-last-refusal', 'engine', 'confirmedServerRejection && [.partialReply, .retryFailed, .retryIncomplete].contains(stop)', 'false'),
        ('vm-first-guard-drops-original', 'vm', 'let noReplay = ProviderChatAPINoReplayFailure(underlying: streamError, exposedOutput: learnedRun.hasStreamEvents())', 'throw ProviderTurnLimitRejection(limit: nil, confirmedServerRejection: false).stopped(.partialReply, code: (streamError as NSError).code)'),
        ('vm-retry-guard-drops-original', 'vm', 'let noReplay = ProviderChatAPINoReplayFailure(underlying: retryError, exposedOutput: learnedRun.hasStreamEvents())', 'throw ProviderTurnLimitRejection(limit: nil, confirmedServerRejection: false).stopped(.partialReply, code: (retryError as NSError).code)'),
    ]
    result = {}
    for name, key, old, new in cases:
        assert base[key].count(old) == 1, name
        changed = dict(base)
        changed[key] = base[key].replace(old, new, 1)
        result[name] = not all(contracts(**changed).values())
    assert all(result.values()), result
    return result


def build_harness():
    engine, agent = read('Providers/ProviderTurnCompaction.swift'), read('Providers/OpenAI/OpenAIAgentProvider.swift')
    eng, branch = legacy.extract(engine, agent)
    # Reuse ONLY the synthetic dependency prefix from the older fixture; do not
    # edit that frozen file or rewrite any production declaration/branch.
    prefix = legacy.FIXTURE.read_text().split('/* ACTUAL_ENGINE */', 1)[0]
    fake_llm = declaration(prefix, 'enum LLMError:')
    real_llm = declaration(read('Providers/LLMError.swift'), 'enum LLMError:')
    prefix = prefix.replace(fake_llm, 'func AppLocalized(_ value: String) -> String { value }\n' + real_llm, 1)
    prefix = prefix.replace(
        'case textDelta(String), thinkingDelta(String), usage(Int), done(AgentStopReason)',
        'case textDelta(String), thinkingDelta(String), usage(Int), responseModel(String), done(AgentStopReason)',
    )
    eng += '\n' + declaration(read('Providers/ProviderCapacityRecovery.swift'), 'enum ProviderRequestFailure {')
    template = (ROOT / 'scripts/fixtures/error_preservation432.swift').read_text()
    result = template.replace('/* ACTUAL_DECLARATIONS */', prefix + eng).replace('/* ACTUAL_BRANCH */', branch)
    assert '/* ACTUAL_' not in result
    # Full live declarations, not fake error structs or changed catch bodies.
    for text in [branch, real_llm, declaration(read('Providers/ProviderChatAPI.swift'), 'struct ProviderChatAPINoReplayFailure:')]:
        assert result.count(text) == 1
    # Never inject a duplicate import from LLMError.swift.
    assert 'import ' not in real_llm
    return result


def adapt_legacy_fixture():
    # Keep old fixtures byte-frozen; this explicit test-only overlay changes just
    # the two assertions whose public contract is intentionally repaired.
    text = legacy.FIXTURE.read_text()
    from test_turn_continuation_runtime_20261212 import with_cancellation_case
    text = with_cancellation_case(text)
    old = 'let err = await drain(a, r) as? ProviderTurnLimitRejection'
    assert text.count(old) == 1
    text = text.replace(
        old,
        'let rawError = await drain(a, r)\n            let err = rawError as? ProviderTurnLimitRejection\n            let noReplay = rawError as? ProviderChatAPINoReplayFailure',
        1,
    )
    old = 'check(err?.stop == .partialReply && err?.exposedOutput == true && err?.causeCode == -1005, "partial network error")'
    new = 'check(noReplay?.exposedOutput == true && (noReplay?.underlying as? LLMError).map { if case .networkError(let e) = $0 { return (e as NSError).code == -1005 }; return false } == true, "partial network original preserved; no replay")'
    assert text.count(old) == 1
    text = text.replace(old, new, 1)
    old = 'check(err?.stop == .retryFailed && err?.httpStatus == 503, "HTTP status separate from cause")'
    new = 'check(noReplay?.underlying is LLMError && noReplay?.errorDescription?.contains("HTTP 503") == true, "HTTP status separate from retained original")'
    assert text.count(old) == 1
    text = text.replace(old, new, 1)
    return text


def validate_receipt(output):
    # 11 fixed + 4 x 90 checks + 2 x 32 learned seeds + 2 ordinary + 7 budget = 444.
    # 4 x 32 drains + 2 ordinary + 4 budget = 134.
    # Opens: 2x(32+18+2+4+1) + 2x(32+2+4+1) + 2 + (3+1+1+2) = 213.
    lines = [line for line in output.splitlines() if line.startswith('ERROR_PRESERVATION432_PASS')]
    assert lines == ['ERROR_PRESERVATION432_PASS checks=444 replays=134 opens=213'], lines


def run_suite(result_path=None, emit_harness=None, require_native=True):
    c = contracts()
    assert all(c.values()), [k for k, v in c.items() if not v]
    m = mutants()
    src = build_harness()
    if emit_harness is not None:
        emit_harness.parent.mkdir(parents=True, exist_ok=True)
        emit_harness.write_text(src)
    result = dict(
        status='SOURCE_PASS',
        native='NOTRUN',
        contracts=c,
        mutants_rejected=m,
        harness_sha256=hashlib.sha256(src.encode()).hexdigest(),
        harness_bytes=len(src.encode()),
    )
    compiler = shutil.which('swiftc')
    if compiler:
        with tempfile.TemporaryDirectory(prefix='error-preservation432-') as td:
            sp, bp = Path(td) / 'main.swift', Path(td) / 'run'
            sp.write_text(src)
            for version in ['5', '6']:
                comp = subprocess.run([compiler, '-swift-version', version, '-parse-as-library', str(sp), '-o', str(bp)], text=True, capture_output=True, timeout=180)
                if comp.returncode != 0:
                    result['failed_version'] = version
                    result['failed_phase'] = 'compile'
                    result['returncode'] = comp.returncode
                    result['stdout'] = comp.stdout
                    result['stderr'] = comp.stderr
                    if result_path is not None:
                        result_path.parent.mkdir(parents=True, exist_ok=True)
                        result_path.write_text(json.dumps(result, indent=2) + '\n')
                    raise RuntimeError(f'error_preservation432 Swift {version} compile failed rc={comp.returncode}\nSTDOUT:\n{comp.stdout}\nSTDERR:\n{comp.stderr}')
                run = subprocess.run([str(bp)], text=True, capture_output=True, timeout=180)
                if run.returncode != 0:
                    result['failed_version'] = version
                    result['failed_phase'] = 'runtime'
                    result['returncode'] = run.returncode
                    result['stdout'] = run.stdout
                    result['stderr'] = run.stderr
                    if result_path is not None:
                        result_path.parent.mkdir(parents=True, exist_ok=True)
                        result_path.write_text(json.dumps(result, indent=2) + '\n')
                    raise RuntimeError(f'error_preservation432 Swift {version} runtime failed rc={run.returncode}\nSTDOUT:\n{run.stdout}\nSTDERR:\n{run.stderr}')
                validate_receipt(run.stdout)
                result.setdefault('receipts', {})[version] = run.stdout
        result.update(status='PASS', native='PASS')
        rc = 0
    else:
        result['reason'] = 'swiftc unavailable: extraction, contracts and mutants are NOT Swift execution proof'
        rc = 77 if (require_native or os.environ.get('V64R_REQUIRE_SWIFT') == '1') else 0
    if result_path is not None:
        result_path.parent.mkdir(parents=True, exist_ok=True)
        result_path.write_text(json.dumps(result, indent=2) + '\n')
    return result, rc


def main():
    p = argparse.ArgumentParser(description=__doc__)
    p.add_argument('--result', type=Path, required=True)
    p.add_argument('--emit-harness', type=Path, required=True)
    p.add_argument('--require-native', action='store_true')
    args = p.parse_args()
    result, _ = run_suite(result_path=args.result, emit_harness=args.emit_harness, require_native=True)
    rc = 0 if result['native'] == 'PASS' else 1
    print(json.dumps(dict(status=result['status'], native=result['native'], contracts=len(result['contracts']), mutants=len(result['mutants_rejected']), exit=rc)))
    return rc


if __name__ == '__main__':
    raise SystemExit(main())
