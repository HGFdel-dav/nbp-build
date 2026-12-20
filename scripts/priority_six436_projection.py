"""Exact inverse of the two approved 436 CI additions; old 435 locks stay fixed."""
import hashlib
PRIOR_SHA = 'dd6067c2da4ca7107a430e957ead075ca81db2d0a60d901af271e6be5ae4dcb7'
CURRENT_SHA = '7836e22ff09aac7938b277ae3f41865ea5f09f2f82324d14a5f93e51b93efe99'
ADDITIONS = (
'''          python3 -B scripts/test_priority_six_local_20261220.py
          "$RUNNER_TEMP/openminis-workflow-tools/bin/python" scripts/test_priority_six_ci_436.py
''',
'''      - name: Verify first-six native recovery and secret-decoding policies
        if: env.APP_MODE == 'build'
        run: |
          set -euo pipefail
          python3 -B scripts/test_priority_six_local_20261220.py --require-native --emit-native ci-evidence/priority-six/main.swift --result ci-evidence/priority-six/native.json
          "$RUNNER_TEMP/openminis-workflow-tools/bin/python" scripts/test_priority_six_ci_436.py
''',
)
def reviewed435_workflow(raw):
    digest = hashlib.sha256(raw).hexdigest()
    if digest == PRIOR_SHA: return raw
    if digest != CURRENT_SHA: raise ValueError('unreviewed 436 workflow delta')
    for text in ADDITIONS:
        chunk = text.encode()
        if raw.count(chunk) != 1: raise ValueError('436 workflow exact addition missing/duplicate')
        raw = raw.replace(chunk, b'', 1)
    if hashlib.sha256(raw).hexdigest() != PRIOR_SHA:
        raise ValueError('436 inverse differs from reviewed 435 workflow')
    return raw
