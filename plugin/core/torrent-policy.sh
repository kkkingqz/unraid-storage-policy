#!/bin/bash
set -uo pipefail
SELF_DIR=$(cd "$(dirname "$0")" && pwd)
PLUGIN_DIR=$(cd "$SELF_DIR/.." && pwd)
export SP_PLUGIN_DIR=${SP_PLUGIN_DIR:-$PLUGIN_DIR}
# shellcheck source=/dev/null
source "$PLUGIN_DIR/lib/common.sh"
# shellcheck source=/dev/null
source "$PLUGIN_DIR/lib/unraid.sh"
# shellcheck source=/dev/null
source "$PLUGIN_DIR/lib/notify.sh"
sp_load_config || exit 2

TORRENT_CLIENT_BIN=${TORRENT_CLIENT_BIN:-$PLUGIN_DIR/torrent/client}
RSYNC_BIN=${RSYNC_BIN:-rsync}
RM_BIN=${RM_BIN:-rm}
SYNC_BIN=${SYNC_BIN:-sync}
FINDMNT_BIN=${FINDMNT_BIN:-findmnt}
DF_BIN=${DF_BIN:-df}
DU_BIN=${DU_BIN:-du}
STATE_DIR=${STATE_DIR:-/boot/config/plugins/storage.policy/state}
RUNTIME_DIR=${RUNTIME_DIR:-/var/tmp/storage.policy}
ARCHIVED_STATE_DIR="$STATE_DIR/torrent-archived"
TORRENT_ARRAY_EVENT_FILE=${TORRENT_ARRAY_EVENT_FILE:-$RUNTIME_DIR/torrent-array-event}
# Torrents paused by the emergency action, resumed once the pool drains (flash:
# survives a reboot during the emergency).
TORRENT_EMERGENCY_PAUSED_FILE=${TORRENT_EMERGENCY_PAUSED_FILE:-$STATE_DIR/torrent-emergency-paused}
# Torrents waiting for an overlapping torrent or for free space: logged once,
# skipped by ready-count and rechecked after TORRENT_DEFER_RECHECK_SECONDS.
TORRENT_DEFERRED_DIR="$RUNTIME_DIR/torrent-deferred"
TORRENT_DEFER_RECHECK_SECONDS=${TORRENT_DEFER_RECHECK_SECONDS:-3600}
# Torrents whose archive step failed: "epoch count"; retried after 1h, 2h, 4h...
# up to TORRENT_FAIL_RETRY_MAX_SECONDS, so a failure that needs manual action does
# not start an archive job (and touch the ARRAY share) on every check. A manual
# "Archive now" (TORRENT_RETRY_FAILED=yes) retries at once.
TORRENT_FAILED_DIR="$RUNTIME_DIR/torrent-failed"
TORRENT_FAIL_RETRY_SECONDS=${TORRENT_FAIL_RETRY_SECONDS:-3600}
TORRENT_FAIL_RETRY_MAX_SECONDS=${TORRENT_FAIL_RETRY_MAX_SECONDS:-86400}
TORRENT_ARCHIVE_FREE_MARGIN_BYTES=${TORRENT_ARCHIVE_FREE_MARGIN_BYTES:-1073741824}
# Created by the cache policy while the mover waits for an archive job.
MOVER_WANTED_FILE=${MOVER_WANTED_FILE:-$RUNTIME_DIR/mover-wanted}
sp_private_dir "$STATE_DIR" || exit 1
sp_private_dir "$ARCHIVED_STATE_DIR" || exit 1
sp_private_dir "$RUNTIME_DIR" || exit 1
sp_private_dir "$TORRENT_DEFERRED_DIR" || exit 1
sp_private_dir "$TORRENT_FAILED_DIR" || exit 1

sp_torrent_log(){ logger -t storage.policy -- "$*" 2>/dev/null || true; printf '%s\n' "$*" >&2; }
torrent_now_epoch(){ if [[ "${SP_NOW_EPOCH:-}" =~ ^[0-9]+$ ]]; then printf '%s\n' "$SP_NOW_EPOCH"; else date +%s; fi; }
torrent_id_valid(){ [[ "${1:-}" =~ ^[A-Za-z0-9][A-Za-z0-9._-]*$ ]]; }

# Client list, loaded by one php pass: parallel arrays indexed together.
declare -a T_ID=() T_NAME=() T_CAT=() T_SRC=() T_DONE=() T_RATIO_OK=() T_AT=() T_PAUSED=()
declare -A T_INDEX=()
# Archive markers: id -> state ("" for a legacy marker without state).
declare -A M_STATE=()
M_INVALID=0
# Set when a torrent reached the done state in this run.
ARCHIVE_PROGRESS=0
# Torrents that reached the done state in this run (for the status views).
ARCHIVED_COUNT=0

