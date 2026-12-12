#!/bin/bash
set -euo pipefail
SELF_DIR=$(cd "$(dirname "$0")" && pwd)
PLUGIN_DIR=$(cd "$SELF_DIR/../.." && pwd)
# shellcheck source=/dev/null
source "$PLUGIN_DIR/lib/common.sh"
sp_load_config

COOKIE=""; USER_FILE=""; PASS_FILE=""
cleanup(){ [[ -n "$COOKIE" ]] && rm -f -- "$COOKIE"; [[ -n "$USER_FILE" ]] && rm -f -- "$USER_FILE"; [[ -n "$PASS_FILE" ]] && rm -f -- "$PASS_FILE"; }
trap cleanup EXIT
QBT_CURL_TIMEOUT=(--connect-timeout 10 --max-time 60)

qbt_login() {
  sp_require_cmd "$CURL_BIN"
  COOKIE=$(mktemp "${TMPDIR:-/tmp}/storage-policy-qbt-cookie.XXXXXX")
  USER_FILE=$(mktemp "${TMPDIR:-/tmp}/storage-policy-qbt-user.XXXXXX")
  PASS_FILE=$(mktemp "${TMPDIR:-/tmp}/storage-policy-qbt-pass.XXXXXX")
  chmod 0600 "$COOKIE" "$USER_FILE" "$PASS_FILE"
  printf '%s' "${TORRENT_USERNAME:-}" > "$USER_FILE"
  printf '%s' "${TORRENT_PASSWORD:-}" > "$PASS_FILE"
  local resp
  resp=$("$CURL_BIN" "${QBT_CURL_TIMEOUT[@]}" -fsS -c "$COOKIE" -b "$COOKIE" -H "Referer: ${TORRENT_URL%/}/" \
    --data-urlencode "username@$USER_FILE" --data-urlencode "password@$PASS_FILE" \
    "${TORRENT_URL%/}/api/v2/auth/login")
  [[ "$resp" == "Ok." ]] || { sp_die "qBittorrent authentication failed"; return 1; }
}

qbt_get(){ "$CURL_BIN" "${QBT_CURL_TIMEOUT[@]}" -fsS -b "$COOKIE" -c "$COOKIE" -H "Referer: ${TORRENT_URL%/}/" "${TORRENT_URL%/}$1"; }
qbt_post(){ local p=$1; shift; "$CURL_BIN" "${QBT_CURL_TIMEOUT[@]}" -fsS -b "$COOKIE" -c "$COOKIE" -H "Referer: ${TORRENT_URL%/}/" -X POST "$@" "${TORRENT_URL%/}$p" >/dev/null; }

qbt_confirm_paused() {
  local id=$1 attempts=${TORRENT_PAUSE_CONFIRM_ATTEMPTS:-10} delay=${TORRENT_PAUSE_CONFIRM_DELAY_SECONDS:-0.2} json state
  local i
  for ((i=0;i<attempts;i++)); do
    json=$(qbt_get "/api/v2/torrents/info?hashes=$id") || return 1
    state=$(printf '%s' "$json" | ID="$id" "$PHP_BIN" -r '
      $a=json_decode(stream_get_contents(STDIN),true); $id=getenv("ID"); if(!is_array($a)) exit(2);
      foreach($a as $t){ if(is_array($t) && (string)($t["hash"]??"")===$id){ echo (string)($t["state"]??""); exit; } }
      exit(3);
    ') || return 1
    case "${state,,}" in stopped*|paused*) return 0;; esac
    sleep "$delay"
  done
  sp_die "qBittorrent did not confirm paused/stopped state for torrent $id"
  return 1
}

# Several torrents in one request: qBittorrent takes hashes joined by "|".
qbt_hashes(){ local IFS='|'; printf '%s' "$*"; }

cmd=${1:-}; shift || true
qbt_login
case "$cmd" in
  health) printf '{"ok":true,"client":"qbittorrent"}\n' ;;
  list) qbt_get '/api/v2/torrents/info' | "$PHP_BIN" "$SELF_DIR/qbittorrent-normalize.php" ;;
  pause)
    (( $# > 0 )) || { sp_die 'missing torrent id'; exit 2; }
    hashes=$(qbt_hashes "$@")
    qbt_post '/api/v2/torrents/stop' --data-urlencode "hashes=$hashes" 2>/dev/null || qbt_post '/api/v2/torrents/pause' --data-urlencode "hashes=$hashes"
    rc=0
    for id in "$@"; do qbt_confirm_paused "$id" || rc=1; done
    exit "$rc"
    ;;
  resume)
    (( $# > 0 )) || { sp_die 'missing torrent id'; exit 2; }
    hashes=$(qbt_hashes "$@")
    qbt_post '/api/v2/torrents/start' --data-urlencode "hashes=$hashes" 2>/dev/null || qbt_post '/api/v2/torrents/resume' --data-urlencode "hashes=$hashes"
    ;;
  remove)
    # Removes the torrent entries only; payload files are never deleted through the client.
    (( $# > 0 )) || { sp_die 'missing torrent id'; exit 2; }
    qbt_post '/api/v2/torrents/delete' --data-urlencode "hashes=$(qbt_hashes "$@")" --data-urlencode 'deleteFiles=false'
    ;;
  *) sp_die "unsupported qBittorrent adapter command: $cmd"; exit 2;;
esac
