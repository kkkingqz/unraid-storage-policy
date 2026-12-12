#!/bin/bash
set -uo pipefail
SELF_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
PLUGIN_DIR=$(cd "$SELF_DIR/.." && pwd)
export SP_PLUGIN_DIR=${SP_PLUGIN_DIR:-$PLUGIN_DIR}
# shellcheck source=/dev/null
source "$PLUGIN_DIR/lib/common.sh"
# shellcheck source=/dev/null
source "$PLUGIN_DIR/lib/unraid.sh"
# shellcheck source=/dev/null
source "$PLUGIN_DIR/lib/btrfs-source.sh"
sp_load_config || { [[ "${BASH_SOURCE[0]}" == "$0" ]] && exit 2 || return 2; }

BTRFS_BIN=${BTRFS_BIN:-btrfs}
FINDMNT_BIN=${FINDMNT_BIN:-findmnt}
STATE_DIR=${STATE_DIR:-/boot/config/plugins/storage.policy/state}
RUNTIME_DIR=${RUNTIME_DIR:-/var/tmp/storage.policy}
SP_SNAPSHOT_NAMESPACE=.snapshots/storage.policy
sp_private_dir "$STATE_DIR" || { [[ "${BASH_SOURCE[0]}" == "$0" ]] && exit 1 || return 1; }
sp_private_dir "$RUNTIME_DIR" || { [[ "${BASH_SOURCE[0]}" == "$0" ]] && exit 1 || return 1; }
# shellcheck source=/dev/null
source "$PLUGIN_DIR/backup/backend.sh"
backup_backend_load || { [[ "${BASH_SOURCE[0]}" == "$0" ]] && exit 2 || return 2; }

# Key backup events go to the Unraid syslog (and to stderr, which the controller
# and job runner append to storage-policy.log).
backup_event(){
  local level=$1; shift
  printf 'storage.policy: %s\n' "$*" >&2
  logger -t storage.policy -p "user.$level" -- "$*" 2>/dev/null || true
}

# Run "$@" with stderr captured, replay it to stderr and store the last plugin
# error line in the variable named $1 (for syslog/notification summaries).
backup_capture(){
  local __var=$1 __errf __rc __reason=''; shift
  __errf=$(mktemp "${RUNTIME_DIR:?RUNTIME_DIR not configured}/step-err.XXXXXX") || { "$@"; return; }
  "$@" 2>"$__errf"; __rc=$?
  cat -- "$__errf" >&2
  __reason=$(grep -E '^(storage\.policy|btrfs-structure|ERROR|send-stream-filter):? ' "$__errf" | grep -v '^storage\.policy: warning: ' | tail -n1 | sed -E 's/^(storage\.policy|btrfs-structure): //') || true
  # The tool's own error (btrfs "ERROR: ...") says why; the plugin line says where.
  local __tool
  __tool=$(grep -E '^(ERROR: |send-stream-filter: )' "$__errf" | tail -n1) || true
  if [[ -n "$__tool" && "$__reason" != "$__tool" && "$__reason" != *"$__tool"* ]]; then __reason="${__reason:+$__reason: }$__tool"; fi
  rm -f -- "$__errf"
  printf -v "$__var" '%s' "${__reason:-exit code $__rc}"
  return "$__rc"
}

backup_source_state_dir(){ printf '%s/sources\n' "$STATE_DIR"; }
backup_failure_file(){ printf '%s/last-backup-failure\n' "$STATE_DIR"; }

# After a failed or partial run, automatic runs wait MIN_BACKUP_INTERVAL_HOURS
# instead of retrying on every controller tick. Manual runs are not affected.
backup_retry_blocked(){
  local now=${1:-$(date +%s)} failed
  failed=$(backup_read_epoch "$(backup_failure_file)")
  (( failed > 0 && now >= failed && now - failed < ${MIN_BACKUP_INTERVAL_HOURS:-24}*3600 ))
}

backup_read_epoch(){ local f=$1 v=0; [[ -r "$f" ]] && read -r v < "$f" || true; [[ "$v" =~ ^[0-9]+$ ]] || v=0; printf '%s\n' "$v"; }
backup_write_epoch(){ local f=$1 v=$2 tmp; tmp="${f}.tmp.$$"; printf '%s\n' "$v" > "$tmp" && mv -f -- "$tmp" "$f"; }
backup_age_seconds(){ local now=${1:-$(date +%s)} last; last=$(backup_read_epoch "$STATE_DIR/last-backup-epoch"); if ((last==0 || now<last)); then printf '%s\n' $(( ${MAX_BACKUP_AGE_HOURS:-168}*3600+1 )); else printf '%s\n' $((now-last)); fi; }
backup_due_for_event(){ sp_bool_yes "${BACKUP_ENABLED:-yes}" || return 1; local now=${1:-$(date +%s)} age; backup_retry_blocked "$now" && return 1; age=$(backup_age_seconds "$now"); (( age >= ${MIN_BACKUP_INTERVAL_HOURS:-24}*3600 )); }
backup_force_due(){ sp_bool_yes "${BACKUP_ENABLED:-yes}" || return 1; local now=${1:-$(date +%s)} age; backup_retry_blocked "$now" && return 1; age=$(backup_age_seconds "$now"); (( age >= ${MAX_BACKUP_AGE_HOURS:-168}*3600 )); }

backup_each_source() {
  local raw=${BACKUP_SOURCES:-} entry name path extra oldifs=$IFS
  # No pathname expansion of the unquoted split below.
  local -
  set -f
  [[ -n "$raw" ]] || return 1
  IFS=';'
  for entry in $raw; do
    IFS='|' read -r name path extra <<< "$entry"; IFS=';'
    [[ -n "$name" && -n "$path" && -z "${extra:-}" ]] || { IFS=$oldifs; return 2; }
    printf '%s\t%s\n' "$name" "$path"
  done
  IFS=$oldifs
}

backup_source_name_valid(){ local n=${1:-}; [[ "$n" =~ ^[A-Za-z0-9][A-Za-z0-9._-]*$ && "$n" != "." && "$n" != ".." ]]; }

backup_source_has_no_nested_subvolumes() {
  local path=$1 listed
  listed=$("$BTRFS_BIN" subvolume list -o "$path" 2>/dev/null) || return 1
  [[ -z "$listed" ]]
}

backup_source_path_safe() {
  local src=${1:-} real_src poolroot reserved
  [[ -n "$src" && -e "$src" ]] || return 1
  real_src=$(readlink -f -- "$src") || return 1
  poolroot=$(backup_pool_root "$real_src") || return 1
  [[ "$real_src" == "$poolroot" || "$real_src" == "$poolroot/"* ]] || return 1
  # The pool root is now a valid whole-filesystem source. Descendants still
  # may not overlap the private snapshot namespace in either direction.
  [[ "$real_src" == "$poolroot" ]] && return 0
  reserved="$poolroot/$SP_SNAPSHOT_NAMESPACE"
  [[ "$real_src" != "$reserved" && "$real_src" != "$reserved/"* && "$reserved" != "$real_src/"* ]]
}

