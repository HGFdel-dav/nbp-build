#!/usr/bin/env bash
# Run after ci_verify_lyrics_ipa.py from the verified source checkout.
set -euo pipefail
umask 077
if [[ $# != 2 || $2 != *.cms ]]; then
  echo 'Usage: seal_origin_ipa.sh VERIFIED.ipa OUTPUT.cms' >&2
  exit 2
fi
scripts=$(cd "$(dirname "$0")" && pwd -P)
openssl=/usr/bin/openssl
if [[ $(uname -s) == Darwin ]]; then
  for candidate in /opt/homebrew/opt/openssl@3/bin/openssl /usr/local/opt/openssl@3/bin/openssl; do
    if [[ -x $candidate ]]; then openssl=$candidate; break; fi
  done
fi
exec python3 -IB - "$scripts" "$openssl" "$1" "$2" <<'PY'
import hashlib
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile

scripts, openssl, ipa, output = map(Path, sys.argv[1:])
root = scripts.parent
cert = scripts / 'origin-ipa-recipient.pem'
sums = ipa.with_name('SHA256SUMS')
receipt = ipa.with_name('ipa-verification.json')
config = scripts / 'app-release.json'
for path in (ipa, receipt, sums, cert, config):
    if path.is_symlink() or not path.is_file():
        sys.exit(f'Missing or unsafe input: {path.name}')
if os.path.lexists(output):
    sys.exit('Delivery destination already exists')

commit = subprocess.check_output(['git', '-C', root, 'rev-parse', 'HEAD'], text=True).strip()
if os.environ.get('GITHUB_ACTIONS') == 'true':
    if commit != os.environ.get('GITHUB_SHA'):
        sys.exit('Checkout differs from the workflow commit')
    for name in ('seal_origin_ipa.sh', cert.name, 'app_release.py', config.name):
        blob = subprocess.check_output(['git', '-C', root, 'show', f'{commit}:scripts/{name}'])
        if blob != (scripts / name).read_bytes():
            sys.exit(f'Delivery input differs from the workflow commit: {name}')

pem = cert.read_bytes()
if hashlib.sha256(pem).hexdigest() != '5844a01d4ad67d0eaedba740e8928a6d76b3ca9b03abedbfbf1e6c6274b736ed':
    sys.exit('Recipient certificate SHA256 mismatch')
sys.path.insert(0, str(scripts))
import app_release

report = json.loads(receipt.read_bytes())
verified = app_release.verify_ipa(ipa, report, sums, app_release.config(config), commit)
digest = verified['sha256']
if sums.read_bytes() != f'{digest}  {ipa.name}\n'.encode():
    sys.exit('Expected one exact SHA256SUMS record')

with tempfile.TemporaryDirectory(prefix='.origin-ipa-', dir=output.parent) as tmp:
    recipient = Path(tmp) / 'recipient.pem'
    recipient.write_bytes(pem)
    sealed = Path(tmp) / 'sealed.cms'
    command = [openssl, 'cms', '-encrypt', '-binary', '-stream', '-outform', 'DER',
               '-aes-256-cbc', '-out', sealed, '-recip', recipient,
               '-keyopt', 'rsa_padding_mode:oaep', '-keyopt', 'rsa_oaep_md:sha256']
    hashed = hashlib.sha256()
    with ipa.open('rb') as source, subprocess.Popen(command, stdin=subprocess.PIPE) as cms:
        with cms.stdin as sink:
            for chunk in iter(lambda: source.read(1024 * 1024), b''):
                sink.write(chunk)
                hashed.update(chunk)
        if cms.wait() != 0 or sealed.stat().st_size <= verified['size']:
            sys.exit('CMS encryption failed')
    if hashed.hexdigest() != digest:
        sys.exit('IPA changed while sealing')
    os.link(sealed, output)  # Atomic publication; never replaces an earlier delivery.
print(f'Sealed verified IPA {ipa.name} SHA256 {digest}')
PY