torrent_load_list() {
  local raw n i
  local -a f=()
  raw=$("$TORRENT_CLIENT_BIN" list) || { printf 'storage.policy: failed to query torrent client state\n' >&2; return 1; }
  mapfile -d '' f < <(printf '%s' "$raw" | REQ="${TORRENT_REQUIRED_RATIO:-1.0}" "$PHP_BIN" -r '
    $a=json_decode(stream_get_contents(STDIN),true); if(!is_array($a)) exit(2);
    $req=(float)getenv("REQ");
    $s=function($t,$k){ $v=$t[$k]??""; if(is_bool($v)) return $v?"true":"false"; return is_scalar($v)?str_replace("\0","",(string)$v):""; };
    $b=function($v){ return ($v===true||$v==="true")?"1":"0"; };
    foreach($a as $t){
      if(!is_array($t)) continue;
      $ratio=(isset($t["ratio"])&&is_numeric($t["ratio"])&&(float)$t["ratio"]>=$req)?"1":"0";
      foreach([$s($t,"id"),$s($t,"name"),$s($t,"category"),$s($t,"host_content_path"),$b($t["completed"]??null),$ratio,$s($t,"completed_at"),$b($t["paused"]??null)] as $v) echo $v,"\0";
    }
    echo "END\0";
  ')
  n=${#f[@]}
  if (( n == 0 )) || [[ "${f[n-1]}" != END ]] || (( (n-1) % 8 != 0 )); then
    printf 'storage.policy: failed to parse torrent client state\n' >&2
    return 1
  fi
  T_ID=(); T_NAME=(); T_CAT=(); T_SRC=(); T_DONE=(); T_RATIO_OK=(); T_AT=(); T_PAUSED=(); T_INDEX=()
  for ((i=0; i<n-1; i+=8)); do
    T_ID+=("${f[i]}"); T_NAME+=("${f[i+1]}"); T_CAT+=("${f[i+2]}"); T_SRC+=("${f[i+3]}")
    T_DONE+=("${f[i+4]}"); T_RATIO_OK+=("${f[i+5]}"); T_AT+=("${f[i+6]}"); T_PAUSED+=("${f[i+7]}")
    [[ -z "${f[i]}" ]] || T_INDEX["${f[i]}"]=$(( i / 8 ))
  done
  return 0
}

torrent_load_markers() {
  local n i
  local -a f=()
  mapfile -d '' f < <(DIR="$ARCHIVED_STATE_DIR" "$PHP_BIN" -r '
    $d=getenv("DIR"); $h=@opendir($d); if($h===false) exit(2);
    while(($e=readdir($h))!==false){
      if($e===""||$e[0]===".") continue;
      if(preg_match("/\\.tmp\\.[0-9]+$/",$e)) continue;
      $p="$d/$e";
      if(is_link($p)||!is_file($p)){ echo $e,"\0","\x01","\0"; continue; }
      $j=json_decode((string)@file_get_contents($p),true);
      echo $e,"\0",(is_array($j)&&isset($j["state"])&&is_scalar($j["state"]))?(string)$j["state"]:"","\0";
    }
    echo "END\0";
  ')
  n=${#f[@]}
  (( n > 0 )) && [[ "${f[n-1]}" == END ]] || { sp_torrent_log "Failed to read torrent archive markers."; return 1; }
  M_STATE=(); M_INVALID=0
  for ((i=0; i+1<n; i+=2)); do
    if [[ "${f[i+1]}" == $'\x01' ]] || ! torrent_id_valid "${f[i]}"; then M_INVALID=1; continue; fi
    M_STATE["${f[i]}"]=${f[i+1]}
  done
  return 0
}

torrent_marker_known(){ [[ -v M_STATE["$1"] ]]; }
torrent_in_client(){ [[ -v T_INDEX["$1"] ]]; }

# Waiting states (another torrent, free space) are not failures: logged once.
torrent_defer() {
  local id=$1 f; shift
  f="$TORRENT_DEFERRED_DIR/$id"
  [[ -e "$f" ]] || sp_torrent_log "$*"
  torrent_now_epoch > "$f" 2>/dev/null || true
}
torrent_clear_deferred(){ rm -f -- "$TORRENT_DEFERRED_DIR/$1" "$TORRENT_FAILED_DIR/$1"; }
torrent_mark_failed() {
  local f="$TORRENT_FAILED_DIR/$1" t=0 n=0
  [[ -r "$f" ]] && read -r t n < "$f" || true
  [[ "$n" =~ ^[0-9]+$ ]] || n=0
  printf '%s %s\n' "$(torrent_now_epoch)" "$((n + 1))" > "$f" 2>/dev/null || true
}
torrent_failed_backoff() {
  local f="$TORRENT_FAILED_DIR/$1" t=0 n=0 now wait
  [[ "${TORRENT_RETRY_FAILED:-no}" != yes ]] || return 1
  [[ -r "$f" ]] || return 1
  read -r t n < "$f" || true
  [[ "$t" =~ ^[0-9]+$ && "$n" =~ ^[0-9]+$ ]] || return 1
  (( n > 0 )) || return 1
  wait=$TORRENT_FAIL_RETRY_SECONDS
  while (( n > 1 && wait < TORRENT_FAIL_RETRY_MAX_SECONDS )); do wait=$((wait * 2)); n=$((n - 1)); done
  (( wait <= TORRENT_FAIL_RETRY_MAX_SECONDS )) || wait=$TORRENT_FAIL_RETRY_MAX_SECONDS
  now=$(torrent_now_epoch)
  (( now >= t && now - t < wait ))
}
# Not counted as work right now: waiting (deferred) or backing off after a failure.
torrent_resting(){ torrent_deferred_fresh "$1" || torrent_failed_backoff "$1"; }
torrent_deferred_fresh() {
  local f="$TORRENT_DEFERRED_DIR/$1" t=0 now
  [[ -r "$f" ]] || return 1
  read -r t < "$f" || true
  [[ "$t" =~ ^[0-9]+$ ]] || return 1
  now=$(torrent_now_epoch)
  (( now >= t && now - t < TORRENT_DEFER_RECHECK_SECONDS ))
}

safe_category() {
  local c=${1:-}; [[ -n "$c" ]] || c="_uncategorized"
  c=${c//\\/_}; c=${c//\//_}; c=${c//../_}
  [[ "$c" == "." || "$c" == ".." ]] && c="_uncategorized"
  printf '%s\n' "$c"
}

lexical_child_of() {
  local path=$1 root=$2 rp rr
  rp=$(readlink -m -- "$path") || return 1
  rr=$(readlink -m -- "$root") || return 1
  [[ "$rp" == "$rr/"* && "$rp" != "$rr" ]]
}

torrent_roots_valid() {
  unraid_torrent_root_valid "${TORRENT_HOST_ROOT:-}" "${UNRAID_MNT_ROOT:-/mnt}" "${TORRENT_POOL:-}"
}

torrent_mount_probe_path() {
  local path=$1 parent
  while [[ ! -e "$path" ]]; do
    parent=$(dirname -- "$path") || return 1
    [[ "$parent" != "$path" ]] || return 1
    path=$parent
  done
  printf '%s\n' "$path"
}

torrent_mount_target() {
  local path=$1 probe value
  probe=$(torrent_mount_probe_path "$path") || return 1
  value=$("$FINDMNT_BIN" -n -o TARGET --target "$probe" 2>/dev/null | head -n1) || return 1
  [[ -n "$value" ]] || return 1
  readlink -m -- "$value"
}

torrent_same_mount_as_root() {
  local path=$1 root=$2 path_mount root_mount
  path_mount=$(torrent_mount_target "$path") || return 1
  root_mount=$(torrent_mount_target "$root") || return 1
  [[ "$path_mount" == "$root_mount" ]]
}


torrent_tree_has_no_nested_mounts() {
  local path=$1 real_path listed target decoded real_target
  [[ -d "$path" ]] || return 0
  real_path=$(readlink -f -- "$path") || return 1
  listed=$("$FINDMNT_BIN" -rn -o TARGET -R --target "$real_path" 2>/dev/null) || return 1
  while IFS= read -r target; do
    [[ -n "$target" ]] || continue
    decoded=$(printf '%b' "$target") || return 1
    real_target=$(readlink -m -- "$decoded") || return 1
    # The filesystem mount that contains the source is expected. The source itself
    # and anything below it must not be a distinct mount/bind mount.
    [[ "$real_target" != "$real_path" && "$real_target" != "$real_path/"* ]] || return 1
  done <<< "$listed"
  return 0
}

host_path_safe() {
  local src=$1 real_src real_root
  torrent_roots_valid || return 1
  [[ -e "$src" && ! -L "$src" ]] || return 1
  real_src=$(readlink -f -- "$src") || return 1
  real_root=$(readlink -f -- "$TORRENT_HOST_ROOT") || return 1
  [[ "$real_src" == "$real_root/"* && "$real_src" != "$real_root" ]] || return 1
  torrent_same_mount_as_root "$real_src" "$real_root" || return 1
  torrent_tree_has_no_nested_mounts "$real_src"
}

host_path_lexically_safe() {
  torrent_roots_valid || return 1
  [[ ! -L "$1" ]] || return 1
  lexical_child_of "$1" "$TORRENT_HOST_ROOT"
}

torrent_sync_fs() {
  local path=$1
  "$SYNC_BIN" -f -- "$path"
}


torrent_mark_array_event() {
  local tmp="${TORRENT_ARRAY_EVENT_FILE}.tmp.$$"
  printf '%s\n' "$(torrent_now_epoch)" > "$tmp" || return 1
  chmod 0600 "$tmp" 2>/dev/null || true
  mv -f -- "$tmp" "$TORRENT_ARRAY_EVENT_FILE"
}

torrent_collision_safe_final() {
  local final=$1 src=$2 epoch stamp dir base stem ext candidate n=0
  [[ -e "$final" || -L "$final" ]] || { printf '%s\n' "$final"; return 0; }
  epoch=$(torrent_now_epoch) || return 1
  stamp=$(date -d "@$epoch" '+%Y%m%d-%H%M%S' 2>/dev/null || date '+%Y%m%d-%H%M%S')
  dir=$(dirname -- "$final"); base=$(basename -- "$final")
  if [[ -f "$src" && "$base" == *.* && "$base" != .* ]]; then
    stem=${base%.*}; ext=.${base##*.}; candidate="$dir/${stem}.${stamp}${ext}"
  else
    candidate="$final.$stamp"
  fi
  while [[ -e "$candidate" || -L "$candidate" ]]; do
    n=$((n+1))
    if [[ -f "$src" && "$base" == *.* && "$base" != .* ]]; then
      candidate="$dir/${stem}.${stamp}-${n}${ext}"
    else
      candidate="$final.$stamp-$n"
    fi
  done
  printf '%s\n' "$candidate"
}

write_marker() {
  local marker state final stage_payload source_path tmp
  marker=$1; state=$2; final=$3; stage_payload=$4; source_path=$5
  tmp="${marker}.tmp.$$"
  STATE="$state" FINAL="$final" STAGE="$stage_payload" SOURCE_PATH="$source_path" "$PHP_BIN" -r 'echo json_encode(["state"=>getenv("STATE"),"final"=>getenv("FINAL"),"stage_payload"=>getenv("STAGE"),"source"=>getenv("SOURCE_PATH")], JSON_UNESCAPED_SLASHES|JSON_UNESCAPED_UNICODE),"\n";' > "$tmp" || return 1
  chmod 0600 "$tmp" 2>/dev/null || true
  mv -f -- "$tmp" "$marker" || return 1
  [[ "$(dirname -- "$marker")" != "$ARCHIVED_STATE_DIR" ]] || M_STATE[$(basename -- "$marker")]=$state
}

write_marker_durable() {
  local marker=$1
  write_marker "$@" || return 1
  torrent_sync_fs "$(dirname -- "$marker")"
}

read_marker_field() {
  local marker=$1 field=$2
  MARKER="$marker" FIELD="$field" "$PHP_BIN" -r '$j=json_decode(file_get_contents(getenv("MARKER")),true); $f=getenv("FIELD"); if(!is_array($j)||!array_key_exists($f,$j)) exit(2); $v=$j[$f]; if(is_scalar($v)) echo $v; else exit(2);'
}

marker_paths_safe() {
  local id=$1 final=$2 stage=$3 source=$4 expected_stage
  torrent_id_valid "$id" || return 1
  [[ -n "${TORRENT_ARCHIVE_ROOT:-}" ]] || return 1
  lexical_child_of "$final" "$TORRENT_ARCHIVE_ROOT" || return 1
  lexical_child_of "$stage" "$TORRENT_ARCHIVE_ROOT" || return 1
  [[ ! -L "$stage" ]] || return 1
  expected_stage="$(dirname -- "$final")/.storage-policy-partial-$id"
  [[ "$(readlink -m -- "$stage")" == "$(readlink -m -- "$expected_stage")" ]] || return 1
  torrent_same_mount_as_root "$final" "$TORRENT_ARCHIVE_ROOT" || return 1
  torrent_same_mount_as_root "$stage" "$TORRENT_ARCHIVE_ROOT" || return 1
  host_path_lexically_safe "$source"
}


torrent_paths_overlap() {
  local a b
  a=$(readlink -m -- "$1") || return 1
  b=$(readlink -m -- "$2") || return 1
  [[ "$a" == "$b" || "$a" == "$b/"* || "$b" == "$a/"* ]]
}

torrent_finalized_marker_matches_current_source() {
  local id current_source marker state final stage marker_source current_real marker_real
  id=$1; current_source=$2; marker="$ARCHIVED_STATE_DIR/$id"
  [[ -r "$marker" && ! -L "$marker" ]] || return 1
  state=$(read_marker_field "$marker" state 2>/dev/null || true)
  [[ "$state" == finalized ]] || return 1
  final=$(read_marker_field "$marker" final 2>/dev/null) || return 1
  stage=$(read_marker_field "$marker" stage_payload 2>/dev/null) || return 1
  marker_source=$(read_marker_field "$marker" source 2>/dev/null) || return 1
  [[ -n "$marker_source" ]] || return 1
  current_real=$(readlink -m -- "$current_source") || return 1
  marker_real=$(readlink -m -- "$marker_source") || return 1
  [[ "$current_real" == "$marker_real" ]] || return 1
  marker_paths_safe "$id" "$final" "$stage" "$marker_source" || return 1
  [[ -e "$final" && ! -L "$final" && ! -e "$stage" && ! -L "$stage" ]] || return 1
  return 0
}


torrent_copy_shared_safe() {
  local current_id=$1 source=$2 i
  for i in "${!T_ID[@]}"; do
    [[ -n "${T_ID[i]}" && "${T_ID[i]}" != "$current_id" ]] || continue
    torrent_id_valid "${T_ID[i]}" || return 1
    [[ -n "${T_SRC[i]}" ]] || continue
    torrent_paths_overlap "$source" "${T_SRC[i]}" || continue
    if [[ "${T_DONE[i]}" != 1 ]]; then
      sp_torrent_log "Archive copy for $current_id waits: overlapping torrent ${T_ID[i]} may still modify payload: ${T_SRC[i]}"
      return 1
    fi
  done
  return 0
}

# 0: source may be deleted; 1: still needed by another torrent; 2: error.
# The client list is re-read: a long copy may have run since it was loaded.
torrent_cleanup_shared_safe() {
  local current_id=$1 source=$2 i other_id other_source
  torrent_load_list || return 2
  for i in "${!T_ID[@]}"; do
    other_id=${T_ID[i]}; other_source=${T_SRC[i]}
    [[ -n "$other_id" && "$other_id" != "$current_id" ]] || continue
    torrent_id_valid "$other_id" || return 2
    [[ -n "$other_source" ]] || continue
    torrent_paths_overlap "$source" "$other_source" || continue
    if ! torrent_finalized_marker_matches_current_source "$other_id" "$other_source"; then
      sp_torrent_log "Source cleanup for $current_id waits: torrent $other_id still references overlapping payload without a verified finalized archive: $other_source"
      return 1
    fi
    confirm_pause_before_cleanup "$other_id" || {
      sp_torrent_log "Refusing source cleanup for $current_id: overlapping finalized torrent $other_id could not be confirmed paused"
      return 2
    }
  done
  return 0
}

remove_source_payload() {
  local src=$1
  [[ -e "$src" ]] || return 0
  host_path_safe "$src" || { sp_torrent_log "Refusing to delete unsafe torrent source: $src"; return 1; }
  if [[ -d "$src" ]]; then "$RM_BIN" -rf --one-file-system -- "$src"; else "$RM_BIN" -f -- "$src"; fi
}

confirm_pause_before_cleanup() {
  local id=$1
  "$TORRENT_CLIENT_BIN" pause "$id"
}

copy_source_to_stage() {
  local src=$1 stage_payload=$2 diff
  local -a from to
  [[ ! -L "$src" && ! -L "$stage_payload" ]] || return 1
  if [[ -d "$src" ]]; then
    [[ ! -e "$stage_payload" || -d "$stage_payload" ]] || return 1
    mkdir -p -- "$stage_payload" || return 1
    from=("$src/"); to=("$stage_payload/")
  else
    [[ ! -d "$stage_payload" ]] || return 1
    from=("$src"); to=("$stage_payload")
  fi
  "$RSYNC_BIN" -a --partial --protect-args -- "${from[@]}" "${to[@]}" || return 1
  # The source is deleted later on the strength of this copy: a second, dry
  # pass must find nothing left to transfer (every file present with the same
  # size and mtime; nothing extra in the stage).
  diff=$("$RSYNC_BIN" -a --dry-run --itemize-changes --delete --protect-args -- "${from[@]}" "${to[@]}") || return 1
  if [[ -n "$diff" ]]; then
    sp_torrent_log "Archive copy verification found differences between $src and $stage_payload: $(printf '%s' "$diff" | head -n 3 | tr '\n' ' ')"
    return 1
  fi
}

resume_archive_if_marked() {
  local id fallback_source client_present marker state final stage_payload source_path
  id=$1; fallback_source=${2:-}; client_present=${3:-yes}; marker="$ARCHIVED_STATE_DIR/$id"
  torrent_id_valid "$id" || return 2
  [[ -r "$marker" ]] || return 1
  state=$(read_marker_field "$marker" state 2>/dev/null || true)
  [[ -n "$state" ]] || state="pending" # legacy alpha marker
  [[ "$state" == "done" ]] && return 0
  [[ "$state" == "copying" || "$state" == "pending" || "$state" == "finalized" ]] || { sp_torrent_log "Archive marker for $id has unknown state; refusing recovery."; return 2; }
  final=$(read_marker_field "$marker" final 2>/dev/null) || return 2
  stage_payload=$(read_marker_field "$marker" stage_payload 2>/dev/null) || return 2
  source_path=$(read_marker_field "$marker" source 2>/dev/null || printf '%s' "$fallback_source")
  [[ -n "$source_path" ]] || { sp_torrent_log "Archive marker for $id has no recoverable source path."; return 2; }
  marker_paths_safe "$id" "$final" "$stage_payload" "$source_path" || { sp_torrent_log "Archive marker for $id contains unsafe paths; refusing recovery."; return 2; }

  if [[ "$state" == "copying" ]]; then
    [[ ! -e "$final" ]] || { sp_torrent_log "Copying marker for $id collides with an existing final destination; refusing recovery."; return 2; }
    [[ -e "$source_path" ]] || { sp_torrent_log "Copying marker for $id has no source payload; manual verification required."; return 2; }
    host_path_safe "$source_path" || { sp_torrent_log "Copying marker for $id has an unsafe source payload."; return 2; }
    torrent_copy_shared_safe "$id" "$source_path" || { torrent_defer "$id" "Resumed archive copy for $id waits for an overlapping incomplete torrent."; return 3; }
    if [[ "$client_present" == yes ]]; then
      confirm_pause_before_cleanup "$id" || { sp_torrent_log "Torrent $id could not be confirmed paused before resuming copy."; return 2; }
    fi
    mkdir -p -- "$(dirname -- "$final")" || return 2
    copy_source_to_stage "$source_path" "$stage_payload" || { sp_torrent_log "Resumed archive copy failed for $id; copying marker retained."; return 2; }
    torrent_sync_fs "$(dirname -- "$final")" || return 2
    write_marker_durable "$marker" pending "$final" "$stage_payload" "$source_path" || return 2
    state=pending
  fi

  if [[ "$state" == "pending" ]]; then
    if [[ -e "$final" && -e "$stage_payload" ]]; then
      sp_torrent_log "Archive marker for $id has both final and staged payload; refusing cleanup because destination may be a collision."
      return 2
    fi
    if [[ ! -e "$final" && -e "$stage_payload" ]]; then
      mv -T -n -- "$stage_payload" "$final" || return 2
      [[ ! -e "$stage_payload" && -e "$final" ]] || return 2
      torrent_sync_fs "$(dirname -- "$final")" || return 2
      write_marker_durable "$marker" finalized "$final" "$stage_payload" "$source_path" || return 2
      torrent_mark_array_event || sp_torrent_log "Failed to persist ARRAY event marker while recovering $id"
      state=finalized
    elif [[ -e "$final" && ! -e "$stage_payload" ]]; then
      if [[ -e "$source_path" ]]; then
        sp_torrent_log "Archive marker for $id is ambiguous (pending marker, final exists, source remains); manual verification required."
        return 2
      fi
      write_marker_durable "$marker" done "$final" "$stage_payload" "$source_path" || return 2
      return 0
    else
      sp_torrent_log "Archive marker for $id is inconsistent; final and staged payload are missing."
      return 2
    fi
  fi

  [[ "$state" == "finalized" ]] || return 2
  [[ -e "$final" && ! -e "$stage_payload" ]] || { sp_torrent_log "Finalized marker for $id does not match payload layout."; return 2; }
  if [[ -e "$source_path" ]]; then
    if [[ "$client_present" == yes ]]; then
      confirm_pause_before_cleanup "$id" || { sp_torrent_log "Torrent $id could not be confirmed paused before cleanup."; return 2; }
    fi
    torrent_cleanup_shared_safe "$id" "$source_path"
    case $? in
      0) ;;
      1) torrent_defer "$id" "Torrent $id is archived; its source is kept until the torrents sharing it are archived too."; return 3 ;;
      *) return 2 ;;
    esac
    if ! remove_source_payload "$source_path"; then
      sp_torrent_log "Torrent $id is archived but source cleanup failed; will retry without recopying."
      return 2
    fi
  fi
  write_marker_durable "$marker" done "$final" "$stage_payload" "$source_path" || return 2
  return 0
}

# Prints the archive reason (ratio|age) when a completed torrent is eligible.
torrent_eligible() {
  local done=$1 ratio_ok=$2 completed_at=$3 max_days now age_seconds
  [[ "$done" == 1 ]] || return 1
  if [[ "$ratio_ok" == 1 ]]; then printf 'ratio\n'; return 0; fi
  [[ "$completed_at" =~ ^[0-9]+$ ]] || completed_at=0
  max_days=${TORRENT_MAX_SEEDING_DAYS:-7}; [[ "$max_days" =~ ^[0-9]+$ ]] || return 1
  (( completed_at > 0 )) || return 1
  now=$(torrent_now_epoch); (( now >= completed_at )) || return 1
  age_seconds=$((now - completed_at)); (( age_seconds >= max_days * 86400 )) || return 1
  printf 'age\n'
}

# Whether a client entry needs work from an archive job (no php, no client call):
# 0 ready, 1 nothing to do (or backing off after a failure), 2 waiting (deferred,
# rechecked later or at once when the same run frees a shared source).
torrent_ready() {
  local id=$1 src=$2 done=$3 ratio_ok=$4 at=$5 state
  torrent_id_valid "$id" || return 1
  if torrent_marker_known "$id"; then
    state=${M_STATE[$id]}
    if [[ "$state" == done ]]; then
      if [[ -n "$src" && -e "$src" ]]; then
        torrent_failed_backoff "$id" && return 1
        torrent_deferred_fresh "$id" && return 2
        torrent_eligible "$done" "$ratio_ok" "$at" >/dev/null
        return
      fi
      # Archived and cleaned up: only the client entry may remain to be removed.
      sp_bool_yes "${TORRENT_REMOVE_AFTER_ARCHIVE:-yes}" || return 1
      torrent_failed_backoff "$id" && return 1
      return 0
    fi
    [[ -z "$state" || "$state" == copying || "$state" == pending || "$state" == finalized ]] || return 1
    torrent_failed_backoff "$id" && return 1
    torrent_deferred_fresh "$id" && return 2
    return 0
  fi
  # No content path on the torrent pool (outside the mapped root, qBittorrent
  # torrent without a root folder): listed for the emergency pause only.
  [[ -n "$src" ]] || return 1
  torrent_failed_backoff "$id" && return 1
  torrent_deferred_fresh "$id" && return 2
  torrent_eligible "$done" "$ratio_ok" "$at" >/dev/null
}

# Free space in the archive for a new copy: payload size plus a safety margin.
# A share spanning several disks reports its total, so this is a lower bound.
torrent_archive_space_ok() {
  local src=$1 dir=$2 need avail probe
  need=$("$DU_BIN" -sb -- "$src" 2>/dev/null | awk 'NR==1{print $1}')
  probe=$(torrent_mount_probe_path "$dir") || return 0
  avail=$("$DF_BIN" -B1 --output=avail -- "$probe" 2>/dev/null | awk 'NR==2{print $1}')
  [[ "$need" =~ ^[0-9]+$ && "$avail" =~ ^[0-9]+$ ]] || return 0
  TORRENT_SPACE_NEED=$need; TORRENT_SPACE_AVAIL=$avail
  (( avail >= need + TORRENT_ARCHIVE_FREE_MARGIN_BYTES ))
}

# After the done marker: optionally remove the entry from the client. The
# payload is gone from the pool by now and the client never deletes data.
torrent_archive_done() {
  local id=$1 name=$2
  ARCHIVE_PROGRESS=1
  torrent_clear_deferred "$id"
  sp_bool_yes "${TORRENT_REMOVE_AFTER_ARCHIVE:-yes}" || return 0
  torrent_in_client "$id" || return 0
  if ! "$TORRENT_CLIENT_BIN" remove "$id"; then
    sp_torrent_log "Archived $name ($id), but removing it from the torrent client failed; will retry."
    return 1
  fi
  sp_torrent_log "Removed archived torrent from the client (payload kept in the archive): $name ($id)"
  rm -f -- "$ARCHIVED_STATE_DIR/$id"
  unset 'M_STATE[$id]'
  return 0
}

# Pause, confirm no other torrent needs the source, delete it, mark done.
torrent_finish_cleanup() {
  local id=$1 name=$2 src=$3 final=$4 stage_payload=$5 marker="$ARCHIVED_STATE_DIR/$1"
  confirm_pause_before_cleanup "$id" || { sp_torrent_log "Failed to reconfirm paused state before deleting source for $id"; return 1; }
  torrent_cleanup_shared_safe "$id" "$src"
  case $? in
    0) ;;
    1) torrent_defer "$id" "Archived $name; its source is kept until the torrents sharing it are archived too."; return 3 ;;
    *) return 1 ;;
  esac
  if ! remove_source_payload "$src"; then sp_torrent_log "Archived $name, but source cleanup failed; finalized marker retained."; return 1; fi
  write_marker_durable "$marker" done "$final" "$stage_payload" "$src" || return 1
  ARCHIVED_COUNT=$((ARCHIVED_COUNT + 1))
  torrent_archive_done "$id" "$name"
}