backup_whole_source_preflight_verbose() {
  local path=$1 real fstype target fsroot uuid
  real=$(readlink -f -- "$path") || { sp_die "cannot resolve whole-filesystem backup source: $path"; return 1; }
  fstype=$(backup_findmnt_field "$real" FSTYPE) || { sp_die "cannot determine filesystem type for backup source: $real"; return 1; }
  [[ "$fstype" == btrfs ]] || { sp_die "backup source is not Btrfs: $real (FSTYPE=$fstype)"; return 1; }
  target=$(backup_findmnt_field "$real" TARGET) || { sp_die "cannot determine mount target for backup source: $real"; return 1; }
  [[ "$(readlink -m -- "$target")" == "$real" ]] || { sp_die "whole-filesystem backup source must be the filesystem mount target: $real (TARGET=$target)"; return 1; }
  fsroot=$(backup_findmnt_field "$real" FSROOT) || { sp_die "cannot determine Btrfs FSROOT for backup source: $real"; return 1; }
  [[ "$fsroot" == / ]] || { sp_die "whole-filesystem backup source must be mounted at Btrfs top level: $real (FSROOT=$fsroot)"; return 1; }
  uuid=$(backup_btrfs_fs_uuid "$real") || { sp_die "cannot determine Btrfs filesystem UUID for backup source: $real"; return 1; }
  [[ -n "$uuid" ]] || { sp_die "empty Btrfs filesystem UUID for backup source: $real"; return 1; }
  if ! backup_whole_nested_mounts_safe "$real"; then
    case "${BACKUP_WHOLE_MOUNT_ERROR_KIND:-unknown}" in
      foreign-filesystem)
        sp_die "whole-filesystem source contains foreign nested filesystem: target=${BACKUP_WHOLE_MOUNT_ERROR_TARGET:-unknown} fstype=${BACKUP_WHOLE_MOUNT_ERROR_FSTYPE:-unknown}";;
      different-btrfs-filesystem)
        sp_die "nested Btrfs mount belongs to another filesystem: target=${BACKUP_WHOLE_MOUNT_ERROR_TARGET:-unknown} expected UUID=${BACKUP_WHOLE_MOUNT_ERROR_EXPECTED_UUID:-unknown} actual UUID=${BACKUP_WHOLE_MOUNT_ERROR_ACTUAL_UUID:-unknown}";;
      non-canonical)
        sp_die "non-canonical Btrfs mount: FSROOT=${BACKUP_WHOLE_MOUNT_ERROR_FSROOT:-unknown} expected target=${BACKUP_WHOLE_MOUNT_ERROR_EXPECTED_TARGET:-unknown} actual target=${BACKUP_WHOLE_MOUNT_ERROR_TARGET:-unknown}";;
      invalid-fsroot)
        sp_die "nested Btrfs mount has invalid FSROOT: target=${BACKUP_WHOLE_MOUNT_ERROR_TARGET:-unknown} FSROOT=${BACKUP_WHOLE_MOUNT_ERROR_FSROOT:-unknown}";;
      *)
        sp_die "whole-filesystem backup source contains an unsafe nested mount: $real (${BACKUP_WHOLE_MOUNT_ERROR_KIND:-unknown})";;
    esac
    return 1
  fi
}

backup_source_inspect_one() {
  local path=$1 mode tmp count
  backup_source_path_safe "$path" || return 1
  backup_source_receive_target_disjoint "$path" || { sp_die "backup source overlaps Btrfs receive target: $path"; return 1; }
  mode=$(backup_source_mode "$path") || return 1
  case "$mode" in
    whole-filesystem)
      backup_backend_supports_whole_filesystem || { sp_die "backup backend does not support whole-filesystem sources: ${BACKUP_BACKEND:-unknown}"; return 1; }
      backup_whole_source_preflight_verbose "$path" || return 1
      tmp=$(mktemp "${RUNTIME_DIR:?RUNTIME_DIR not configured}/whole-inventory.XXXXXX") || { sp_die "cannot allocate temporary inventory for backup source: $path"; return 1; }
      if ! backup_whole_inventory_capture "$path" "$tmp"; then rm -f -- "$tmp"; sp_die "failed to enumerate/validate Btrfs subvolume inventory for whole-filesystem source: $path"; return 1; fi
      count=$(wc -l < "$tmp") || { rm -f -- "$tmp"; sp_die "cannot count Btrfs inventory rows for backup source: $path"; return 1; }
      rm -f -- "$tmp"
      [[ "$count" =~ ^[0-9]+$ && "$count" -ge 1 ]] || { sp_die "Btrfs inventory is empty for backup source: $path"; return 1; }
      printf 'whole-filesystem\t%s\n' "$count"
      ;;
    single-subvolume)
      "$BTRFS_BIN" subvolume show "$path" >/dev/null 2>&1 || { sp_die "backup source is not a readable Btrfs subvolume: $path"; return 1; }
      backup_source_on_pool_mount "$path" || { sp_die "backup source is a separate nested/bind mount from its pool root: $path"; return 1; }
      backup_source_has_no_nested_subvolumes "$path" || { sp_die "backup source contains nested Btrfs subvolumes and would be incomplete: $path"; return 1; }
      backup_source_has_no_nested_mounts "$path" || { sp_die "backup source contains nested mountpoints and would be incomplete: $path"; return 1; }
      printf 'single-subvolume\t1\n'
      ;;
    *) return 1;;
  esac
}

