#!/usr/bin/env python3
"""Offline SOURCE contracts + negative mutations. Never executes a substitute
URLPolicy. Shipping Swift behavior is covered only by the native fixture driver.
"""
from pathlib import Path
import argparse, hashlib, json, re, sys

ROOT = Path(__file__).resolve().parents[1]
p = argparse.ArgumentParser()
p.add_argument('--result', type=Path)
a = p.parse_args()
about = ROOT / 'src/ios/Views/Settings/AboutView.swift'
from single_repo_legacy_projection import historical_text
s = historical_text(about)
print("HISTORICAL435 response-field contracts; new public native fixtures run separately",flush=True)
fixtures = ROOT / 'scripts/private_update_fixtures'


def part(text, first, last):
    assert text.count(first) == 1 and text.count(last) == 1, (first, last)
    return text.split(first, 1)[1].split(last, 1)[0]


def contracts(text):
    policy = part(text, 'enum PrivateUpdateURLPolicy {', '/// Only typed stages')
    validate = part(policy, 'static func signedAssetRejection(', 'static func allowsSignedAsset(')
    disposition = part(policy, 'private static func dispositionFilename(', 'static func signedAssetRejection(')
    diag = part(text, 'enum PrivateUpdateDiagnostics {', '/// API redirect refusal')
    diag_code = re.sub(r'//[^\n]*', '', diag)
    location = part(text, 'static func location(', 'static func assetData(')
    fetch = part(text, 'private func fetchManifest()', 'nonisolated static func verifyFile(')
    fields = re.search(r'static let signedFields: Set<String> = \[(.*?)\]', policy, re.S)
    allowlist = re.findall(r'"([^"]+)"', fields.group(1)) if fields else []
    expected = {'sp', 'sv', 'sr', 'spr', 'se', 'st', 'skoid', 'sktid', 'skt', 'ske', 'sks', 'skv', 'sig', 'jwt', 'rsct', 'rscd', 'response-content-disposition', 'response-content-type'}
    return {
        'exact_18_query_fields': set(allowlist) == expected and len(allowlist) == len(expected),
        'HTTPS_fixed_host_no_authority_extras': all(x in validate for x in ['c.scheme == "https"', 'c.host == "release-assets.githubusercontent.com"', 'c.user == nil', 'c.password == nil', 'c.port == nil', 'c.fragment == nil']),
        'exact_repository_and_single_resource_path': all(x in validate for x in ['hasPrefix("/github-production-release-asset/\\(repositoryID)/")', '!c.percentEncodedPath.contains("%")', '!c.percentEncodedPath.contains("\\\\")', 'path.count == 4', 'UpdateManifest.isSafeAssetName(String(path[3]))']),
        'bounded_unique_query_and_unknown_rejected': all(x in validate for x in ['url.absoluteString.utf8.count <= 16384', 'items.count <= 32', 'Set(items.map(\\.name)).count != items.count', 'return .duplicate(name)', 'signedFields.contains($0.name)', 'else { return .unknownField }', 'value.utf8.count <= 4096', '(32...126).contains($0)']),
        'required_signature_HTTPS_scope_and_valid_expiry': all(x in validate for x in ['fields["sig"]', 'sig.utf8.count <= 1024', 'fields["spr"] == "https"', 'fields["se"]', 'ISO8601DateFormatter()', 'guard let expires, !requireUnexpired || expires > now']),
        'single_safe_disposition_filename': all(x in disposition for x in ['value.utf8.count <= 256', '(32...126).contains($0)', 'parts.count == 2', '== "attachment"', 'parameter.hasPrefix("filename=")', 'UpdateManifest.isSafeAssetName(name)']),
        'dispositions_and_aliases_bound_to_resource': all(x in validate for x in ['for field in ["rscd", "response-content-disposition"]', 'dispositionFilename(value)', 'name != assetName', 'Set(filenames).count <= 1']),
        'strict_MIME_length_type_and_alias_consistency': all(x in validate for x in ['for field in ["rsct", "response-content-type"]', 'value.utf8.count <= 64', '["application/octet-stream", "application/json", "application/zip", "application/x-itunes-ipa"].contains(value)', 'Set(types).count <= 1', 'hasSuffix(".ipa"), value == "application/json"']),
        'location_never_exports_credentials': all(x in location for x in ['!text.contains(credential.token)', '!(text.removingPercentEncoding ?? text).contains(credential.token)', 'text.utf8.count <= 16384', 'signedAssetRejection(url, assetName: assetName)', 'http: response.statusCode, rejection: rejection']),
        'actual_metadata_name_binding': all(x in text for x in ['assetName: list.name', 'assetName: asset.name', 'location(r, credential: credential, assetName: assetName)']),
        'read_only_check_never_authorizes_IPA': 'PrivateUpdateAPI.manifest(credential)' in fetch and 'signedDownload' not in fetch and 'downloadAfterCheck: false' in text and 'if downloadAfterCheck, fresh.build > self.build' in text and 'hasUpdate = manifest.build > build' in text,
        'persistent_typed_stage_HTTP_and_field': all(x in diag for x in ['AppLogger(category: "AppUpdate")', 'logger.warning(rejectionText(', 'stage.rawValue', 'rejection.fieldName', 'logger.error(', '(error as NSError).code']) and 'PrivateUpdateDiagnostics.received(stage: stage, http: result.1.statusCode)' in text,
        'logs_never_take_URL_body_or_error_description': all(x not in diag_code for x in ['localizedDescription', 'String(describing:', 'absoluteString', 'credential.token', 'headerFields', 'userInfo', 'error.domain']) and 'return signedFields.contains(name) ? name : "unknown"' in policy and 'NSLog("[AppUpdate]' not in text,
        'no_authenticated_redirect_and_fresh_CDN_request': text.count('completionHandler(nil)') >= 2 and 'Fresh request: never clone API headers' in policy and 'request.httpShouldHandleCookies = false' in policy,
        'cancel_background_integrity_install_still_present': all(x in text for x in ['task?.cancel()', 'preparationTask?.cancel()', 'record.authorizationBinding == credential.binding', 'received <= manifest.size', 'var hasher = SHA256()', 'hasher.finalize()', 'confirmUpdateInstall', 'cdn.expectedContentLength == manifest.size', 'assetName: record.manifest.ipa, requireUnexpired: false']),
    }

