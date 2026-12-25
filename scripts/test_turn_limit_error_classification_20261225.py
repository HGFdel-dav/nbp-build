#!/usr/bin/env python3
"""Offline contract for all service-side turn-limit auto-compaction triggers.

The Python classifier is an independent reference for the reviewed boundary;
production Swift still needs the Apple/native CI tier. No network or device.
"""
from __future__ import annotations
import json
import re
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
COMPACTION = ROOT / 'src/ios/Providers/ProviderTurnCompaction.swift'
OPENAI = ROOT / 'src/ios/Providers/OpenAI/OpenAIProvider.swift'

ZH = '当前会话已达 100 轮上限，请新开会话继续（前面已完成对话不受影响）'

def explicit_message(message: str) -> bool:
    normalized = ' '.join(message.replace('\u00a0', ' ').replace('\u3000', ' ').split())
    patterns = [
        r'(?i)^(?:当前\s*)?(?:会话|对话|线程)\s*(?:已达|已达到|超过)\s*\d{1,6}\s*(?:轮|回合|次)\s*(?:上限|限制)(?:[，。.!！].*)?$',
        r'(?i)^(?:the\s+)?current\s+(?:session|conversation|thread)\s+(?:has\s+)?(?:reached|hit|exceeded)\s+(?:the\s+)?(?:maximum|limit|cap)\s+(?:of\s+)?\d{1,6}\s*(?:turns?|rounds?)(?:[.!].*)?$',
        r'(?i)^(?:(?:the\s+)?current\s+|this\s+|the\s+)?(?:session|conversation|thread)\s+(?:has\s+)?(?:reached|hit|exceeded)\s+(?:(?:the|its)\s+)?(?:maximum|limit|cap)\s*(?:of|is|:)?\s*\d{1,6}\s*-?\s*(?:turns?|rounds?)(?:[.!].*)?$',
        r'(?i)^(?:(?:the\s+)?current\s+|this\s+|the\s+)?(?:session|conversation|thread)\s+(?:has\s+)?(?:reached|hit|exceeded)\s+(?:(?:the|its)\s+)?\d{1,6}\s*-?\s*(?:turns?|rounds?)\s*(?:limit|maximum|cap)(?:[.!].*)?$',
    ]
    return any(re.search(p, normalized) for p in patterns)

def classify(status: int, body: str):
    if status not in (400, 409, 422) or len(body.encode()) > 16384:
        return None
    try: root = json.loads(body)
    except Exception: return None
    error = root.get('error') if isinstance(root, dict) else None
    if not isinstance(error, dict): return None
    code, typ = error.get('code'), error.get('type')
    message = error.get('message') if isinstance(error.get('message'), str) else ''
    symbolic = code == 'session_turn_limit_exceeded' or typ == 'session_turn_limit_exceeded'
    compat = (code == 'invalid_request_error' or typ == 'invalid_request_error') and explicit_message(message)
    if not (symbolic or compat): return None
    limit = error.get('limit') if isinstance(error.get('limit'), int) else None
    patterns = [
        r'(?i)(?:replied|responded|limit|maximum|max|cap)\s*(?:of|is|:)?\s*(\d{1,6})\s*turns?',
        r'(?i)(?:reached|hit|exceeded)\s+(?:the\s+)?(\d{1,6})\s*-\s*turns?\s+(?:limit|maximum|cap)',
        r'(?:会话|对话|线程)\s*(?:已达|已达到|超过)\s*(\d{1,6})\s*(?:轮|回合|次)',
    ]
    m = next((re.search(p, message) for p in patterns if re.search(p, message)), None)
    limit = int(m.group(1)) if m else None
    return limit

def check(name, value):
    print(('PASS ' if value else 'FAIL ') + name)
    return value

def main():
    cases = [
        ('real Chinese invalid_request_error', 400, {'code':'invalid_request_error','type':'invalid_request_error','message':ZH}, 100, True),
        ('Chinese no spaces', 400, {'code':'invalid_request_error','message':'当前会话已达100轮上限'}, 100, True),
        ('English maximum', 422, {'type':'invalid_request_error','message':'The current session has reached its maximum of 100 turns.'}, 100, True),
        ('English hyphen limit', 400, {'code':'invalid_request_error','message':'This conversation has reached the 100-turn limit.'}, 100, True),
        ('Chinese reported limit 104 is preserved', 400, {'code':'invalid_request_error','message':'当前会话已达104轮上限'}, 104, True),
        ('English reported limit 105 is preserved', 400, {'type':'invalid_request_error','message':'The current session has reached its maximum of 105 turns.'}, 105, True),
        ('existing symbolic code generic message', 409, {'code':'session_turn_limit_exceeded','message':'server limit'}, None, True),
        ('ordinary invalid request is not turn limit', 400, {'code':'invalid_request_error','message':'The request is invalid.'}, None, False),
        ('bare number is not enough', 400, {'code':'invalid_request_error','message':'100 turns were used.'}, None, False),
        ('context length is not turn limit', 400, {'type':'invalid_request_error','message':'maximum context length is 100000 tokens'}, None, False),
        ('wrong status is not turn limit', 500, {'code':'invalid_request_error','message':ZH}, None, False),
        ('wrong structured code with Chinese text', 400, {'code':'context_length_exceeded','message':ZH}, None, False),
        ('turn word without session context', 400, {'code':'invalid_request_error','message':'maximum of 100 turns'}, None, False),
    ]
    ok = True
    for name,status,error,want,accepted in cases:
        got=classify(status,json.dumps({'error':error},ensure_ascii=False))
        ok &= check(name, (got == want) if accepted else got is None)
    src=COMPACTION.read_text(); api=OPENAI.read_text()
    ok &= check('Swift keeps symbolic and compatibility branches', 'session_turn_limit_exceeded' in src and 'invalid_request_error' in src and 'hasExplicitTurnLimitMessage' in src)
    ok &= check('Swift normalizes Unicode whitespace', 'replacingOccurrences(of: "\\u{00A0}"' in src and 'replacingOccurrences(of: "\\u{3000}"' in src)
    ok &= check('chat stream path no longer gates parsing on recovery summary', 'if ProviderTurnRun.isRecoverySummary,\n                   let rejection = ProviderTurnLimitRejection.parse' not in api)
    ok &= check('both OpenAI paths call the classifier', api.count('ProviderTurnLimitRejection.parse(status: statusCode, body: body)') >= 2)
    print(f'checks={len(cases)+4} passed={sum(1 for _ in []) if False else "see above"} result={"PASS" if ok else "FAIL"}')
    return 0 if ok else 1
if __name__ == '__main__': raise SystemExit(main())
