"""Test-only exact inverse of the two reviewed 436 browser-menu changes.
Not a source baseline, general normalizer, Swift parser, or runtime proof.
Every other byte is left for the original composer checks to inspect.
"""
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
