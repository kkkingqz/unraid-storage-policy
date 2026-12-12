#!/bin/bash
set -euo pipefail
SELF_DIR=$(cd "$(dirname "$0")" && pwd)
PLUGIN_DIR=$(cd "$SELF_DIR/../.." && pwd)
# shellcheck source=/dev/null
source "$PLUGIN_DIR/lib/common.sh"
sp_load_config

COOKIE=""; RPC_ID=0
cleanup(){ [[ -n "$COOKIE" ]] && rm -f -- "$COOKIE"; }
trap cleanup EXIT
DELUGE_CURL_TIMEOUT=(--connect-timeout 10 --max-time 60)

deluge_rpc() {
  local method=$1 params=${2:-'[]'} payload response
  RPC_ID=$((RPC_ID + 1))
  payload=$(METHOD="$method" PARAMS="$params" ID="$RPC_ID" "$PHP_BIN" -r '
    $params=json_decode(getenv("PARAMS"), true);
    if (!is_array($params)) { fwrite(STDERR,"invalid params\n"); exit(2); }
    echo json_encode(["method"=>getenv("METHOD"),"params"=>$params,"id"=>(int)getenv("ID")], JSON_UNESCAPED_SLASHES);
  ')
  response=$(printf '%s' "$payload" | "$CURL_BIN" "${DELUGE_CURL_TIMEOUT[@]}" -fsS -c "$COOKIE" -b "$COOKIE" -H 'Content-Type: application/json' --data-binary @- "${TORRENT_URL%/}/json")
  printf '%s' "$response" | "$PHP_BIN" -r '
    $r=json_decode(stream_get_contents(STDIN),true);
    if (!is_array($r)) { fwrite(STDERR,"storage.policy: invalid Deluge JSON-RPC response\n"); exit(2); }
    if (!empty($r["error"])) { fwrite(STDERR,"storage.policy: Deluge RPC error: ".($r["error"]["message"]??"unknown")."\n"); exit(3); }
    echo json_encode($r["result"], JSON_UNESCAPED_SLASHES|JSON_UNESCAPED_UNICODE);
  '
}

deluge_login() {
  sp_require_cmd "$CURL_BIN"
  COOKIE=$(mktemp "${TMPDIR:-/tmp}/storage-policy-deluge-cookie.XXXXXX"); chmod 0600 "$COOKIE"
  local params ok connected hosts hostid
  params=$(printf '%s' "${TORRENT_PASSWORD:-}" | "$PHP_BIN" -r '$p=stream_get_contents(STDIN); echo json_encode([$p]);')
  ok=$(deluge_rpc 'auth.login' "$params")
  [[ "$ok" == "true" ]] || { sp_die "Deluge authentication failed"; return 1; }
  connected=$(deluge_rpc 'web.connected' '[]')
  if [[ "$connected" != "true" ]]; then
    hostid=${DELUGE_HOST_ID:-}
    if [[ -z "$hostid" ]]; then
      hosts=$(deluge_rpc 'web.get_hosts' '[]')
      local encoded candidate status status_name
      while IFS= read -r encoded; do
        [[ -n "$encoded" ]] || continue
        candidate=$(printf '%s' "$encoded" | base64 -d) || continue
        params=$(HOSTID="$candidate" "$PHP_BIN" -r 'echo json_encode([getenv("HOSTID")]);')
        status=$(deluge_rpc 'web.get_host_status' "$params") || continue
        status_name=$(printf '%s' "$status" | "$PHP_BIN" -r '
          $s=json_decode(stream_get_contents(STDIN),true); if(!is_array($s)) exit(2);
          if(array_is_list($s)) echo strtolower((string)($s[1]??"")); else echo strtolower((string)($s["status"]??""));
        ') || continue
        if [[ "$status_name" == "online" || "$status_name" == "connected" ]]; then hostid=$candidate; break; fi
      done < <(printf '%s' "$hosts" | "$PHP_BIN" -r '
        $h=json_decode(stream_get_contents(STDIN),true); if(!is_array($h)) exit(2);
        foreach($h as $row){ if(!is_array($row)) continue; $id=array_is_list($row)?($row[0]??null):($row["host_id"]??null); if(is_scalar($id)&&$id!=="") echo base64_encode((string)$id),"\n"; }
      ')
      [[ -n "$hostid" ]] || { sp_die "Deluge has no online daemon host"; return 1; }
    fi
    params=$(HOSTID="$hostid" "$PHP_BIN" -r 'echo json_encode([getenv("HOSTID")]);')
    deluge_rpc 'web.connect' "$params" >/dev/null
    connected=$(deluge_rpc 'web.connected' '[]')
    [[ "$connected" == "true" ]] || { sp_die "Deluge WebUI is not connected to a daemon"; return 1; }
  fi
}

deluge_confirm_paused() {
  local id=$1 attempts=${TORRENT_PAUSE_CONFIRM_ATTEMPTS:-10} delay=${TORRENT_PAUSE_CONFIRM_DELAY_SECONDS:-0.2} params status state i
  params=$(ID="$id" "$PHP_BIN" -r 'echo json_encode([getenv("ID"),["state"]]);')
  for ((i=0;i<attempts;i++)); do
    status=$(deluge_rpc 'core.get_torrent_status' "$params") || return 1
    state=$(printf '%s' "$status" | "$PHP_BIN" -r '$j=json_decode(stream_get_contents(STDIN),true); if(!is_array($j)) exit(2); echo (string)($j["state"]??"");') || return 1
    [[ "${state,,}" == "paused" ]] && return 0
    sleep "$delay"
  done
  sp_die "Deluge did not confirm Paused state for torrent $id"
  return 1
}

deluge_id_params(){ ID="$1" EXTRA="${2:-}" "$PHP_BIN" -r '$p=[getenv("ID")]; if(getenv("EXTRA")==="false") $p[]=false; echo json_encode($p);'; }

cmd=${1:-}; shift || true
deluge_login
case "$cmd" in
  health) printf '{"ok":true,"client":"deluge"}\n' ;;
  list)
    keys='["name","ratio","progress","state","download_location","total_size","is_finished","label","completed_time","seeding_time","files"]'
    result=$(deluge_rpc 'core.get_torrents_status' "[{},$keys]")
    printf '%s' "$result" | "$PHP_BIN" "$SELF_DIR/deluge-normalize.php"
    ;;
  pause)
    (( $# > 0 )) || { sp_die 'missing torrent id'; exit 2; }
    for id in "$@"; do deluge_rpc 'core.pause_torrent' "$(deluge_id_params "$id")" >/dev/null; done
    rc=0
    for id in "$@"; do deluge_confirm_paused "$id" || rc=1; done
    exit "$rc"
    ;;
  resume)
    (( $# > 0 )) || { sp_die 'missing torrent id'; exit 2; }
    for id in "$@"; do deluge_rpc 'core.resume_torrent' "$(deluge_id_params "$id")" >/dev/null; done
    ;;
  remove)
    # remove_data=false: payload files are never deleted through the client.
    (( $# > 0 )) || { sp_die 'missing torrent id'; exit 2; }
    for id in "$@"; do deluge_rpc 'core.remove_torrent' "$(deluge_id_params "$id" false)" >/dev/null; done
    ;;
  *) sp_die "unsupported Deluge adapter command: $cmd"; exit 2;;
esac
