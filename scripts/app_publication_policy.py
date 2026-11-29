"""Explicit App394 exception; all public publisher entrypoints default build-only.
Repository writers are trusted. This is an auditable normal-entry policy, not
an attempt to make Python internal imports a security boundary.
"""
from pathlib import Path
import json
import app_release as p


def authorize(action, request=None):
    marker = p.ROOT / 'scripts/app-release-validation-only.json'
    # Missing, malformed, altered, or supposedly permissive markers NEVER allow.
    p.need(marker.is_file(), 'BUILD_VALIDATION_ONLY: required marker missing')
    p.need(p.sha(marker) == '64d6646b4dcb327ba7ede80d0d3c9dca7652a6847285028e4927522a318e4cf9',
           'BUILD_VALIDATION_ONLY: marker changed')
    m = json.loads(marker.read_text())
    p.need(m['publication_allowed'] is False and m['mode'] == 'build-verify-only'
           and m['build'] == 394, 'BUILD_VALIDATION_ONLY: marker semantics')
    p.need(action == 'publish-existing-394' and isinstance(request, dict)
           and set(request) == {'http', 'work', 'env', 'event'},
           'BUILD_VALIDATION_ONLY: explicit existing-artifact policy required')
    import publish_existing_394 as entry
    entry.context(request['env'], request['event'])
    c = entry.source_gate()
    ipa, manifest = entry.candidate(request['http'], Path(request['work']), c)
    return ipa, manifest, entry.COMMIT
