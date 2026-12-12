#!/bin/bash
set -o pipefail
NOTIFY_BIN=${NOTIFY_BIN:-/usr/local/emhttp/webGui/scripts/notify}
RUNTIME_DIR=${RUNTIME_DIR:-/var/tmp/storage.policy}

sp_notify() {
  local severity=${1:-normal} subject=${2:-Storage Policy} description=${3:-} key=${4:-generic}
  local cooldown=${NOTIFY_COOLDOWN_SECONDS:-1800} now last_file last=0 tmp
  mkdir -p "$RUNTIME_DIR/notify" 2>/dev/null || true
  last_file="$RUNTIME_DIR/notify/${key//[^A-Za-z0-9._-]/_}"
  now=$(date +%s)
  [[ -r "$last_file" ]] && read -r last < "$last_file" || true
  [[ "$last" =~ ^[0-9]+$ ]] || last=0
  (( now < last || now - last >= cooldown )) || return 0
  [[ -x "$NOTIFY_BIN" ]] || return 0
  if "$NOTIFY_BIN" -e "Storage Policy" -s "$subject" -d "$description" -i "$severity" >/dev/null 2>&1; then
    tmp="${last_file}.tmp.$$"
    if printf '%s\n' "$now" > "$tmp" 2>/dev/null; then mv -f -- "$tmp" "$last_file" 2>/dev/null || rm -f -- "$tmp"; fi
  fi
  return 0
}