backup_validate_sources() {
  local verbose=${1:-no}
  local name path any=0 sources real_path details mode count fs_uuid mount_stats mounted_count mounted_subvol_count transparent_mount_count i j rc
  local -A seen_names=() seen_paths=()
  local -a validated_paths=() validated_modes=() validated_names=()
  if ! sources=$(backup_each_source); then
    rc=$?
    if (( rc == 2 )); then sp_die "BACKUP_SOURCES contains a malformed entry; expected name|/mnt/path"; else sp_die "BACKUP_SOURCES is empty"; fi
    return 1
  fi
  while IFS=$'\t' read -r name path; do
    [[ -n "$name" || -n "$path" ]] || continue; any=1
    backup_source_name_valid "$name" || { sp_die "backup source has invalid name: ${name:-<empty>}"; return 1; }
    [[ -e "$path" ]] || { sp_die "backup source '$name' does not exist: $path"; return 1; }
    backup_source_path_safe "$path" || { sp_die "backup source '$name' is outside the safe pool scope or overlaps the private snapshot namespace: $path"; return 1; }
    real_path=$(readlink -f -- "$path") || { sp_die "backup source '$name' cannot be resolved: $path"; return 1; }
    [[ -z "${seen_names[$name]+x}" ]] || { sp_die "duplicate backup source name: $name"; return 1; }
    [[ -z "${seen_paths[$real_path]+x}" ]] || { sp_die "duplicate backup source path for '$name': $real_path"; return 1; }
    seen_names["$name"]=1; seen_paths["$real_path"]=1
    if ! details=$(backup_source_inspect_one "$real_path"); then
      sp_die "backup source '$name' failed Btrfs safety validation: $real_path"
      return 1
    fi
    [[ -n "$details" ]] || { sp_die "backup source '$name' returned no Btrfs inspection details: $real_path"; return 1; }
    mode=${details%%$'\t'*}
    [[ "$mode" == whole-filesystem || "$mode" == single-subvolume ]] || { sp_die "backup source '$name' has unsupported source mode: $mode"; return 1; }
    if [[ "$verbose" == yes ]]; then
      count=${details#*$'\t'}
      if [[ "$mode" == whole-filesystem ]]; then
        fs_uuid=$(backup_btrfs_fs_uuid "$real_path") || { sp_die "cannot determine Btrfs filesystem UUID for validated source '$name': $real_path"; return 1; }
        mount_stats=$(backup_whole_canonical_nested_mount_stats "$real_path") || { sp_die "cannot recount canonical nested mounts for validated source '$name': $real_path"; return 1; }
        IFS=$'\t' read -r mounted_count mounted_subvol_count transparent_mount_count <<< "$mount_stats"
        printf "storage.policy: backup source '%s': whole-filesystem Btrfs source\n" "$name"
        printf 'storage.policy:   path=%s\n' "$real_path"
        printf 'storage.policy:   filesystem UUID=%s\n' "$fs_uuid"
        printf 'storage.policy:   members=%s\n' "$count"
        printf 'storage.policy:   canonical same-filesystem nested mounts=%s\n' "$mounted_count"
        printf 'storage.policy:   separately-mounted subvolume members=%s\n' "$mounted_subvol_count"
        printf 'storage.policy:   transparent same-filesystem mounts=%s\n' "$transparent_mount_count"
        printf 'storage.policy:   validation=OK\n'
      else
        printf "storage.policy: backup source '%s': single Btrfs subvolume\n" "$name"
        printf 'storage.policy:   path=%s\n' "$real_path"
        printf 'storage.policy:   members=%s\n' "$count"
        printf 'storage.policy:   validation=OK\n'
      fi
    fi
    validated_paths+=("$real_path"); validated_modes+=("$mode"); validated_names+=("$name")
  done <<< "$sources"
  (( any == 1 )) || { sp_die "BACKUP_SOURCES is empty"; return 1; }

  # A whole-filesystem source already contains every nested Btrfs subvolume.
  # Reject a second explicit source inside it to avoid duplicate snapshot/send chains.
  for ((i=0;i<${#validated_paths[@]};i++)); do
    [[ "${validated_modes[$i]}" == whole-filesystem ]] || continue
    for ((j=0;j<${#validated_paths[@]};j++)); do
      (( i != j )) || continue
      if [[ "${validated_paths[$j]}" == "${validated_paths[$i]}/"* ]]; then
        sp_die "backup source '${validated_names[$j]}' overlaps whole-filesystem source '${validated_names[$i]}': ${validated_paths[$j]} inside ${validated_paths[$i]}"
        return 1
      fi
    done
  done
  return 0
}

backup_inspect_sources() {
  local name path any=0 sources real_path details
  local -A seen_names=() seen_paths=()
  sources=$(backup_each_source) || return 1
  while IFS=$'\t' read -r name path; do
    [[ -n "$name" || -n "$path" ]] || continue; any=1
    backup_source_name_valid "$name" || return 1
    backup_source_path_safe "$path" || return 1
    real_path=$(readlink -f -- "$path") || return 1
    [[ -z "${seen_names[$name]+x}" ]] || return 1
    [[ -z "${seen_paths[$real_path]+x}" ]] || return 1
    seen_names["$name"]=1; seen_paths["$real_path"]=1
    details=$(backup_source_inspect_one "$real_path") || return 1
    printf '%s\t%s\n' "$name" "$details"
  done <<< "$sources"
  (( any == 1 ))
}

backup_snapshot_parent_safe() {
  local path=$1 uid mode
  [[ -d "$path" && ! -L "$path" ]] || return 1
  uid=$(stat -c '%u' -- "$path" 2>/dev/null) || return 1
  mode=$(stat -c '%a' -- "$path" 2>/dev/null) || return 1
  [[ "$uid" == 0 && "$mode" =~ ^[0-7]{3,4}$ ]] || return 1
  (( (8#$mode & 8#022) == 0 ))
}

backup_private_snapshot_dir_safe() {
  local path=$1
  [[ -d "$path" && ! -L "$path" ]] || return 1
  [[ "$(stat -c '%u:%g:%a' -- "$path" 2>/dev/null)" == '0:0:700' ]]
}

backup_namespace_ensure() {
  local poolroot=$1 real_pool snap_parent ns real_ns
  real_pool=$(readlink -f -- "$poolroot") || return 1
  snap_parent="$poolroot/.snapshots"; ns="$snap_parent/storage.policy"
  [[ ! -L "$snap_parent" && ! -L "$ns" ]] || return 1
  if [[ ! -e "$snap_parent" ]]; then mkdir -- "$snap_parent" || return 1; chown 0:0 -- "$snap_parent" 2>/dev/null || return 1; chmod 0700 -- "$snap_parent" 2>/dev/null || return 1; fi
  backup_snapshot_parent_safe "$snap_parent" || return 1
  if [[ ! -e "$ns" ]]; then mkdir -- "$ns" || return 1; chown 0:0 -- "$ns" 2>/dev/null || return 1; chmod 0700 -- "$ns" 2>/dev/null || return 1; fi
  backup_private_snapshot_dir_safe "$ns" || return 1
  real_ns=$(readlink -f -- "$ns") || return 1
  [[ "$real_ns" == "$real_pool/.snapshots/storage.policy" ]] || return 1
  printf '%s\n' "$ns"
}

backup_snapshot_destination() {
  local name=$1 src=$2 stamp=$3 poolroot ns stampdir real_stamp expected
  backup_source_name_valid "$name" || return 1
  [[ "$stamp" =~ ^[0-9]{8}-[0-9]{6}$ ]] || return 1
  poolroot=$(backup_pool_root "$src") || return 1
  ns=$(backup_namespace_ensure "$poolroot") || return 1
  stampdir="$ns/$stamp"
  [[ ! -L "$stampdir" ]] || return 1
  if [[ ! -e "$stampdir" ]]; then mkdir -- "$stampdir" || return 1; chmod 0700 -- "$stampdir" 2>/dev/null || return 1; fi
  [[ -d "$stampdir" && ! -L "$stampdir" ]] || return 1
  real_stamp=$(readlink -f -- "$stampdir") || return 1
  expected=$(readlink -f -- "$poolroot")/.snapshots/storage.policy/$stamp
  [[ "$real_stamp" == "$expected" ]] || return 1
  [[ ! -e "$stampdir/$name" && ! -L "$stampdir/$name" ]] || return 1
  printf '%s/%s\n' "$stampdir" "$name"
}

backup_snapshot_create() {
  local src=$1 dest=$2 parent
  parent=$(dirname -- "$dest")
  [[ -d "$parent" && ! -L "$parent" && ! -e "$dest" && ! -L "$dest" ]] || return 1
  "$BTRFS_BIN" subvolume snapshot -r "$src" "$dest" >/dev/null
}

backup_remove_snapshot() {
  local p=$1
  [[ -e "$p" ]] || return 0
  "$BTRFS_BIN" subvolume show "$p" >/dev/null 2>&1 || return 1
  "$BTRFS_BIN" subvolume delete "$p" >/dev/null 2>&1 || return 1
  rmdir -- "$(dirname -- "$p")" 2>/dev/null || true
}

backup_remove_snapshot_no_parent() {
  local p=$1
  [[ -e "$p" ]] || return 0
  "$BTRFS_BIN" subvolume show "$p" >/dev/null 2>&1 || return 1
  "$BTRFS_BIN" subvolume delete "$p" >/dev/null 2>&1
}

backup_snapshot_artifact_path_valid() {
  local artifact=$1 name stampdir stamp ns poolroot expected real
  [[ -n "$artifact" ]] || return 1
  name=$(basename -- "$artifact") || return 1
  backup_source_name_valid "$name" || return 1
  stampdir=$(dirname -- "$artifact") || return 1
  stamp=$(basename -- "$stampdir") || return 1
  [[ "$stamp" =~ ^[0-9]{8}-[0-9]{6}$ ]] || return 1
  ns=$(dirname -- "$stampdir") || return 1
  [[ "$(basename -- "$ns")" == storage.policy ]] || return 1
  [[ "$(basename -- "$(dirname -- "$ns")")" == .snapshots ]] || return 1
  poolroot=$(dirname -- "$(dirname -- "$ns")") || return 1
  expected=$(readlink -m -- "$poolroot/.snapshots/storage.policy/$stamp/$name") || return 1
  real=$(readlink -m -- "$artifact") || return 1
  [[ "$real" == "$expected" ]]
}

backup_private_snapshot_file_safe() {
  local path=$1
  [[ -f "$path" && ! -L "$path" ]] || return 1
  [[ "$(stat -c '%u:%g:%a' -- "$path" 2>/dev/null)" == '0:0:600' ]]
}

backup_whole_snapshot_artifact_validate() {
  local artifact=$1 allow_missing=${2:-no} inventory
  inventory="$artifact/inventory.tsv"
  local top_list member_list entry base key kind identity subvol_id rel live extra expected root_seen=0
  local -A expected_members=() seen_entries=()
  backup_snapshot_artifact_path_valid "$artifact" || return 1
  backup_private_snapshot_dir_safe "$artifact" || return 1
  backup_private_snapshot_dir_safe "$artifact/members" || return 1
  backup_private_snapshot_file_safe "$inventory" || return 1
  backup_whole_inventory_equal "$inventory" "$inventory" || return 1

  while IFS=$'\t' read -r key kind identity subvol_id rel live extra; do
    [[ -z "${extra:-}" && -n "$key" && -n "$kind" ]] || return 1
    if [[ "$kind" == root ]]; then
      [[ "$key" == root && "$root_seen" -eq 0 ]] || return 1
      root_seen=1
      expected="$artifact/root"
    elif [[ "$kind" == nested ]]; then
      [[ "$key" == sv-* ]] || return 1
      [[ -z "${expected_members[$key]+x}" ]] || return 1
      expected_members["$key"]=1
      expected="$artifact/members/$key"
    else
      return 1
    fi
    if [[ -e "$expected" || -L "$expected" ]]; then
      [[ -d "$expected" && ! -L "$expected" ]] || return 1
      "$BTRFS_BIN" subvolume show "$expected" >/dev/null 2>&1 || return 1
    elif [[ "$allow_missing" != yes ]]; then
      return 1
    fi
  done < "$inventory"
  [[ "$root_seen" -eq 1 ]] || return 1

  top_list=$(mktemp "${RUNTIME_DIR:?RUNTIME_DIR not configured}/artifact-top.XXXXXX") || return 1
  if ! find "$artifact" -mindepth 1 -maxdepth 1 -print0 > "$top_list" 2>/dev/null; then rm -f -- "$top_list"; return 1; fi
  while IFS= read -r -d '' entry; do
    base=$(basename -- "$entry")
    case "$base" in inventory.tsv|root|members) ;; *) rm -f -- "$top_list"; return 1;; esac
    [[ -z "${seen_entries[$base]+x}" ]] || { rm -f -- "$top_list"; return 1; }
    seen_entries["$base"]=1
  done < "$top_list"
  rm -f -- "$top_list"
  [[ -n "${seen_entries[inventory.tsv]+x}" && -n "${seen_entries[members]+x}" ]] || return 1
  if [[ "$allow_missing" != yes ]]; then [[ -n "${seen_entries[root]+x}" ]] || return 1; fi

  member_list=$(mktemp "${RUNTIME_DIR:?RUNTIME_DIR not configured}/artifact-members.XXXXXX") || return 1
  if ! find "$artifact/members" -mindepth 1 -maxdepth 1 -print0 > "$member_list" 2>/dev/null; then rm -f -- "$member_list"; return 1; fi
  while IFS= read -r -d '' entry; do
    base=$(basename -- "$entry")
    [[ -n "${expected_members[$base]+x}" ]] || { rm -f -- "$member_list"; return 1; }
    [[ -d "$entry" && ! -L "$entry" ]] || { rm -f -- "$member_list"; return 1; }
    "$BTRFS_BIN" subvolume show "$entry" >/dev/null 2>&1 || { rm -f -- "$member_list"; return 1; }
  done < "$member_list"
  rm -f -- "$member_list"
  return 0
}

backup_whole_snapshot_partial_validate() {
  local artifact=$1 inventory=$2 key kind identity subvol_id rel live extra entry base top_list member_list
  local -A expected_members=()
  [[ -d "$artifact" && ! -L "$artifact" && -f "$inventory" && ! -L "$inventory" ]] || return 1
  backup_snapshot_artifact_path_valid "$artifact" || return 1
  backup_whole_inventory_equal "$inventory" "$inventory" || return 1
  while IFS=$'\t' read -r key kind identity subvol_id rel live extra; do
    [[ -z "${extra:-}" ]] || return 1
    case "$kind" in
      root) [[ "$key" == root ]] || return 1;;
      nested) expected_members["$key"]=1;;
      *) return 1;;
    esac
  done < "$inventory"

  top_list=$(mktemp "${RUNTIME_DIR:?RUNTIME_DIR not configured}/partial-top.XXXXXX") || return 1
  if ! find "$artifact" -mindepth 1 -maxdepth 1 -print0 > "$top_list" 2>/dev/null; then rm -f -- "$top_list"; return 1; fi
  while IFS= read -r -d '' entry; do
    base=$(basename -- "$entry")
    case "$base" in inventory.pending.tsv|inventory.tsv|root|members) ;; *) rm -f -- "$top_list"; return 1;; esac
  done < "$top_list"
  rm -f -- "$top_list"
  if [[ -e "$artifact/root" || -L "$artifact/root" ]]; then
    [[ -d "$artifact/root" && ! -L "$artifact/root" ]] || return 1
    "$BTRFS_BIN" subvolume show "$artifact/root" >/dev/null 2>&1 || return 1
  fi
  if [[ -e "$artifact/members" || -L "$artifact/members" ]]; then
    [[ -d "$artifact/members" && ! -L "$artifact/members" ]] || return 1
    member_list=$(mktemp "${RUNTIME_DIR:?RUNTIME_DIR not configured}/partial-members.XXXXXX") || return 1
    if ! find "$artifact/members" -mindepth 1 -maxdepth 1 -print0 > "$member_list" 2>/dev/null; then rm -f -- "$member_list"; return 1; fi
    while IFS= read -r -d '' entry; do
      base=$(basename -- "$entry")
      [[ -n "${expected_members[$base]+x}" ]] || { rm -f -- "$member_list"; return 1; }
      [[ -d "$entry" && ! -L "$entry" ]] || { rm -f -- "$member_list"; return 1; }
      "$BTRFS_BIN" subvolume show "$entry" >/dev/null 2>&1 || { rm -f -- "$member_list"; return 1; }
    done < "$member_list"
    rm -f -- "$member_list"
  fi
  return 0
}

backup_whole_snapshot_partial_cleanup() {
  local artifact=$1 inventory=$2 key kind identity subvol_id rel live extra snap
  local -a nested=()
  backup_whole_snapshot_partial_validate "$artifact" "$inventory" || return 1
  while IFS=$'\t' read -r key kind identity subvol_id rel live extra; do
    case "$kind" in
      root) ;;
      nested) nested+=("$artifact/members/$key");;
      *) return 1;;
    esac
  done < "$inventory"
  for snap in "${nested[@]}"; do
    if [[ -e "$snap" || -L "$snap" ]]; then backup_remove_snapshot_no_parent "$snap" || return 1; fi
  done
  if [[ -e "$artifact/root" || -L "$artifact/root" ]]; then backup_remove_snapshot_no_parent "$artifact/root" || return 1; fi
  rm -f -- "$artifact/inventory.pending.tsv" "$artifact/inventory.tsv" 2>/dev/null || true
  if [[ -d "$artifact/members" && ! -L "$artifact/members" ]]; then rmdir -- "$artifact/members" 2>/dev/null || return 1; fi
  rmdir -- "$artifact" 2>/dev/null || return 1
  rmdir -- "$(dirname -- "$artifact")" 2>/dev/null || true
  return 0
}

