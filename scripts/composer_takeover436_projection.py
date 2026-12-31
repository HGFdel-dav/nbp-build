"""Test-only exact inverse for approved build438 and 436 browser-menu changes.
Not a source baseline, general normalizer, Swift parser, or runtime proof.
Unknown build438 bytes are NEVER projected; the original full-file locks decide.
"""
from pathlib import Path
import hashlib
import subprocess

# Fixed 438 -> published 437 intervals, captured once from the approved merge.
# Reuse the same exact-digest/fixed-interval strategy as the completion checks.
# No diff/whitelist is generated at validation time and no product is changed.
CHAT_PATH = 'src/ios/Views/Chat/AIChatView.swift'
from swift438_compile_projection import before_compile_fix, REPAIRS
CHAT438_SHA = REPAIRS[CHAT_PATH][0]
PRE_REPAIR438_SHA = 'e768e4c5607601295856857428e6fc530ed3222b337c34da2bf5499b6f9e3fe6'
CHAT437_SHA = 'c10ba08bcd9063d1aaf9173909b1f7c9f1528d628eef9c5f7119b371eb9e18f1'
CHAT437_COMMIT = '5acdcf801bcd2485042601dd50242898aa864f9a'
CHAT438_REVERSE = (
    (350,351,350,350),(374,375,373,374),(380,381,379,379),
    (512,513,510,510),(572,573,569,569),(588,618,584,584),
    (623,625,589,589),(731,913,695,695),(923,929,705,706),
    (931,931,708,711),(1059,1070,839,839),(1075,1088,844,848),
    (1229,1230,989,990),(1259,1266,1019,1020),(1410,1414,1164,1164),
    (1428,1429,1178,1179),(1445,1446,1195,1196),(1447,1459,1197,1199),
    (1462,1466,1202,1202),(1469,1473,1205,1205),(1486,1493,1218,1227),
    (1494,1494,1228,1243),(1503,1504,1252,1253),(1511,1512,1260,1283),
    (1534,1538,1305,1308),(1543,1544,1313,1314),(1545,1548,1315,1317),
    (1552,1553,1321,1322),(1562,1565,1331,1331),(1780,1788,1546,1546),
    (1792,1807,1550,1550),(1940,1942,1683,1683),(1968,1970,1709,1709),
    (2029,2030,1768,1768),(2163,2164,1901,1901),(2182,2208,1919,1919),
    (2419,2424,2130,2132),(2459,2460,2167,2168),(2485,2487,2193,2194),
    (2494,2522,2201,2201),(2649,2653,2328,2330),(2656,2675,2333,2341),
    (2676,2677,2342,2343),(2701,2702,2367,2368),(2726,2727,2392,2393),
    (3330,3332,2996,2997),(3333,3342,2998,2998),(3349,3350,3005,3005),
    (3585,3589,3240,3241),(3688,3689,3340,3341),(3736,3737,3388,3389),
    (4123,4124,3775,3775),(4379,4380,4030,4030),(5437,5438,5087,5088),
    (5441,5442,5091,5092),(5443,5452,5093,5093),(5462,5487,5103,5104),
    (5511,5513,5128,5129),(5515,5516,5131,5131),(5787,5788,5402,5403),
    (5811,5812,5426,5427),(5818,5819,5433,5433),(6123,6128,5737,5740),
    (6181,6183,5793,5795),(6246,6247,5858,5859),(6248,6252,5860,5861),
    (6267,6268,5876,5877),(6284,6286,5893,5895),(6384,6385,5993,5994),
    (6386,6388,5995,5997),(6389,6408,5998,5999),(6457,6462,6048,6052),
    (6479,6480,6069,6070),(6483,6483,6073,6074),(6485,6486,6076,6076),
    (6497,6499,6087,6089),(6507,6509,6097,6099),(6619,6622,6209,6209),
    (6690,6695,6277,6281),(6696,6699,6282,6285),(6700,6714,6286,6286),
    (6782,6784,6354,6355),(6789,6792,6360,6362),(6810,6811,6380,6380),
    (6840,6842,6409,6409),(6868,6872,6435,6441),(6873,6878,6442,6447),
    (6886,6887,6455,6456),(6894,6894,6463,6465),(6896,6897,6467,6470),
    (7671,7672,7244,7244),(7680,7741,7252,7252),(7754,7757,7265,7267),
    (7759,7769,7269,7269),(7772,7773,7272,7273),(7782,7784,7282,7282),
    (7788,7800,7286,7296),(7820,7822,7316,7316),(7827,7844,7321,7323),
    (7846,7874,7325,7326),(7877,7880,7329,7330),(7881,7882,7331,7331),
    (7910,7911,7359,7360),(8549,8669,7998,7998),
)


def reviewed437_chat(text):
    """Recognize ONLY the complete pinned build438 source; drift is preserved.
    Mutants/unknown versions remain untouched for the old full-file assertions.
    The published437 bytes must independently match their fixed digest.
    """
    if hashlib.sha256(text.encode()).hexdigest() != CHAT438_SHA:
        return text
    text = before_compile_fix(CHAT_PATH, text, require_live=True)
    if hashlib.sha256(text.encode()).hexdigest() != PRE_REPAIR438_SHA:
        raise ValueError('pre-repair composer bytes changed')
    raw = subprocess.check_output(['git', 'show', CHAT437_COMMIT + ':' + CHAT_PATH],
                                  cwd=Path(__file__).resolve().parents[1])
    if hashlib.sha256(raw).hexdigest() != CHAT437_SHA:
        raise ValueError('published437 composer input changed')
    actual, prior = text.splitlines(True), raw.decode().splitlines(True)
    left, right = len(actual), len(prior)
    for i,j,k,l in reversed(CHAT438_REVERSE):
        if not (0 <= i <= j <= left and 0 <= k <= l <= right) or actual[i:j] == prior[k:l]:
            raise ValueError('invalid fixed build438 composer interval')
        actual[i:j] = prior[k:l]
        left, right = i,k
    result = ''.join(actual)
    if result.encode() != raw:
        raise ValueError('unprojected build438 composer bytes')
    return result

