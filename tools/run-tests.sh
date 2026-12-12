#!/bin/bash
# Runs the functional test suite on an Unraid server (it needs btrfs, loop
# devices, PHP and rsync, and creates its sandbox in /tmp/sp-test).
# Nothing outside /tmp/sp-test and /tmp/sp-harness is touched.
#
# Usage: UNRAID_HOST=root@tower tools/run-tests.sh [section...]
#        sections: cache torrent deluge emergency controller backupcli backup
set -euo pipefail
cd "$(dirname "$0")/.."
HOST=${UNRAID_HOST:?set UNRAID_HOST, e.g. root@tower}
read -r -a SSH <<< "ssh ${SSH_OPTS:-}"
"${SSH[@]}" "$HOST" 'rm -rf /tmp/sp-harness && mkdir -p /tmp/sp-harness/plugin'
tar -C plugin -cf - . | "${SSH[@]}" "$HOST" 'tar -C /tmp/sp-harness/plugin --no-same-owner -xf - && chown -R root:root /tmp/sp-harness/plugin'
tar -C tests -cf - . | "${SSH[@]}" "$HOST" 'tar -C /tmp/sp-harness --no-same-owner -xf -'
"${SSH[@]}" "$HOST" "bash /tmp/sp-harness/run-tests.sh /tmp/sp-harness/plugin $*"