# Persistent-snapshot answers for one artifact cleanup: the backend state is read
# once instead of once per member snapshot. Anything short of a complete listing
# keeps every snapshot.
declare -A BP_SET=()
BP_LOADED=0 BP_ALL=0
backup_persistent_set_load(){
  local item end=0
  BP_SET=(); BP_ALL=0; BP_LOADED=1
  declare -F backup_backend_persistent_snapshots >/dev/null || { BP_LOADED=0; return 0; }
  while IFS= read -r -d '' item; do
    if [[ "$item" == END ]]; then end=1; break; fi
    if [[ "$item" == $'\x01' ]]; then BP_ALL=1; else BP_SET["$item"]=1; fi
  done < <(backup_backend_persistent_snapshots 2>/dev/null)
  (( end == 1 )) || BP_ALL=1
}
backup_persistent_set_clear(){ BP_SET=(); BP_ALL=0; BP_LOADED=0; }
backup_snapshot_is_persistent(){
  if (( BP_LOADED == 1 )); then
    (( BP_ALL == 1 )) || [[ -n "${BP_SET[$1]+x}" ]]
  else
    backup_backend_snapshot_persistent "$1"
  fi
}

backup_snapshot_artifact_cleanup() {
  local artifact=$1 inventory pending key kind identity subvol_id rel live extra snap any_left=0
  inventory="$artifact/inventory.tsv"
  pending="$artifact/inventory.pending.tsv"
  local -a snapshots=()
  if [[ ! -e "$artifact" && ! -L "$artifact" ]]; then
    backup_snapshot_artifact_path_valid "$artifact" || return 1
    rmdir -- "$(dirname -- "$artifact")" 2>/dev/null || true
    return 0
  fi
  backup_snapshot_artifact_path_valid "$artifact" || return 1

  # A single-subvolume snapshot may legitimately contain user files called
  # inventory.tsv/root/members. Btrfs object type is authoritative.
  if "$BTRFS_BIN" subvolume show "$artifact" >/dev/null 2>&1; then
    if backup_backend_snapshot_persistent "$artifact"; then return 0; fi
    backup_remove_snapshot "$artifact"
    return $?
  fi

  if [[ -f "$pending" && ! -L "$pending" && ! -e "$inventory" ]]; then
    backup_whole_snapshot_partial_cleanup "$artifact" "$pending"
    return $?
  fi
  if [[ ! -e "$inventory" && ! -e "$pending" && -d "$artifact" && ! -L "$artifact" ]]; then
    # Safe interruption window: artifact directory was registered before
    # creation and may exist briefly before its pending inventory is written.
    if find "$artifact" -mindepth 1 -maxdepth 1 -print -quit 2>/dev/null | grep -q .; then return 1; fi
    rmdir -- "$artifact" || return 1
    rmdir -- "$(dirname -- "$artifact")" 2>/dev/null || true
    return 0
  fi
  [[ -f "$inventory" && ! -L "$inventory" && ! -e "$pending" ]] || return 1
  backup_whole_snapshot_artifact_validate "$artifact" yes || return 1
  while IFS=$'\t' read -r key kind identity subvol_id rel live extra; do
    [[ -z "${extra:-}" ]] || return 1
    case "$kind" in
      root) snap="$artifact/root";;
      nested) snap="$artifact/members/$key";;
      *) return 1;;
    esac
    snapshots+=("$snap")
  done < "$inventory"
  backup_persistent_set_load
  for ((i=${#snapshots[@]}-1; i>=0; i--)); do
    snap=${snapshots[$i]}
    [[ -e "$snap" || -L "$snap" ]] || continue
    if backup_snapshot_is_persistent "$snap"; then any_left=1; continue; fi
    backup_remove_snapshot_no_parent "$snap" || { backup_persistent_set_clear; return 1; }
  done
  backup_persistent_set_clear
  if (( any_left == 0 )); then
    rm -f -- "$inventory" || return 1
    rmdir -- "$artifact/members" 2>/dev/null || return 1
    rmdir -- "$artifact" 2>/dev/null || return 1
    rmdir -- "$(dirname -- "$artifact")" 2>/dev/null || true
  fi
  return 0
}

backup_snapshot_prepare_whole_source() {
  local name=$1 src=$2 stamp=$3 artifact inv_a inv_b pending key kind identity subvol_id rel live extra snap
  artifact=$(backup_snapshot_destination "$name" "$src" "$stamp") || return 1
  inv_a=$(mktemp "${RUNTIME_DIR:?RUNTIME_DIR not configured}/whole-before.XXXXXX") || return 1
  inv_b=$(mktemp "${RUNTIME_DIR:?RUNTIME_DIR not configured}/whole-after.XXXXXX") || { rm -f -- "$inv_a"; return 1; }
  if ! backup_whole_inventory_capture "$src" "$inv_a"; then rm -f -- "$inv_a" "$inv_b"; return 1; fi
  if ! mkdir -- "$artifact"; then rm -f -- "$inv_a" "$inv_b"; return 1; fi
  chown 0:0 -- "$artifact" 2>/dev/null || { rm -f -- "$inv_a" "$inv_b"; rmdir -- "$artifact" 2>/dev/null || true; return 1; }
  chmod 0700 -- "$artifact" || { rm -f -- "$inv_a" "$inv_b"; rmdir -- "$artifact" 2>/dev/null || true; return 1; }

  # Persist Inventory A before creating any snapshot so the outer registered
  # artifact can be cleaned safely after TERM/HUP/create-then-error.
  pending="$artifact/inventory.pending.tsv"
  cp -- "$inv_a" "$pending" || { rm -f -- "$inv_a" "$inv_b"; rmdir -- "$artifact" 2>/dev/null || true; return 1; }
  chown 0:0 -- "$pending" 2>/dev/null || { rm -f -- "$pending" "$inv_a" "$inv_b"; rmdir -- "$artifact" 2>/dev/null || true; return 1; }
  chmod 0600 -- "$pending" || { rm -f -- "$pending" "$inv_a" "$inv_b"; rmdir -- "$artifact" 2>/dev/null || true; return 1; }
  if ! mkdir -- "$artifact/members"; then backup_whole_snapshot_partial_cleanup "$artifact" "$pending" || true; rm -f -- "$inv_a" "$inv_b"; return 1; fi
  chown 0:0 -- "$artifact/members" 2>/dev/null || { backup_whole_snapshot_partial_cleanup "$artifact" "$pending" || true; rm -f -- "$inv_a" "$inv_b"; return 1; }
  chmod 0700 -- "$artifact/members" || { backup_whole_snapshot_partial_cleanup "$artifact" "$pending" || true; rm -f -- "$inv_a" "$inv_b"; return 1; }

  while IFS=$'\t' read -r key kind identity subvol_id rel live extra; do
    [[ -z "${extra:-}" ]] || { backup_whole_snapshot_partial_cleanup "$artifact" "$pending" || true; rm -f -- "$inv_a" "$inv_b"; return 1; }
    case "$kind" in
      root) snap="$artifact/root";;
      nested) snap="$artifact/members/$key";;
      *) backup_whole_snapshot_partial_cleanup "$artifact" "$pending" || true; rm -f -- "$inv_a" "$inv_b"; return 1;;
    esac
    if ! backup_snapshot_create "$live" "$snap"; then
      backup_whole_snapshot_partial_cleanup "$artifact" "$pending" || true
      rm -f -- "$inv_a" "$inv_b"
      return 1
    fi
  done < "$inv_a"

  if ! backup_whole_inventory_capture "$src" "$inv_b" || ! backup_whole_inventory_equal "$inv_a" "$inv_b"; then
    sp_die "Btrfs whole-filesystem inventory changed during snapshot capture: $src"
    backup_whole_snapshot_partial_cleanup "$artifact" "$pending" || true
    rm -f -- "$inv_a" "$inv_b"
    return 1
  fi
  mv -- "$pending" "$artifact/inventory.tsv" || { backup_whole_snapshot_partial_cleanup "$artifact" "$pending" || true; rm -f -- "$inv_a" "$inv_b"; return 1; }
  rm -f -- "$inv_a" "$inv_b"
  backup_whole_snapshot_artifact_validate "$artifact" no || { backup_snapshot_artifact_cleanup "$artifact" || true; return 1; }
  printf '%s\n' "$artifact"
}

