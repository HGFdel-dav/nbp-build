"""Explicit manual existing-artifact exception; all public publisher entrypoints default build-only.
Repository writers are trusted. This is an auditable normal-entry policy, not
an attempt to make Python internal imports a security boundary.
"""
from pathlib import Path
import json
import app_release as p


def authorize(action, request=None):
    marker = p.ROOT / 'scripts/app-release-validation-only.json'
    p.need(marker.is_file(), 'BUILD_VALIDATION_ONLY: required marker missing')
    m = json.loads(marker.read_text())
    p.need(m.get('publication_allowed') is False and m.get('mode') == 'build-verify-only',
           'BUILD_VALIDATION_ONLY: marker semantics')
    if action == 'publish-single-repo-verified':
        p.need(isinstance(request, dict) and request.get('action') == action,
               'explicit fixed single-repository publication required')
        import single_repo_release as entry
        return entry.candidate(request)
    if action == 'publish-cloud-verified':
        p.need(isinstance(request, dict) and request.get('action') == action
               and 'source_api' in request and 'host' in request,
               'exact private cloud handoff request required')
        import cloud_release_candidate as entry
        return entry.candidate(request['source_api'], request['host'], request)
    if action == 'publish-verified-app427':
        p.need(m.get('build') == 427, 'BUILD_VALIDATION_ONLY: 427 marker required')
        p.need(isinstance(request, dict) and set(request) == {
            'action', 'http', 'host', 'work', 'env', 'grant', 'ipa', 'archives'}
            and request['action'] == action, 'explicit exact 427 artifact request required')
        import publish_verified_app427 as entry
        return entry.candidate(request['http'], request['host'], Path(request['work']),
                               request['env'], request['grant'], request['ipa'], request['archives'])
    if action == 'publish-codemagic-407':
        p.need(m.get('build') == 407 and request == {'action': 'publish-codemagic-407'},
               'explicit Codemagic 407 private-channel permission required')
        import cm406_channel
        return cm406_channel.candidate()
    if action == 'publish-existing-395':
        p.need(m.get('build') == 395, 'BUILD_VALIDATION_ONLY: marker build mismatch')
        p.need(isinstance(request, dict) and set(request) == {'action', 'http', 'work', 'env', 'event'},
               'BUILD_VALIDATION_ONLY: explicit existing-artifact policy required')
        import publish_existing_395 as entry
        entry.context(request['env'], request['event'])
        c = entry.source_gate()
        ipa, manifest = entry.candidate(request['http'], Path(request['work']), c)
        return ipa, manifest, entry.COMMIT
    p.need(p.sha(marker) == '64d6646b4dcb327ba7ede80d0d3c9dca7652a6847285028e4927522a318e4cf9',
           'BUILD_VALIDATION_ONLY: marker changed')
    p.need(m.get('build') == 394, 'BUILD_VALIDATION_ONLY: marker semantics')
    p.need(action == 'publish-existing-394' and isinstance(request, dict)
           and set(request) == {'http', 'work', 'env', 'event'},
           'BUILD_VALIDATION_ONLY: explicit existing-artifact policy required')
    import publish_existing_394 as entry
    entry.context(request['env'], request['event'])
    c = entry.source_gate()
    ipa, manifest = entry.candidate(request['http'], Path(request['work']), c)
    return ipa, manifest, entry.COMMIT
