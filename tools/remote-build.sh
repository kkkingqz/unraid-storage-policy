#!/bin/bash
# Builds the plugin on an Unraid server over SSH and copies dist/ back.
# With --install it also installs the built plugin on that server.
#
# Usage: UNRAID_HOST=root@tower tools/remote-build.sh VERSION [--install]
#        (SSH_OPTS="-i ~/.ssh/key" for a specific key)
set -euo pipefail
cd "$(dirname "$0")/.."
VERSION=${1:?usage: UNRAID_HOST=root@server tools/remote-build.sh VERSION [--install]}
HOST=${UNRAID_HOST:?set UNRAID_HOST, e.g. root@tower}
read -r -a SSH <<< "ssh ${SSH_OPTS:-}"
dir=/tmp/storage-policy-build.$$
tar -cf - plugin package tools CHANGELOG.md | "${SSH[@]}" "$HOST" "rm -rf $dir && mkdir -p $dir && tar -C $dir -xf - && bash $dir/tools/build.sh '$VERSION'"
mkdir -p dist
"${SSH[@]}" "$HOST" "tar -C $dir -cf - dist" | tar -xf -
if [[ "${2:-}" == --install ]]; then
  "${SSH[@]}" "$HOST" "plugin install $dir/dist/storage.policy.plg"
fi
"${SSH[@]}" "$HOST" "rm -rf $dir"
ls -l dist/
