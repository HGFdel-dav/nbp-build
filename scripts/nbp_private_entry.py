#!/usr/bin/env python3
"""Private GitHub entry, called only behind the reviewed non-public log boundary.
No retry, public artifact, updater publication, or default approval.
"""
from pathlib import Path
import os,platform,sys
import nbp_ci_context as ci
from nbp_early_diagnostic import phase

def main():
 with phase('entry.host'):
  ci.need(platform.system()=='Darwin' and platform.machine()=='x86_64','host_not_approved')
 with phase('entry.context'):
  context=ci.from_environment(Path.cwd(),os.environ)
 with phase('entry.authorize'):
  context.authorize(Path.cwd(),os.environ,context.cfg['source']['commit'])
 # Import after validating the trusted, immutable private checkout context.
 import cm406_driver
 try:
  cm406_driver.main(ci=context)
 except KeyboardInterrupt as exc:
  print(cm406_driver.failure_line(exc),file=sys.stderr,flush=True)
  raise SystemExit(130) from None
 except SystemExit as exc:
  print(cm406_driver.failure_line(exc),file=sys.stderr,flush=True)
  raise SystemExit(exc.code if type(exc.code) is int and 1<=exc.code<=255 else 1) from None
 except BaseException as exc:
  print(cm406_driver.failure_line(exc),file=sys.stderr,flush=True)
  raise SystemExit(1) from None
 context.complete()

if __name__=='__main__':
 try:main()
 except KeyboardInterrupt:
  print('NBP_FAILURE no_retry=true stage=preflight kind=cancelled',file=sys.stderr,flush=True)
  raise SystemExit(130) from None
 except SystemExit as exc:
  if exc.code==0:raise SystemExit(1) from None
  raise
 except BaseException:
  print('NBP_FAILURE no_retry=true stage=preflight kind=unexpected_error',file=sys.stderr,flush=True)
  raise SystemExit(1) from None