backup_snapshot_prepare_source() {
  local name=$1 src=$2 stamp=$3 mode dest
  backup_source_name_valid "$name" || return 1
  mode=$(backup_source_mode "$src") || return 1
  case "$mode" in
    whole-filesystem)
      backup_backend_supports_whole_filesystem || { sp_die "backup backend does not support whole-filesystem sources: ${BACKUP_BACKEND:-unknown}"; return 1; }
      backup_snapshot_prepare_whole_source "$name" "$src" "$stamp"
      ;;
    single-subvolume)
      dest=$(backup_snapshot_destination "$name" "$src" "$stamp") || return 1
      if ! backup_snapshot_create "$src" "$dest"; then
        if [[ -e "$dest" || -L "$dest" ]]; then backup_remove_snapshot "$dest" || true; fi
        return 1
      fi
      printf '%s\n' "$dest"
      ;;
    *) return 1;;
  esac
}

backup_cleanup_stale_snapshots() {
  local sources name src poolroot ns stamp_entry stamp candidate candidate_name stamp_list candidate_list
  local -A seen=() allowed=()
  local -a delete_candidates=()
  sources=$(backup_each_source) || return 1
  while IFS=$'\t' read -r name src; do
    [[ -n "$name" ]] || continue
    poolroot=$(backup_pool_root "$src") || return 1
    allowed["$poolroot/$name"]=1
  done <<< "$sources"

  # Validate the complete reserved namespace before deleting anything. A failed or
  # partial find traversal must never be mistaken for a complete inventory.
  while IFS=$'\t' read -r name src; do
    [[ -n "$name" ]] || continue
    poolroot=$(backup_pool_root "$src") || return 1
    [[ -n "${seen[$poolroot]+x}" ]] && continue
    seen["$poolroot"]=1
    ns=$(backup_namespace_ensure "$poolroot") || return 1

    stamp_list=$(mktemp "${RUNTIME_DIR:?RUNTIME_DIR not configured}/snapshot-stamps.XXXXXX") || return 1
    if ! find "$ns" -mindepth 1 -maxdepth 1 -print0 > "$stamp_list" 2>/dev/null; then
      rm -f -- "$stamp_list"
      sp_die "failed to fully traverse reserved snapshot namespace: $ns"
      return 1
    fi
    while IFS= read -r -d '' stamp_entry; do
      stamp=$(basename -- "$stamp_entry")
      if [[ ! -d "$stamp_entry" || -L "$stamp_entry" || ! "$stamp" =~ ^[0-9]{8}-[0-9]{6}$ ]]; then
        rm -f -- "$stamp_list"
        sp_die "unknown content in reserved snapshot namespace: $stamp_entry"
        return 1
      fi

      candidate_list=$(mktemp "${RUNTIME_DIR:?RUNTIME_DIR not configured}/snapshot-candidates.XXXXXX") || { rm -f -- "$stamp_list"; return 1; }
      if ! find "$stamp_entry" -mindepth 1 -maxdepth 1 -print0 > "$candidate_list" 2>/dev/null; then
        rm -f -- "$candidate_list" "$stamp_list"
        sp_die "failed to fully traverse reserved snapshot generation: $stamp_entry"
        return 1
      fi
      while IFS= read -r -d '' candidate; do
        candidate_name=$(basename -- "$candidate")
        if [[ ! -d "$candidate" || -L "$candidate" || -z "${allowed[$poolroot/$candidate_name]+x}" ]]; then
          rm -f -- "$candidate_list" "$stamp_list"
          sp_die "unknown content in reserved snapshot generation: $candidate"
          return 1
        fi
        if "$BTRFS_BIN" subvolume show "$candidate" >/dev/null 2>&1; then
          delete_candidates+=("$candidate")
        elif [[ -f "$candidate/inventory.tsv" && ! -L "$candidate/inventory.tsv" ]]; then
          if ! backup_whole_snapshot_artifact_validate "$candidate" yes; then
            rm -f -- "$candidate_list" "$stamp_list"
            sp_die "invalid whole-filesystem snapshot artifact in reserved generation: $candidate"
            return 1
          fi
          delete_candidates+=("$candidate")
        elif [[ -f "$candidate/inventory.pending.tsv" && ! -L "$candidate/inventory.pending.tsv" ]]; then
          # Interrupted snapshot capture must be fully validated before any
          # candidate from this namespace is deleted.
          if ! backup_whole_snapshot_partial_validate "$candidate" "$candidate/inventory.pending.tsv"; then
            rm -f -- "$candidate_list" "$stamp_list"
            sp_die "invalid interrupted whole-filesystem snapshot artifact: $candidate"
            return 1
          fi
          delete_candidates+=("$candidate")
        else
          rm -f -- "$candidate_list" "$stamp_list"
          sp_die "unknown snapshot artifact in reserved generation: $candidate"
          return 1
        fi
      done < "$candidate_list"
      rm -f -- "$candidate_list"
    done < "$stamp_list"
    rm -f -- "$stamp_list"
  done <<< "$sources"

  for candidate in "${delete_candidates[@]}"; do
    [[ -d "$candidate" && ! -L "$candidate" ]] || { sp_die "stale snapshot changed after validation: $candidate"; return 1; }
    backup_snapshot_artifact_cleanup "$candidate" || { sp_die "failed to clean stale snapshot artifact: $candidate"; return 1; }
  done
  return 0
}
backup_run_hook(){ local hook=${1:-}; [[ -z "$hook" ]] && return 0; [[ -f "$hook" && -x "$hook" ]] || { sp_die "configured backup hook is missing or not executable: $hook"; return 1; }; "$hook"; }