# Another torrent with the very same payload path that is already archived and
# finalized (cross-seed): its archive copy serves this torrent too.
torrent_finalized_peer() {
  local id=$1 src=$2 peer
  for peer in "${!M_STATE[@]}"; do
    [[ "$peer" != "$id" && "${M_STATE[$peer]}" == finalized ]] || continue
    if torrent_finalized_marker_matches_current_source "$peer" "$src"; then printf '%s\n' "$peer"; return 0; fi
  done
  return 1
}

# Returns 0 (done or nothing to do), 1 (failure), 3 (waiting, not a failure).
archive_one() {
  local id=$1 name=$2 category=$3 src=$4 done=$5 ratio_ok=$6 at=$7
  local catdir final final_parent stage_payload marker reason peer mrc
  torrent_id_valid "$id" || { sp_torrent_log "Unsafe torrent id rejected: $id"; return 1; }
  marker="$ARCHIVED_STATE_DIR/$id"
  if torrent_marker_known "$id"; then
    if [[ "${M_STATE[$id]}" == done ]]; then
      if [[ -n "$src" && -e "$src" ]]; then
        # A done marker means the previous source payload was removed. A payload
        # for the same torrent ID/hash is a new lifecycle; the old archive stays.
        rm -f -- "$marker" || return 1
        unset 'M_STATE[$id]'
      else
        torrent_archive_done "$id" "$name"
        return
      fi
    else
      resume_archive_if_marked "$id" "$src"
      mrc=$?
      case $mrc in
        0) ARCHIVED_COUNT=$((ARCHIVED_COUNT + 1)); torrent_archive_done "$id" "$name"; return ;;
        3) return 3 ;;
        2) return 1 ;;
      esac
    fi
  fi
  reason=$(torrent_eligible "$done" "$ratio_ok" "$at") || return 0
  [[ -n "$src" ]] || { sp_torrent_log "Torrent $id has no host content path."; return 1; }
  host_path_safe "$src" || { sp_torrent_log "Unsafe or missing torrent host path rejected: $src"; return 1; }

  if peer=$(torrent_finalized_peer "$id" "$src"); then
    final=$(read_marker_field "$ARCHIVED_STATE_DIR/$peer" final 2>/dev/null) || return 1
    stage_payload="$(dirname -- "$final")/.storage-policy-partial-$id"
    marker_paths_safe "$id" "$final" "$stage_payload" "$src" || { sp_torrent_log "Unsafe archive transaction paths for $id"; return 1; }
    sp_torrent_log "Archive eligible ($reason): $name ($id); payload already archived by $peer: $final"
    "$TORRENT_CLIENT_BIN" pause "$id" || { sp_torrent_log "Failed to pause torrent $name ($id)"; return 1; }
    write_marker_durable "$marker" finalized "$final" "$stage_payload" "$src" || return 1
    torrent_finish_cleanup "$id" "$name" "$src" "$final" "$stage_payload"
    return
  fi

  if sp_bool_yes "${TORRENT_ARCHIVE_PRESERVE_CATEGORY:-yes}"; then catdir=$(safe_category "$category"); else catdir=""; fi
  if [[ -n "$catdir" ]]; then final="${TORRENT_ARCHIVE_ROOT%/}/$catdir/$(basename -- "$src")"; else final="${TORRENT_ARCHIVE_ROOT%/}/$(basename -- "$src")"; fi
  # Never overwrite: an existing name (another torrent, an earlier lifecycle of
  # this one) gets a timestamped sibling.
  final=$(torrent_collision_safe_final "$final" "$src") || return 1
  final_parent=$(dirname -- "$final")
  stage_payload="$final_parent/.storage-policy-partial-$id"
  marker_paths_safe "$id" "$final" "$stage_payload" "$src" || { sp_torrent_log "Unsafe archive transaction paths for $id"; return 1; }
  [[ ! -e "$final" && ! -e "$stage_payload" && ! -L "$stage_payload" ]] || { sp_torrent_log "Archive staging path exists without a transaction marker; refusing overwrite: $stage_payload"; return 1; }
  torrent_copy_shared_safe "$id" "$src" || { torrent_defer "$id" "Archive copy for $name ($id) waits for an overlapping incomplete torrent."; return 3; }
  TORRENT_SPACE_NEED=''; TORRENT_SPACE_AVAIL=''
  if ! torrent_archive_space_ok "$src" "$final_parent"; then
    torrent_defer "$id" "Archive copy for $name ($id) waits for free space: needs ${TORRENT_SPACE_NEED} bytes plus margin, ${TORRENT_SPACE_AVAIL} available in ${TORRENT_ARCHIVE_ROOT}."
    sp_notify warning 'Torrent archive is short of space' "Not enough free space in ${TORRENT_ARCHIVE_ROOT} to archive $name." torrent-archive-space
    return 3
  fi

  sp_torrent_log "Archive eligible ($reason): $name ($id)"
  "$TORRENT_CLIENT_BIN" pause "$id" || { sp_torrent_log "Failed to pause torrent $name ($id)"; return 1; }
  mkdir -p -- "$final_parent" || return 1
  write_marker_durable "$marker" copying "$final" "$stage_payload" "$src" || return 1
  copy_source_to_stage "$src" "$stage_payload" || { sp_torrent_log "Archive copy failed for $id; copying marker retained for resume."; return 1; }
  torrent_sync_fs "$final_parent" || { sp_torrent_log "Failed to flush staged archive for $id"; return 1; }
  write_marker_durable "$marker" pending "$final" "$stage_payload" "$src" || return 1
  mv -T -n -- "$stage_payload" "$final" || return 1
  if [[ -e "$stage_payload" || ! -e "$final" ]]; then sp_torrent_log "Archive destination appeared during finalization; refusing to clobber: $final"; return 1; fi
  torrent_sync_fs "$final_parent" || { sp_torrent_log "Failed to flush finalized archive for $id"; return 1; }
  write_marker_durable "$marker" finalized "$final" "$stage_payload" "$src" || return 1
  torrent_mark_array_event || sp_torrent_log "Failed to persist ARRAY event marker after publishing archive for $id"
  torrent_finish_cleanup "$id" "$name" "$src" "$final" "$stage_payload"
}

