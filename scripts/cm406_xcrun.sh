#!/bin/bash
# Only explicit iPhone device requests change SDK. Host tools and the simulator stay on Xcode.
set -euo pipefail
args=("$@")
for ((i=0; i<${#args[@]}; ++i)); do
  if [[ ${args[i]} == --sdk || ${args[i]} == -sdk ]]; then
    if (( i+1 < ${#args[@]} )) && [[ ${args[i+1]} == iphoneos || ${args[i+1]} == iphoneos15.5 ]]; then
      : "${MINIS_IOS_SDK:?missing pinned iPhone SDK}"
      test -d "$MINIS_IOS_SDK"; args[i+1]="$MINIS_IOS_SDK"
    fi
  fi
done
exec /usr/bin/xcrun "${args[@]}"