backup_target_init(){ backup_backend_init_target; }
backup_target_check(){ backup_backend_check_target; }
backup_repository_init(){ backup_target_init; }
backup_repository_check(){ backup_target_check; }
backup_prune_now(){
  local now=${1:-$(date +%s)}
  backup_backend_preflight || return 1
  if backup_backend_prune "$now"; then
    backup_write_epoch "$STATE_DIR/last-prune-epoch" "$now" || true
    backup_backend_list_cache 2>/dev/null || true
    return 0
  fi
  backup_backend_list_cache 2>/dev/null || true
  return 1
}

backup_fmt_duration(){ local d=$1; if (( d >= 3600 )); then printf '%dh%02dm' $((d/3600)) $((d%3600/60)); elif (( d >= 60 )); then printf '%dm%02ds' $((d/60)) $((d%60)); else printf '%ds' "$d"; fi; }

backup_record_failure(){
  local now=$1 retry
  backup_write_epoch "$(backup_failure_file)" "$now" || true
  retry=$(date -d "@$(( now + ${MIN_BACKUP_INTERVAL_HOURS:-24}*3600 ))" '+%Y-%m-%d %H:%M' 2>/dev/null || true)
  backup_event warning "next automatic backup attempt not before ${retry:-the next minimum interval}; use Backup now to retry earlier"
}

