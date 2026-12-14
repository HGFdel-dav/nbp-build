#!/usr/bin/env python3
"""426 i18n snapshot: read-only Python static checks. NOT a Swift/UI test."""
import hashlib
import json
import re
from pathlib import Path

W = Path(__file__).resolve().parents[1] / 'src/ios'
O = Path('/tmp/official-openminis-1.16/extracted/src/ios')
CAT = 'Localizable.xcstrings'
OLD = '5edb583bb2772d6ac270113f512329a2b76add74b4c4a38b8e4a22e61fac565f'
HEAD = b'{\n  "sourceLanguage" : "en",\n  "strings" : {\n'
TAIL = b'\n  },\n  "version" : "1.0"\n}'
RTL = ('ar', 'fa')
LOCAL = {'Search Messages', 'Search current chat…', 'Search messages in this chat', 'No matching messages'}


def require(ok, msg):
    if not ok:
        raise AssertionError(msg)


def unique(pairs):
    obj = dict(pairs)
    require(len(pairs) == len(obj), 'duplicate JSON field')
    return obj


def entries(path):
    if path.resolve() == (W / CAT).resolve():
        # The new display/restore labels have their own fixed exact layer and
        # English/Chinese coverage tests. Recover the unmodified historical
        # catalog so this old RTL baseline still checks every original byte.
        import tempfile
        from test_completion_projection_20261215 import project_completion428
        recovered = project_completion428('src/ios/Localizable.xcstrings', path.read_text())
        with tempfile.TemporaryDirectory(prefix='completion-catalog-') as tmp:
            prior = Path(tmp) / CAT
            prior.write_text(recovered)
            yield from entries(prior)
        return
    # Keep only a 64 KiB window, one key object and a set of key names.
    seen = set()
    with path.open('rb') as f:
        require(f.read(len(HEAD) + 5) == HEAD + b'    "', 'header')
        buf = b''
        while True:
            block = f.read(65536)
            if block:
                parts = (buf + block).split(b',\n    "')
                buf = parts.pop()
                require(len(buf) < 524288, 'unexpected record size')
            else:
                require(buf.endswith(TAIL), 'footer')
                parts = [buf[:-len(TAIL)]]
            for part in parts:
                raw = b'    "' + part
                ((key, obj),) = json.loads(b'{' + raw + b'}', object_pairs_hook=unique).items()
                require(key not in seen, 'duplicate catalog key')
                seen.add(key)
                yield key, obj.get('localizations', {}), raw
            if not block:
                return


def signature(value):
    args = re.findall(r'%(?:(\d+)\$)?([-+.\d]*[lhz]*[@dfisuc])', value.replace('%%', ''))
    return sorted((int(pos) if pos else i, kind) for i, (pos, kind) in enumerate(args, 1))


def translations(key, loc, langs):
    english = loc.get('en', {}).get('stringUnit', {}).get('value', key)
    for lang in langs:
        unit = loc.get(lang, {}).get('stringUnit', {})
        value = unit.get('value', '')
        require(unit.get('state') == 'translated' and value.strip(), f'{key}: missing {lang}')
        require(signature(value) == signature(english), f'{key}: unexpected {lang} placeholders')


def strip_added(raw, loc):
    # Strip ONLY the two inserted members; preserve every other original byte.
    pair = {lang: loc[lang] for lang in RTL}
    lines = json.dumps(pair, ensure_ascii=False, indent=2, separators=(',', ' : ')).splitlines()[1:-1]
    inserted = ('\n' + '\n'.join('      ' + line for line in lines) + ',').encode()
    start = b'"localizations" : {'
    require(raw.count(start + inserted) == 1, 'non-additive change')
    return raw.replace(start + inserted, start, 1)


def digest(obj):
    return hashlib.sha256(json.dumps(obj, sort_keys=True, ensure_ascii=False).encode()).digest()


def catalog():
    old = hashlib.sha256(HEAD)
    actual = hashlib.sha256(HEAD)
    parent_added = {
        'Could not safely read the existing variables. Unlock the device and review the import again.',
        'Could not safely read the variables. Nothing was exported.',
        'Could not safely save this variable. Review the import again.',
        'Import failed and the previous value could not be verified. Check this variable before retrying.',
        'Import not saved; the previous value was restored.',
        'Invalid name or unsupported value',
        'Value contains characters unsupported by this version',
    }
    parent_seen = set()
    pairs, added, existing = {}, set(), set()
    for i, (key, loc, raw) in enumerate(entries(W / CAT)):
        actual.update((b',\n' if i else b'') + raw)
        if i < 2633:
            existing.add(key)
            if any(lang in loc for lang in RTL):
                translations(key, loc, RTL)
                raw = strip_added(raw, loc)
            old.update((b',\n' if i else b'') + raw)
        elif key in parent_added:
            parent_seen.add(key)
            translations(key, loc, ('en', 'zh-Hans', 'zh-Hant'))
        else:
            added.add(key)
            translations(key, loc, ('en', 'zh-Hans', 'zh-Hant', *RTL))
        if 'ar' in loc:
            pairs[key] = digest([loc[x] for x in RTL])
    old.update(TAIL)
    actual.update(TAIL)
    require(old.hexdigest() == OLD, 'original fields or original bytes changed')
    require(len(added) == 73 and len(pairs) == 2416, 'coverage changed')
    require(parent_seen == parent_added, 'one of the seven parent safety messages is missing')
    print('PASS seven parent safety messages checked separately (en/zh-Hans/zh-Hant)')
    require({'Search in Chat', 'Search this chat', 'Result %lld of %lld', 'Import %lld Variable(s)',
             'Export Variables', 'Import Variables', 'Added %lld, overwritten %lld, skipped %lld.'} <= added,
            'feature keys missing')
    print('PASS 2633 original keys recovered byte-for-byte:', old.hexdigest())
    print('PASS 73 added en/zh-Hans/zh-Hant/ar/fa; 2416 RTL pairs. SHA256:', actual.hexdigest())
    if (O / CAT).exists():
        matches, official_added = set(), set()
        for key, loc, _ in entries(O / CAT):
            if key in added:
                official_added.add(key)
            if (key in existing or key in added) and 'ar' in loc:
                require(digest([loc[x] for x in RTL]) == pairs.get(key), 'official RTL drift: ' + key)
                if key in existing:
                    matches.add(key)
        require(len(matches) == 2339 and len(official_added) == 51, 'official key counts')
        require((existing & set(pairs)) - matches == LOCAL, 'unexpected local RTL rows')
        print('PASS 2339 official RTL pairs + 4 local pairs on old keys; 51 official + 22 adapted new keys')
    else:
        print('SKIP official source comparison: snapshot not available')


