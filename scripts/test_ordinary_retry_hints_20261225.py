#!/usr/bin/env python3
"""Offline checks only. --emit-harness writes an extracted Swift 5/6 fixture
on stdout (swiftc -parse-as-library); no requests, builds or files by default.
"""
import argparse
import hashlib
from pathlib import Path
from test_turn_retry_entry_20261212 import declaration

P = Path(__file__).resolve().parents[1] / 'src/ios/Providers'
OPENAI = 'src/ios/Providers/OpenAI/OpenAIProvider.swift'
OPENAI_SHA = 'a0eba7b668edba4255b9bcf86ff7648b567639733d1d0b3ac78f0b4deb2054a0'
COMBINED_OPENAI_SHA = '56802d595c1252b6370b442dc84288c60e51d9adcab2cd64aebe0fcc6f821d4c'
OLD_OPENAI_SHA = '4700898cba6b54439bbc227f5a84296310c71ccf2f3c6c5c25653196086e0250'


def sha(text):
    return hashlib.sha256(text.encode()).hexdigest()


def block(text, gemini=False):
    head = '    private func checkStreamHTTPResponse(' if gemini else '    func streamRaw('
    fn = declaration(text, head)
    indent = ' ' * (8 if gemini else 12)
    start = fn.index(indent + 'let error = ' + ('ProviderServiceError.httpError(' if gemini else 'mapHTTPError('))
    end = '\n' + indent + 'throw error'
    return fn[start:fn.index(end, start) + len(end)]


def before_speed_tier_openai(text):
    """Remove only the separately reviewed SpeedTier/Codex hint delta."""
    if sha(text) != COMBINED_OPENAI_SHA:
        raise AssertionError('unexpected combined OpenAI source')
    routed = '''        // [T-codex-speed-tier] Build the routing hint from the final agent
        // request body, after any Responses continuation rewrite.
        if isCodexOAuth { Self.applyCodexRoutingHint(to: &request, body: body) }
'''
    if text.count(routed) != 1:
        raise AssertionError('missing/duplicate Codex routing hint')
    text = text.replace(routed, '', 1)
    tier = '''        // [T-codex-fast-mode] User-toggled Fast Mode ("..." menu). Wire value
        // verified against codex_cli_rs source: ServiceTier::Fast.
        // request_value() == "priority" ("fast" is only the UI name).
        // Broadened to every Responses-API flavor (this builder is the
        // Responses path) gated on a gpt-family model id. ~1.5x faster,
        // 2x credit burn on the subscription.
        // [T-codex-speed-tier] Standard omits service_tier; Fast uses
        // priority; Ultrafast falls back to Fast unless the model catalogue
        // or official whitelist supports it.
        if let tier = SpeedTierSettings.responsesServiceTier(
            stored: SpeedTierSettings.storedTier(), modelId: model.id) {
            body["service_tier"] = tier
        }
        if let note = SpeedTierSettings.ultrafastUnsupportedNote(
            stored: SpeedTierSettings.storedTier(), modelId: model.id) {
            logger.info("[SpeedTier] \\(note)")
        }
'''
    fast = '''        // [T-codex-fast-mode] User-toggled Fast Mode ("..." menu). Wire value
        // verified against codex_cli_rs source: ServiceTier::Fast.
        // request_value() == "priority" ("fast" is only the UI name).
        // Broadened to every Responses-API flavor (this builder is the
        // Responses path) gated on a gpt-family model id. ~1.5x faster,
        // 2x credit burn on the subscription.
        if UserDefaults.standard.bool(forKey: Self.fastModeDefaultsKey),
           model.id.lowercased().contains("gpt") {
            body["service_tier"] = "priority"
        }
'''
    if text.count(tier) != 1:
        raise AssertionError('missing/duplicate SpeedTier block')
    text = text.replace(tier, fast, 1)
    tail = '''        if isCodexOAuth {
            applyCodexRoutingHint(to: &request, body: body)
        }
'''
    if text.count(tail) != 1:
        raise AssertionError('missing/duplicate Codex routing tail')
    text = text.replace(tail, '', 1)
    expected = '3b3600be3ca1115b8e481810b4b19571659b15ddfbca8d64fb4025c57caefaab'
    if sha(text) != expected:
        raise AssertionError('SpeedTier inverse did not return ordinary source plus turn-limit parser')
    return text