# Every configured source is snapshotted and stored independently: one failing
# source does not stop the others. The global last-backup epoch (scheduling,
# dashboard age) advances only when every source succeeded; each source also
# records its own last success under STATE_DIR/sources/.
backup_source_age_text(){
  local name=$1 now=$2 last
  last=$(backup_read_epoch "$(backup_source_state_dir)/$name.last-success")
  if (( last == 0 )); then printf 'never'; elif (( now >= last )); then printf '%s ago' "$(backup_fmt_duration $(( now - last )))"; else printf 'unknown'; fi
}
# Per-source result on flash: <name>.last-success (epoch) and <name>.last-failure
# ("epoch<TAB>reason") for the status page; a success clears the failure.
backup_source_record_ok(){
  local name=$1 now=$2 dir
  dir=$(backup_source_state_dir)
  sp_private_dir "$dir" || return 0
  backup_write_epoch "$dir/$name.last-success" "$now" || true
  rm -f -- "$dir/$name.last-failure"
}
backup_source_record_failed(){
  local name=$1 now=$2 reason=$3 dir tmp
  backup_event err "backup $name: FAILED: $reason (last successful backup of $name: $(backup_source_age_text "$name" "$now"))"
  dir=$(backup_source_state_dir)
  sp_private_dir "$dir" || return 0
  tmp="$dir/$name.last-failure.tmp.$$"
  printf '%s\t%s\n' "$now" "${reason//$'\n'/ }" > "$tmp" && mv -f -- "$tmp" "$dir/$name.last-failure" || rm -f -- "$tmp"
}