def direction(code):
    guard = 'guard view.markedTextRange == nil, !updating else { return }'
    require(guard in code and code.index(guard) < code.index('storage.addAttribute('), 'IME guard')
    for token in ['firstStrong(in: text)', 'text.isEmpty ? AppLayoutDirection.appTextIsRightToLeft : rtl',
                  'case 0x200F, 0x061C:', '.baseWritingDirection', 'leftToRightTokenRanges(in: text)',
                  'NSMaxRange(range) <= full.length', 'rtl != wantsRTL || replaced']:
        require(token in code, 'missing ' + token)
    require(not re.search(r'view\.(?:text|attributedText|selectedRange)\s*=(?!=)|unmarkText\(|\.appearance\(', code),
            'direction must not modify text, selection, composition or global UI')


def inspect_swift():
    ui = (W / 'Views/Chat/ChatInputBar.swift').read_bytes()
    rest = [line for line in ui.splitlines(keepends=True)
            if b'composerDirection' not in line and b'if AppLayoutDirection.appTextIsRightToLeft' not in line]
    require(ui.count(b'composerDirection.update(') == 3 and ui.count(b'composerDirection') == 4, 'composer sites')
    require(hashlib.sha256(b''.join(rest)).hexdigest() ==
            '62c33e9466edc5d1884f24259eb14e18fbb3fad75f4a85d47f269649cafd5e5e', 'other composer bytes changed')
    loc = (W / 'Shared/AppLocalization.swift').read_bytes()
    before = loc[:loc.index(b'// The picker swaps bundles live.')] + loc[loc.index(b'/// Localized string that follows'):]
    require(hashlib.sha256(before).hexdigest() ==
            'b5b0748e0fa61365a471490ebbfd6dc164fd8b3b1693cdb66c9907123cd1e956', 'other localization bytes changed')
    require(b'preferredLocalizations.first' in loc and b'forKey: "appLanguage"' in loc, 'launch / picker lookup')
    code = (W / 'Shared/ContentDirection.swift').read_text()
    direction(code)
    print('PASS only five composer lines added; original AppLocalization retained; static direction guards')
    picker = (W / 'Views/ContentView.swift').read_text()
    require('ForEach(supportedLanguages)' in picker and 'Bundle.setLanguage(' in picker, '426 picker path')
    print('INFO 426 picker IDs found:', [l for l in RTL if f'LanguageOption(id: "{l}"' in picker])
    return code


def permissions():
    def keys(raw):
        return sorted(re.findall(rb'^"([^"]+)"\s*=', raw, re.M))
    base = keys((W / 'en.lproj/InfoPlist.strings').read_bytes())
    for lang in RTL:
        rel = f'{lang}.lproj/InfoPlist.strings'
        raw = (W / rel).read_bytes()
        require(keys(raw) == base and len(set(base)) == 18, rel)
        if (O / CAT).exists():
            require(raw == (O / rel).read_bytes(), 'not official: ' + rel)
        print('PASS', rel, '18 permission keys', hashlib.sha256(raw).hexdigest())


def negative(code):
    def reject(name, check):
        try:
            check()
        except AssertionError:
            print('PASS rejected:', name)
            return
        raise AssertionError('accepted bad fixture: ' + name)
    reject('duplicate locale', lambda: unique([('ar', {}), ('ar', {})]))
    reject('missing Persian', lambda: translations('Test', {}, ['fa']))
    bad = {'ar': {'stringUnit': {'state': 'translated', 'value': '%@'}}}
    reject('wrong format argument', lambda: translations('Result %lld', bad, ['ar']))
    reject('missing IME guard', lambda: direction(code.replace('view.markedTextRange == nil', 'true')))
    reject('caret mutation', lambda: direction(code + '\nview.selectedRange = old'))
    reject('text replacement', lambda: direction(code + '\nview.text = text'))
    reject('missing range bound', lambda: direction(code.replace('<= full.length', '>= full.length')))
    reject('global appearance', lambda: direction(code + '\nUIView.appearance()'))


if __name__ == '__main__':
    print('PYTHON STATIC ONLY; no Swift compilation, execution, build or device tests')
    permissions()
    negative(inspect_swift())
    catalog()
    print('PASS static i18n snapshot and 8 in-memory negative cases')