mutations = {
    'drop_content_disposition_allowlist': ('"response-content-disposition", "response-content-type"]', '"response-content-type"]'),
    'drop_content_type_allowlist': ('"response-content-disposition", "response-content-type"]', '"response-content-disposition"]'),
    'permit_HTTP': ('c.scheme == "https"', 'true'),
    'permit_foreign_host': ('c.host == "release-assets.githubusercontent.com"', 'true'),
    'permit_userinfo': ('c.user == nil', 'true'),
    'permit_port': ('c.port == nil', 'true'),
    'permit_fragment': ('c.fragment == nil', 'true'),
    'permit_other_repository': ('hasPrefix("/github-production-release-asset/\\(repositoryID)/")', 'hasPrefix("/github-production-release-asset/")'),
    'permit_encoded_path': ('!c.percentEncodedPath.contains("%")', 'true'),
    'permit_nested_resource': ('path.count == 4', 'path.count >= 4'),
    'permit_duplicate_query': ('Set(items.map(\\.name)).count != items.count', 'false'),
    'permit_unknown_field': ('signedFields.contains($0.name)', 'true'),
    'remove_URL_length_limit': ('url.absoluteString.utf8.count <= 16384', 'true'),
    'remove_query_value_limit': ('value.utf8.count <= 4096', 'true'),
    'remove_signature_limit': ('sig.utf8.count <= 1024', 'true'),
    'permit_non_HTTPS_spr': ('fields["spr"] == "https"', 'true'),
    'permit_expired_dispatch': ('expires > now', 'true'),
    'permit_multi_filename': ('parts.count == 2', 'parts.count >= 2'),
    'permit_inline_disposition': ('== "attachment"', '!= "never"'),
    'remove_disposition_length_limit': ('value.utf8.count <= 256', 'true'),
    'permit_unsafe_filename': ('UpdateManifest.isSafeAssetName(name)', 'true'),
    'ignore_expected_resource': ('name != assetName', 'false'),
    'ignore_disposition_alias_mismatch': ('Set(filenames).count <= 1', 'true'),
    'remove_MIME_length_limit': ('value.utf8.count <= 64', 'true'),
    'ignore_MIME_alias_mismatch': ('Set(types).count <= 1', 'true'),
    'remove_raw_credential_check': ('!text.contains(credential.token)', 'true'),
    'remove_encoded_credential_check': ('!(text.removingPercentEncoding ?? text).contains(credential.token)', 'true'),
    'ignore_manifest_name_binding': ('assetName: list.name', 'assetName: nil'),
    'ignore_IPA_name_binding': ('assetName: asset.name', 'assetName: nil'),
    'log_unknown_query_name': ('return signedFields.contains(name) ? name : "unknown"', 'return name'),
    'drop_persistent_log': ('AppLogger(category: "AppUpdate")', 'DiscardedLogger()'),
    'require_unexpired_completed_transfer': ('assetName: record.manifest.ipa, requireUnexpired: false', 'assetName: record.manifest.ipa'),
    'remove_query_item_limit': ('items.count <= 32', 'true'),
    'permit_control_characters': ('(32...126).contains($0)', 'true'),
    'permit_arbitrary_MIME': ('["application/octet-stream", "application/json", "application/zip", "application/x-itunes-ipa"].contains(value)', 'true'),
    'log_error_description': ('(error as NSError).code', 'error.localizedDescription'),
}
checks = contracts(s)
rows = []
for name, (old, new) in mutations.items():
    assert old in s, name
    rejected = not all(contracts(s.replace(old, new)).values())
    rows.append({'case': name, 'rejected': rejected})
f = (fixtures / 'ResponseFieldsFixtures.swift').read_text()
cases = re.findall(r'expect\("([^"]+)"', f) + re.findall(r'\("([^"]+)", normal\.absoluteString', f)
assert len(cases) >= 40 and len(cases) == len(set(cases))
driver = (ROOT / 'scripts/test_private_inapp_update.py').read_text()
assert "(HERE/'ResponseFieldsFixtures.swift').read_text()" in driver and 'host,stub,logger' in driver
assert 'PrivateUpdateAPI.manifest(current)' in (fixtures / 'TransportFixture.swift').read_text()
result = {'status': 'PASS_SOURCE_CONTRACTS' if all(checks.values()) and all(x['rejected'] for x in rows) else 'FAIL',
          'source_checks': checks, 'mutation_cases': rows,
          'fixture_inventory_only': cases + ['completion-after-expiry', 'unknown-field-name-redacted'],
          'fixture_execution': 'NOTRUN_NO_SWIFTC_OR_APPLE_SDK', 'swift_native': 'NOTRUN',
          'whole_updater_typecheck': 'NOTRUN', 'live_github': False, 'credentials_read': False,
          'real_download': False, 'device_install': False,
          'about_sha256': hashlib.sha256(about.read_bytes()).hexdigest()}
if a.result: a.result.write_text(json.dumps(result, ensure_ascii=False, indent=2) + '\n')
print(json.dumps(result, ensure_ascii=False, indent=2))
sys.exit(0 if result['status'] == 'PASS_SOURCE_CONTRACTS' else 1)
