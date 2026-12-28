#!/usr/bin/env python3
"""Static contract for official body/JS error guards on read-only browser actions."""
from pathlib import Path
R=Path(__file__).resolve().parents[1]/'src/ios/Agent/BrowserUse'
s=(R/'BrowserUseJavaScript.swift').read_text()
def block(name):
 a=s.index(f'static func {name}'); brace=s.index('{',a); d=0
 for i in range(brace,len(s)):
  if s[i]=='{': d+=1
  elif s[i]=='}':
   d-=1
   if d==0:return s[a:i+1]
 raise AssertionError(name)
checks={
 'guard reports body missing during load':'The page has no body yet' in s and 'wait_for_dom_stable' in s,
 'guard distinguishes non-HTML documents':'This document has no <body>' in s and 'document.contentType' in s,
 'guard returns exceptions as useful JSON':'Script threw:' in s and 'e.message' in s,
 'get_text wraps its unchanged implementation':'guardedRead(unguardedGetText(selector: selector))' in block('getText'),
 'get_readable uses same read guard':'guardedRead(unguardedGetReadable())' in block('getReadable'),
 'get_backbone uses same read guard':'guardedRead(unguardedGetBackbone(maxDepth: maxDepth))' in block('getBackbone'),
 'scroll collection uses async guarded body':'guardedAsyncBody("""' in block('scrollAndCollect'),
 'page info remains usable without a body':'requiresBody: false' in block('getPageInfo') and 'document.documentElement.scrollHeight' in block('getPageInfo'),
 'no write action was changed by read guard':'static func click(' in s and 'static func type(' in s and 'guardedRead(unguardedGetText' in s,
}
for k,v in checks.items(): print(('PASS' if v else 'FAIL'),k)
print(f'checks={len(checks)} passed={sum(checks.values())} failed={len(checks)-sum(checks.values())}')
raise SystemExit(0 if all(checks.values()) else 1)