backup_run() (
  run_mode=${1:-run}
  if ! sp_bool_yes "${BACKUP_ENABLED:-yes}"; then
    # Scheduled runs stay silent; an explicit "Force backup now" must not
    # report success without doing anything.
    [[ "$run_mode" == run-force ]] || exit 0
    backup_event err 'backup refused: the backup policy is disabled (Settings -> Backup -> Backup policy)'
    exit 2
  fi

  # Not local: the EXIT trap reads post_needed/snaps after the function scope is
  # gone (the body is a subshell, so nothing leaks to the caller).
  post_needed=0; snaps=()
  local now stamp rc=0 sources name src artifact prepared='' reason='' started step_start
  local -a names=() ok_names=() failed=()
  local -A artifact_for=()
  now=${BACKUP_NOW_EPOCH:-$(date +%s)}
  started=$(date +%s)
  stamp=$(date -d "@$now" '+%Y%m%d-%H%M%S' 2>/dev/null || date '+%Y%m%d-%H%M%S')

  fail_run(){ backup_event err "backup failed: $1"; backup_record_failure "$now"; exit 1; }
  backup_capture reason backup_backend_preflight || fail_run "$reason"
  backup_capture reason backup_validate_sources || fail_run "$reason"
  backup_capture reason backup_backend_before_run || fail_run "$reason"
  sources=$(backup_each_source) || fail_run 'BACKUP_SOURCES is empty or malformed'
  while IFS=$'\t' read -r name src; do [[ -n "$name" ]] && names+=("$name"); done <<< "$sources"

  # Interrupted transactions are completed per source before the snapshot phase
  # (outside the PRE/POST hook window: a resend may take hours). A source whose
  # recovery fails is reported and skipped; the others are still backed up.
  local -A skip=()
  for name in "${names[@]}"; do
    if ! backup_capture reason backup_backend_prepare_source "$name"; then
      skip["$name"]=1; failed+=("$name")
      backup_source_record_failed "$name" "$now" "recovery of the previous backup: $reason"
    fi
  done
  backup_capture reason backup_cleanup_stale_snapshots || fail_run "stale snapshot cleanup failed in reserved namespace: $reason"
  backup_event info "backup started: ${names[*]} (generation $stamp)"

  cleanup_on_exit() {
    local original_rc=$?
    trap - EXIT INT TERM HUP
    if (( post_needed == 1 )); then backup_run_hook "${POST_BACKUP_HOOK:-}" || true; post_needed=0; fi
    local s; for s in "${snaps[@]}"; do backup_snapshot_artifact_cleanup "$s" || true; done
    exit "$original_rc"
  }
  trap cleanup_on_exit EXIT
  trap 'exit 130' INT
  trap 'exit 143' TERM
  trap 'exit 129' HUP

  # Compensation is armed before pre-hook: pre may partially quiesce services and then fail.
  post_needed=1
  if ! backup_capture reason backup_run_hook "${PRE_BACKUP_HOOK:-}"; then backup_event err "backup failed: pre-backup hook: $reason"; backup_record_failure "$now"; exit 1; fi

  while IFS=$'\t' read -r name src; do
    [[ -n "$name" ]] || continue
    [[ -z "${skip[$name]+x}" ]] || continue
    if ! artifact=$(backup_snapshot_destination "$name" "$src" "$stamp"); then
      failed+=("$name"); backup_source_record_failed "$name" "$now" "cannot prepare snapshot destination"; continue
    fi
    snaps+=("$artifact")
    if ! backup_capture reason eval 'prepared=$(backup_snapshot_prepare_source "$name" "$src" "$stamp")'; then
      failed+=("$name"); backup_source_record_failed "$name" "$now" "snapshot: $reason"; continue
    fi
    if [[ "$prepared" != "$artifact" ]]; then
      failed+=("$name"); backup_source_record_failed "$name" "$now" "snapshot preparation returned an unexpected artifact path"; continue
    fi
    artifact_for["$name"]=$artifact
  done <<< "$sources"

  if backup_capture reason backup_run_hook "${POST_BACKUP_HOOK:-}"; then
    post_needed=0
  else
    # post_needed stays 1: the EXIT trap retries the post hook once as compensation.
    backup_event err "backup failed: post-backup hook: $reason"
    backup_record_failure "$now"
    exit 1
  fi

  for name in "${names[@]}"; do
    [[ -n "${artifact_for[$name]+x}" ]] || continue
    step_start=$(date +%s)
    if backup_capture reason backup_backend_store "$now" "${artifact_for[$name]}"; then
      ok_names+=("$name")
      backup_source_record_ok "$name" "$now"
      backup_event info "backup $name: OK, generation $stamp ($(backup_fmt_duration $(( $(date +%s) - step_start ))))"
    else
      failed+=("$name")
      backup_source_record_failed "$name" "$now" "$reason"
    fi
  done

  if (( ${#failed[@]} == 0 )); then
    backup_write_epoch "$STATE_DIR/last-backup-epoch" "$now" || rc=1
    rm -f -- "$(backup_failure_file)"
    backup_event info "backup finished: all ${#names[@]} source(s) OK in $(backup_fmt_duration $(( $(date +%s) - started )))"
  else
    rc=1
    backup_event err "backup finished with errors: ${#ok_names[@]}/${#names[@]} source(s) OK; failed: ${failed[*]}"
    backup_record_failure "$now"
  fi

  # Retention still runs when some sources succeeded so their history does not
  # grow while another source keeps failing.
  if (( ${#ok_names[@]} > 0 )); then
    local last_prune prune_age
    last_prune=$(backup_read_epoch "$STATE_DIR/last-prune-epoch"); prune_age=$((now-last_prune))
    if (( last_prune==0 || now < last_prune || prune_age >= ${PRUNE_INTERVAL_HOURS:-168}*3600 )); then
      if backup_capture reason backup_backend_prune "$now" "${ok_names[@]}"; then
        backup_write_epoch "$STATE_DIR/last-prune-epoch" "$now" || true
        backup_event info "retention prune finished"
      else
        backup_event err "retention prune failed: $reason"
        rc=1
      fi
    fi
  fi
  # Refresh the list shown on the Backups tab (the destination disk is awake now).
  declare -F backup_backend_list_cache >/dev/null && { backup_backend_list_cache 2>/dev/null || true; }
  exit "$rc"
)

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
  case "${1:-}" in
    run|run-force) backup_run "$1";;
    validate) backup_validate_sources yes;;
    inspect-sources) backup_inspect_sources;;
    init-target|init-repository) backup_target_init;;
    check-target|check-repository) backup_target_check;;
    prune-now) backup_prune_now "${2:-$(date +%s)}";;
    # A summary by default (it lands in the log when run from the page);
    # --json prints the listing itself.
    list-backups)
      backup_backend_list_cache || exit 1
      if [[ "${2:-}" == --json ]]; then cat -- "$BACKUP_LIST_CACHE"
      else "$PHP_BIN" -r '$j=json_decode(file_get_contents($argv[1]),true); $n=0; foreach($j["sources"] as $s) $n+=count($s["generations"]); printf("storage.policy: %d backup(s) of %d source(s) on %s\n",$n,count($j["sources"]),$j["root"]);' -- "$BACKUP_LIST_CACHE"; fi;;
    delete-generation) backup_backend_delete_generation "${2:-}" "${3:-}";;
    restore) backup_backend_restore "${2:-}" "${3:-}" "${4:-}" "${5:-}";;
    event-due) backup_due_for_event "${2:-$(date +%s)}";;
    force-due) backup_force_due "${2:-$(date +%s)}";;
    age) backup_age_seconds "${2:-$(date +%s)}";;
    *) sp_die "usage: $0 [run|run-force|validate|inspect-sources|init-target|check-target|init-repository|check-repository|prune-now|list-backups|delete-generation NAME STAMP|restore NAME STAMP TARGET [PATH]|event-due|force-due|age]"; exit 2;;
  esac
fi
