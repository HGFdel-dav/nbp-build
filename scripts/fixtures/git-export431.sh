#!/bin/sh
# Report companion: read one raw blob or a NUL-delimited tree listing.
# Usage: sh git-export431.sh blob 'HEAD:path'  OR  sh git-export431.sh list HEAD
# Redirect stdout to a NEW file; discard partial output on failure/stop.
set -eu
usage() { echo 'usage: git-export431.sh (blob OBJECT | list TREE)' >&2; exit 2; }
[ "$#" = 2 ] || usage
case $2 in ''|-*) usage ;; esac
case $1 in
    blob) set -- cat-file blob "$2" ;;
    list) set -- ls-tree -rz "$2" -- ;;
    *) usage ;;
esac

# Never merge with caller-supplied command config or an alternate config probe.
# Ask Git itself about includes, system/global, repository and worktree config.
# Treat the five knobs as a unit: don't mix a chosen window with a smaller limit.
if [ -z "${GIT_CONFIG+x}${GIT_CONFIG_COUNT+x}${GIT_CONFIG_PARAMETERS+x}" ]; then
    keys=$(git --no-pager --no-lazy-fetch --no-optional-locks config --includes --name-only --list) || exit $?
    case $keys in
        *core.deltabasecachelimit*|*core.packedgitlimit*|*core.packedgitwindowsize*|*index.threads*|*checkout.workers*) ;;
        *) set -- -c core.deltaBaseCacheLimit=1m -c core.packedGitLimit=4m \
                  -c core.packedGitWindowSize=1m -c index.threads=1 -c checkout.workers=1 "$@" ;;
    esac
    unset keys
fi
exec git --no-pager --no-lazy-fetch --no-optional-locks "$@"