torrent_pool_percent(){ unraid_pool_usage_percent "${TORRENT_POOL:?TORRENT_POOL not configured}"; }

# Done markers only matter while the torrent is in the client (new-lifecycle
# detection); afterwards they are removed so the flash directory does not grow.
torrent_prune_done_markers() {
  local id
  for id in "${!M_STATE[@]}"; do
    [[ "${M_STATE[$id]}" == done ]] || continue
    torrent_in_client "$id" && continue
    rm -f -- "$ARCHIVED_STATE_DIR/$id" && unset 'M_STATE[$id]'
  done
  # Deferral/failure notes of torrents that left the client.
  local f
  for f in "$TORRENT_DEFERRED_DIR"/* "$TORRENT_FAILED_DIR"/*; do
    [[ -e "$f" ]] || continue
    id=$(basename -- "$f")
    torrent_in_client "$id" || torrent_marker_known "$id" || rm -f -- "$f"
  done
}

torrent_orphan_pending_count() {
  local id count=0
  (( M_INVALID == 0 )) || return 1
  for id in "${!M_STATE[@]}"; do
    [[ "${M_STATE[$id]}" == done ]] && continue
    torrent_in_client "$id" && continue
    torrent_resting "$id" && continue
    count=$((count+1))
  done
  printf '%s\n' "$count"
}

torrent_recover_orphan_markers() {
  local id rc=0 rrc
  (( M_INVALID == 0 )) || { sp_torrent_log "Torrent archive marker directory contains unexpected entries."; return 1; }
  for id in "${!M_STATE[@]}"; do
    [[ "${M_STATE[$id]}" == done ]] && continue
    torrent_in_client "$id" && continue
    torrent_resting "$id" && continue
    resume_archive_if_marked "$id" "" no
    rrc=$?
    case $rrc in
      0) ARCHIVE_PROGRESS=1; torrent_clear_deferred "$id" ;;
      3) ;;
      *) sp_torrent_log "Failed to recover orphan torrent archive transaction: $id"; torrent_mark_failed "$id"; rc=1 ;;
    esac
  done
  return "$rc"
}

# The mover waits for the copy in progress, not for the whole queue.
torrent_should_yield() {
  [[ -e "$MOVER_WANTED_FILE" ]] || mover_is_running || sp_lock_busy "$MOVER_JOB_LOCK_FILE"
}

# Emergency: pause incomplete torrents that are running, remember which ones.
torrent_pause_incomplete() {
  sp_bool_yes "${TORRENT_ENABLED:-yes}" || return 0
  local i rc=0
  local -a ids=()
  torrent_load_list || return 1
  for i in "${!T_ID[@]}"; do
    [[ "${T_DONE[i]}" == 0 && "${T_PAUSED[i]}" == 0 ]] || continue
    torrent_id_valid "${T_ID[i]}" || { rc=1; continue; }
    ids+=("${T_ID[i]}")
  done
  (( ${#ids[@]} > 0 )) || return "$rc"
  # Recorded before pausing: a crash in between must not lose them.
  { [[ -r "$TORRENT_EMERGENCY_PAUSED_FILE" ]] && cat -- "$TORRENT_EMERGENCY_PAUSED_FILE"; printf '%s\n' "${ids[@]}"; } | sort -u > "$TORRENT_EMERGENCY_PAUSED_FILE.tmp.$$" \
    && chmod 0600 "$TORRENT_EMERGENCY_PAUSED_FILE.tmp.$$" && mv -f -- "$TORRENT_EMERGENCY_PAUSED_FILE.tmp.$$" "$TORRENT_EMERGENCY_PAUSED_FILE" || rc=1
  "$TORRENT_CLIENT_BIN" pause "${ids[@]}" || rc=1
  sp_torrent_log "Torrent pool emergency: paused ${#ids[@]} incomplete torrent(s)."
  if (( rc == 0 )); then sp_record_action torrent ok "Pool nearly full: paused ${#ids[@]} download(s)"; else sp_record_action torrent fail "Pool nearly full: pausing ${#ids[@]} download(s) failed"; fi
  return "$rc"
}

# Pool drained: resume the torrents the emergency action paused (only those
# still in the client and still paused). Prints how many were resumed.
torrent_resume_paused() {
  local id
  local -a ids=() resume=()
  [[ -s "$TORRENT_EMERGENCY_PAUSED_FILE" ]] || { printf '0\n'; return 0; }
  mapfile -t ids < "$TORRENT_EMERGENCY_PAUSED_FILE"
  torrent_load_list || return 1
  for id in "${ids[@]}"; do
    torrent_id_valid "$id" && torrent_in_client "$id" || continue
    [[ "${T_PAUSED[${T_INDEX[$id]}]}" == 1 ]] && resume+=("$id")
  done
  if (( ${#resume[@]} > 0 )); then
    "$TORRENT_CLIENT_BIN" resume "${resume[@]}" || return 1
  fi
  rm -f -- "$TORRENT_EMERGENCY_PAUSED_FILE"
  (( ${#resume[@]} == 0 )) || sp_record_action torrent ok "Pool drained: resumed ${#resume[@]} download(s)"
  printf '%s\n' "${#resume[@]}"
}

torrent_ready_count() {
  sp_bool_yes "${TORRENT_ENABLED:-yes}" || { printf '0\n'; return 0; }
  local i count=0 orphan_count
  torrent_load_list || return 1
  torrent_load_markers || return 1
  for i in "${!T_ID[@]}"; do
    torrent_ready "${T_ID[i]}" "${T_SRC[i]}" "${T_DONE[i]}" "${T_RATIO_OK[i]}" "${T_AT[i]}" && count=$((count+1))
  done
  orphan_count=$(torrent_orphan_pending_count) || return 1
  printf '%s\n' "$((count + orphan_count))"
}

torrent_archive_ready() {
  sp_bool_yes "${TORRENT_ENABLED:-yes}" || return 0
  torrent_roots_valid || { sp_torrent_log "Torrent host root is not a strict child of selected pool ${TORRENT_POOL:-?}: ${TORRENT_HOST_ROOT:-?}"; return 1; }
  unraid_user_path_is_array_only "${TORRENT_ARCHIVE_ROOT:-}" || { sp_torrent_log "Torrent archive root is not an explicitly configured ARRAY-only user share: ${TORRENT_ARCHIVE_ROOT:-}"; return 1; }
  local i rc=0 arc yielded=0
  local -a S_ID S_NAME S_CAT S_SRC S_DONE S_RATIO_OK S_AT deferred=()
  torrent_load_list || return 1
  torrent_load_markers || return 1
  torrent_prune_done_markers
  ARCHIVE_PROGRESS=0
  torrent_recover_orphan_markers || rc=1
  # The T_* arrays are reloaded before each source deletion; iterate a snapshot.
  S_ID=("${T_ID[@]}"); S_NAME=("${T_NAME[@]}"); S_CAT=("${T_CAT[@]}"); S_SRC=("${T_SRC[@]}")
  S_DONE=("${T_DONE[@]}"); S_RATIO_OK=("${T_RATIO_OK[@]}"); S_AT=("${T_AT[@]}")
  for i in "${!S_ID[@]}"; do
    if torrent_id_valid "${S_ID[i]}"; then
      torrent_ready "${S_ID[i]}" "${S_SRC[i]}" "${S_DONE[i]}" "${S_RATIO_OK[i]}" "${S_AT[i]}"
      case $? in 0) ;; 2) deferred+=("$i"); continue ;; *) continue ;; esac
      if torrent_should_yield; then
        sp_torrent_log "Torrent archive job stops to let the mover run; remaining torrents follow after it."
        yielded=1
        break
      fi
    fi
    archive_one "${S_ID[i]}" "${S_NAME[i]}" "${S_CAT[i]}" "${S_SRC[i]}" "${S_DONE[i]}" "${S_RATIO_OK[i]}" "${S_AT[i]}"
    arc=$?
    case $arc in
      0) torrent_id_valid "${S_ID[i]}" && rm -f -- "$TORRENT_FAILED_DIR/${S_ID[i]}" ;;
      3) deferred+=("$i") ;;
      *) rc=1; torrent_id_valid "${S_ID[i]}" && torrent_mark_failed "${S_ID[i]}" ;;
    esac
  done
  # A torrent finished in this run may have released a source another one was
  # waiting for (cross-seed): retry the waiting ones once.
  if (( yielded == 0 && ARCHIVE_PROGRESS == 1 )); then
    for i in "${deferred[@]}"; do
      archive_one "${S_ID[i]}" "${S_NAME[i]}" "${S_CAT[i]}" "${S_SRC[i]}" "${S_DONE[i]}" "${S_RATIO_OK[i]}" "${S_AT[i]}"
      arc=$?
      case $arc in 0|3) ;; *) rc=1; torrent_mark_failed "${S_ID[i]}" ;; esac
    done
  fi
  if (( rc != 0 )); then sp_record_action torrent fail "Archive run had errors ($ARCHIVED_COUNT archived)"
  elif (( ARCHIVED_COUNT > 0 )); then sp_record_action torrent ok "Archived $ARCHIVED_COUNT torrent(s)"; fi
  return "$rc"
}

case "${1:-}" in
  archive-ready) torrent_archive_ready;;
  ready-count) torrent_ready_count;;
  pool-percent) torrent_pool_percent;;
  pause-incomplete) torrent_pause_incomplete;;
  resume-paused) torrent_resume_paused;;
  *) if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then sp_die "usage: $0 [archive-ready|ready-count|pool-percent|pause-incomplete|resume-paused]"; exit 2; fi;;
esac