def before_retry_hints_openai(text):
    """Exact one-hunk inverse for the old locked source; never write it back."""
    # 438: first undo only the four reviewed quota/endpoint changes. This
    # runs on a copy; the harness above still tests the real, current wire.
    if sha(text) != 'aaafb829cb9de508aeb50f1dce0ad94aac9560de2092e072a00eed5c1ce366ab':
        raise AssertionError('unexpected live 438 wire')
    import json
    raw = (Path(__file__).parent / 'fixtures/build438_resume_layer.projection.json').read_bytes()
    assert hashlib.sha256(raw).hexdigest() == '181191222be45d446f323c4a25efb2590d56d902723d2243430f9dd8c5571e77'
    row = json.loads(raw)['files'][OPENAI]
    assert sha(text) == row['from_sha256']
    hunks = [edit for edit in row['edits'] if edit['start'] in (427, 741, 1102, 1784)]
    assert [edit['start'] for edit in hunks] == [427, 741, 1102, 1784]
    lines = text.splitlines(keepends=True)
    for edit in reversed(hunks):
        i, j = edit['start'], edit['end']
        assert lines[i:j] == edit['expected']
        lines[i:j] = edit['replacement']
    text = ''.join(lines)
    if sha(text) != 'b2f255efcad16a9113e150a4098de70aa772932d094fe64dd8072790827cd714':
        raise AssertionError('unexpected OpenAI source after the 116 routing fix')
    helper = '''    static func applyCodexRoutingHint(to request: inout URLRequest, body: [String: Any]) {
        guard let hint = SpeedTierSettings.codexRoutingHint(
            model: body["model"] as? String, serviceTier: body["service_tier"] as? String) else { return }
        request.setValue(hint, forHTTPHeaderField: SpeedTierSettings.routingHintHeaderField)
    }

'''
    call = '            Self.applyCodexRoutingHint(to: &request, body: body)'
    if text.count(helper) != 1 or text.count(call) != 1:
        raise AssertionError('routing helper or qualified tail missing/duplicated')
    text = text.replace(helper, '', 1).replace(call, call.replace('Self.', ''), 1)
    if sha(text) != COMBINED_OPENAI_SHA:
        raise AssertionError('routing repair did not restore locked build438 input')
    old = before_speed_tier_openai(text)
    parser = '''                if let rejection = ProviderTurnLimitRejection.parse(status: statusCode, body: body) { throw rejection }'''
    gated = '''                if ProviderTurnRun.isRecoverySummary,
                   let rejection = ProviderTurnLimitRejection.parse(status: statusCode, body: body) { throw rejection }'''
    if old.count(parser) != 1:
        raise AssertionError('missing/duplicate turn-limit parser delta')
    old = old.replace(parser, gated, 1)
    retry = block(old)
    old = old.replace(retry, '            throw mapHTTPError(statusCode: statusCode, body: body)', 1)
    if sha(old) != OLD_OPENAI_SHA:
        raise AssertionError('retry-hints inverse did not return exact 437 source')
    return old


def harness():
    from test_codex_projection_20261214 import project_codex428
    error = (P / 'LLMError.swift').read_text()
    wire = (P / 'OpenAI/OpenAIProvider.swift').read_bytes().decode()
    gem = (P / 'Gemini/GeminiProvider.swift').read_text()
    api = (P / 'ProviderChatAPI.swift').read_text()
    keys = (P / 'ProviderMultiKeys.swift').read_text()
    # The legacy extractor still gets the exact enum, without any new dependency.
    enum = declaration(error, 'enum LLMError:')
    assert sha('import Foundation\n\n' + enum + '\n') == 'e32d01b563ab52d821d0df15140f567a98fdc230c769eae76ad14f15eb65cf04'
    hints = declaration(error, 'final class OrdinaryRetryHints:')
    assert '@TaskLocal static var current: OrdinaryRetryHints?' in hints
    assert hints.count('lock.lock(); defer { lock.unlock() }') == 2
    assert not any(s in hints for s in ['URLResponse', 'logger.', 'print(', 'UserDefaults', 'Task.sleep'])
    oa, gm = block(wire), block(gem, True)
    for text, part in [(wire, oa), (gem, gm)]:
        assert text.count('OrdinaryRetryHints.current') == part.count('OrdinaryRetryHints.current') == 1
        assert 'statusCode == 429, case .rateLimited = error {' in part
        assert 'value(forHTTPHeaderField: "Retry-After")' in part
    assert sha(gem.replace(gm, '        throw ProviderServiceError.httpError(statusCode: http.statusCode, body: body)', 1)) == '8de4e2ff22ca281bed25cb7d4d011f022f5c29b6d40c502eb92e8632e47baf2a'
    # Separate historical check, NOT a pass of the original live-file gate.
    from test_error_preservation432_ordinary_projection_20261225 import project_unified_recovery438
    legacy_wire = project_unified_recovery438(OPENAI, wire)
    project_codex428(OPENAI, before_retry_hints_openai(legacy_wire))
    agent = (P / 'OpenAI/OpenAIAgentProvider.swift').read_text()
    for mode in ('true', 'false'):
        assert 'provider.streamRaw(body: body, isResponsesAPI: ' + mode + ')' in agent
    return '\n'.join([
        'import Foundation\n#if canImport(FoundationNetworking)\nimport FoundationNetworking\n#endif',
        'func AppLocalized(_ value: String) -> String { value }', enum, hints,
        *(declaration(api, x) for x in ['enum ProviderChatAPIError:', 'struct ProviderChatAPINoReplayFailure:', 'struct ProviderClientAdmissionRejection:']),
        declaration(keys, 'enum MultiKeyFailureKind:'), declaration(keys, 'enum ProviderServiceError {'),
        'enum CodexClientMask {', declaration(wire, '    static func isIdentityRejection('), '}',
        'struct Wire { enum Auth { case apiKey(String), other }; let authMode = Auth.other',
        declaration(wire, '    func mapHTTPError('),
        'func reject(_ http: HTTPURLResponse, _ body: String, _ gemini: Bool) throws {',
        'if gemini {', gm, '}', 'let response: URLResponse = http; let statusCode = http.statusCode',
        oa, '} }', CASES])