STATE_LINE = '    @State private var menuOwnsTakeover = false\n'
STATE_CONTEXT = '''    @State private var totalSessionCount: Int? = nil
    @State private var showBrowserSheet = false
    @State private var menuOwnsTakeover = false
    @State private var showTerminal = false
    @State private var terminalInitCommand: String?
'''
BROWSER_436 = '''        .sheet(isPresented: $showBrowserSheet, onDismiss: {
            // Closing after a takeover must resume any paused agent-loop or
            // mid-action continuation, not merely clear the presentation flag.
            guard menuOwnsTakeover else { return }
            menuOwnsTakeover = false
            if vm.browserTakeoverActive { vm.resumeFromBrowserTakeover() }
        }) {
            BrowserSheetView(pool: vm.browserTabPool, isAgentBusy: true,
                             takeoverActive: menuOwnsTakeover && vm.browserTakeoverActive, onTakeover: {
                guard !vm.browserTakeoverActive else { return }
                menuOwnsTakeover = true
                vm.browserTakeoverActive = true
            })
        }
'''
BROWSER_435 = '''        .sheet(isPresented: $showBrowserSheet) {
            BrowserSheetView(pool: vm.browserTabPool, isAgentBusy: vm.browserTabPool.isAgentBrowsing, onTakeover: {
                vm.browserTakeoverActive = true
            })
        }
'''
FILE_NEIGHBOR = '''        .sheet(isPresented: $showFileBrowser) {
            NavigationStack {
                let base = RootfsManager.shared.dataPath
                FileBrowserView(rootPath: base, initialPath: base.appendingPathComponent("var/minis"), rootLabel: "/")
            }
        }
'''
MODEL_NEIGHBOR = '        .sheet(isPresented: $showModelPicker) {\n'
VIEW_MARKER = 'struct AIChatView: View {'
BODY_MARKER = '    var body: some View {'
HOST_MARKER = 'private struct ComposerSurface: ViewModifier'


def _one(text, chunk, label):
    if text.count(chunk) != 1:
        raise ValueError('436 takeover exact ' + label + ' missing/duplicate')
    return text.index(chunk)


def reviewed435_chat(text):
    """Require BOTH intact reviewed changes at their original entry positions.
    Check all conditions before replacing anything; there is no partial/no-op path.
    Unchanged neighbor bytes are checked only, never erased or normalized.
    """
    if not isinstance(text, str):
        raise ValueError('436 takeover requires source text')
    text = reviewed437_chat(text)
    state = _one(text, STATE_CONTEXT, 'state context')
    _one(text, STATE_LINE, 'state line')
    browser = _one(text, BROWSER_436, 'browser sheet')
    file_sheet = _one(text, FILE_NEIGHBOR, 'file neighbor')
    model_sheet = _one(text, MODEL_NEIGHBOR, 'model neighbor')
    view = _one(text, VIEW_MARKER, 'view declaration')
    host = _one(text, HOST_MARKER, 'composer host declaration')
    body = text.find(BODY_MARKER, view + len(VIEW_MARKER))
    if body < 0 or not view < state < body < browser < host:
        raise ValueError('436 takeover outside reviewed state/body positions')
    if file_sheet + len(FILE_NEIGHBOR) != browser or browser + len(BROWSER_436) != model_sheet:
        raise ValueError('436 takeover outside reviewed browser neighbors')
    if text.count('menuOwnsTakeover') != STATE_CONTEXT.count('menuOwnsTakeover') + BROWSER_436.count('menuOwnsTakeover'):
        raise ValueError('436 takeover unexpected ownership identifier')
    return text.replace(STATE_LINE, '', 1).replace(BROWSER_436, BROWSER_435, 1)


def negative_cases(text):
    """Mutation inputs the local caller must prove the inverse rejects/preserves."""
    cases = {
        'missing-state': text.replace(STATE_LINE, '', 1),
        'missing-sheet': text.replace(BROWSER_436, '', 1),
        'duplicate-state': text.replace(STATE_LINE, STATE_LINE + STATE_LINE, 1),
        'duplicate-sheet': text.replace(BROWSER_436, BROWSER_436 + BROWSER_436, 1),
        'partial-owner-guard': text.replace('guard menuOwnsTakeover else { return }', 'guard true else { return }', 1),
        'partial-resume': text.replace('vm.resumeFromBrowserTakeover()', 'vm.browserTakeoverActive = false', 1),
        'partial-agent-busy-gate': text.replace('isAgentBusy: true', 'isAgentBusy: false', 1),
        'fake-copy-in-composer': text.replace(BROWSER_436, BROWSER_435, 1).replace(
            '            .modifier(ComposerSurface(',
            '            /*\\n' + BROWSER_436 + '            */\\n            .modifier(ComposerSurface(', 1),
        'fake-copy-in-host-comment': text.replace(BROWSER_436, '', 1).replace(
            HOST_MARKER, '/*\n' + BROWSER_436 + '*/\n' + HOST_MARKER, 1),
    }
    return cases.items()
