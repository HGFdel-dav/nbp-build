#!/usr/bin/env python3
"""Private GitHub entry, called only behind the reviewed non-public log boundary.
No retry, public artifact, updater publication, or default approval.
"""
from pathlib import Path
import os,platform,sys
import nbp_ci_context as ci

def main():
 ci.need(platform.system()=='Darwin' and platform.machine()=='arm64','host_not_approved')
 context=ci.from_environment(Path.cwd(),os.environ)
 context.authorize(Path.cwd(),os.environ,context.cfg['source']['commit'])
 # Import after validating the trusted, immutable private checkout context.
 import cm406_driver
 cm406_driver.main(ci=context)
 context.complete()

if __name__=='__main__':
 try:main()
 except (KeyboardInterrupt,SystemExit):raise
 except BaseException:
  # The supervising launcher owns private diagnostics and its own generic output.
  print('PRIVATE_BUILD_REFUSED',file=sys.stderr);raise SystemExit(1)