CASES = r'''
@main enum TestHints {
    static func check(_ gemini: Bool, _ status: Int, _ body: String,
                      _ expected: MultiKeyFailureKind, _ wait: Int?) {
        let http = HTTPURLResponse(url: URL(string: "https://example.invalid/")!, statusCode: status,
                                   httpVersion: nil, headerFields: ["rEtRy-AfTeR": "45"])!
        let hints = OrdinaryRetryHints()
        OrdinaryRetryHints.$current.withValue(hints) {
            do { try Wire().reject(http, body, gemini); fatalError("lost error") }
            catch let error as LLMError { precondition(MultiKeyFailureKind.classify(error) == expected) }
            catch { fatalError("changed type") }
        }
        precondition(hints.waitSeconds == wait && OrdinaryRetryHints.current == nil)
    }

    static func race() async {
        let shared = OrdinaryRetryHints()
        await OrdinaryRetryHints.$current.withValue(shared) {
            await withTaskGroup(of: Void.self) { group in
                for n in 1...64 {
                    group.addTask {
                        precondition(OrdinaryRetryHints.current === shared)
                        OrdinaryRetryHints.current?.record(retryAfter: String(n))
                        _ = shared.waitSeconds
                    }
                }
            }
            await Task {
                withUnsafeCurrentTask { $0?.cancel() }
                OrdinaryRetryHints.current?.record(retryAfter: "100")
            }.value
            shared.record(retryAfter: nil)
            shared.record(retryAfter: "4")
        }
        precondition(shared.waitSeconds == 64 && OrdinaryRetryHints.current == nil)
    }

    static func main() async {
        let now = Date(timeIntervalSince1970: 784111756.5)
        let vectors: [(String?, Int?)] = [
            (nil, nil), ("  ", nil), ("soon", nil), ("-1", nil), ("NaN", nil), ("12s", nil),
            ("0", 1), ("  7 ", 7), ("1.2", 2), ("30.00", 30), ("30.000000000000000001", 31),
            ("31", 31), (String(Int.max), Int.max), (String(repeating: "9", count: 512), Int.max),
            ("Sun, 06 Nov 1994 08:49:37 GMT", 21), ("Sunday, 06-Nov-94 08:49:37 GMT", 21),
            ("Sun Nov  6 08:49:37 1994", 21), ("Sun, 06 Nov 1994 08:48:37 GMT", 1)]
        for (raw, expected) in vectors {
            let hints = OrdinaryRetryHints()
            hints.record(retryAfter: raw, now: now)
            precondition(hints.waitSeconds == expected)
        }
        for gemini in [false, true] {
            check(gemini, 429, "per minute", .rateLimit, 45)
            check(gemini, 429, #"{"error":{"code":"insufficient_quota"}}"#, .quota, nil)
            check(gemini, 401, "denied", .credential, nil)
            check(gemini, 403, "denied", .forbidden, nil)
            check(gemini, 503, "busy", .transient, nil)
        }
        await race()
        print("ORDINARY_RETRY_HINTS_NATIVE_PASS")
    }
}
'''


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--emit-harness', action='store_true')
    args = parser.parse_args()
    source = harness()
    if args.emit_harness:
        print(source)
    else:
        print('STATIC PASS; exact inverse + extracted fixture:', len(source), 'chars; Swift NOTRUN')
