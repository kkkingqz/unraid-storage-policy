#!/bin/bash
set -o pipefail

FINDMNT_BIN=${FINDMNT_BIN:-findmnt}
BTRFS_BACKUP_MARKER=.storage-policy-btrfs-backup
BTRFS_BACKUP_FORMAT=storage-policy-btrfs-backup-v1

backup_btrfs_root=${BTRFS_BACKUP_ROOT:-}

backup_btrfs_findmnt_field(){
  local field=$1 path=$2 value
  value=$("$FINDMNT_BIN" -n -o "$field" --target "$path" 2>/dev/null | head -n1) || return 1
  [[ -n "$value" ]] || return 1
  printf '%s\n' "$value"
}

backup_btrfs_mount_probe_path(){
  local path=$1 parent
  while [[ ! -e "$path" ]]; do
    parent=$(dirname -- "$path") || return 1
    [[ "$parent" != "$path" ]] || return 1
    path=$parent
  done
  printf '%s\n' "$path"
}

backup_btrfs_target_validate_base() {
  local root=${BTRFS_BACKUP_ROOT:-} disk diskroot fstype mount_target fsroot probe probe_mount real_disk
  [[ -n "$root" ]] || { sp_die 'BTRFS_BACKUP_ROOT is not configured'; return 1; }
  disk=$(unraid_array_data_disk_for_path "$root") || { sp_die "Btrfs backup root must be a strict child of a cached Unraid Data disk: $root"; return 1; }
  diskroot="${UNRAID_MNT_ROOT:-/mnt}/$disk"
  [[ -d "$diskroot" && ! -L "$diskroot" ]] || { sp_die "array data disk is not mounted safely: $diskroot"; return 1; }
  unraid_path_has_no_symlink_components "$root" "$diskroot" || { sp_die "Btrfs backup root contains a symlink or unsafe path component: $root"; return 1; }
  fstype=$(backup_btrfs_findmnt_field FSTYPE "$diskroot") || { sp_die "cannot resolve filesystem type for Btrfs backup disk: $diskroot"; return 1; }
  [[ "$fstype" == btrfs ]] || { sp_die "Btrfs backup disk is not mounted as btrfs: $diskroot (fstype=${fstype:-unknown})"; return 1; }
  mount_target=$(backup_btrfs_findmnt_field TARGET "$diskroot") || { sp_die "cannot resolve mount point for Btrfs backup disk: $diskroot"; return 1; }
  [[ "$(readlink -m -- "$mount_target")" == "$(readlink -m -- "$diskroot")" ]] || { sp_die "array data disk path is not its filesystem mount point: $diskroot (mount=$mount_target)"; return 1; }
  fsroot=$(backup_btrfs_findmnt_field FSROOT "$diskroot") || { sp_die "cannot resolve Btrfs filesystem root for: $diskroot"; return 1; }
  [[ "$fsroot" == / ]] || { sp_die "Btrfs backup disk must be mounted at the top-level subvolume: $diskroot (fsroot=$fsroot)"; return 1; }
  probe=$(backup_btrfs_mount_probe_path "$root") || return 1
  probe_mount=$(backup_btrfs_findmnt_field TARGET "$probe") || { sp_die "cannot resolve filesystem mount for Btrfs backup root: $root"; return 1; }
  [[ "$(readlink -m -- "$probe_mount")" == "$(readlink -m -- "$diskroot")" ]] || { sp_die "Btrfs backup root crosses a nested mount point: $root (mount=$probe_mount)"; return 1; }
  real_disk=$(readlink -f -- "$diskroot") || return 1
  if [[ -e "$root" ]]; then
    [[ -d "$root" && ! -L "$root" ]] || { sp_die "Btrfs backup root exists but is not a normal directory: $root"; return 1; }
    local real_root
    real_root=$(readlink -f -- "$root") || return 1
    [[ "$real_root" == "$real_disk/"* ]] || { sp_die "Btrfs backup root escapes selected array disk: $root"; return 1; }
  fi
  printf '%s\n' "$disk"
}
# A root directly below /mnt/diskN is the root of an Unraid user share: emhttpd
# owns its ownership/mode (nobody:users 0777 when share settings are saved), so
# any mode is accepted there. Everything the plugin keeps inside the root
# (marker, .storage-policy namespace, per-source history directories) stays
# root-owned and non-writable by others, which is verified separately.
backup_btrfs_root_is_share_root(){
  local path=${1:-} mnt_root=${UNRAID_MNT_ROOT:-/mnt} rel
  mnt_root=${mnt_root%/}
  path=${path%/}
  [[ "$path" == "$mnt_root/"* ]] || return 1
  rel=${path#"$mnt_root/"}
  [[ "$rel" =~ ^disk[1-9][0-9]*/[^/]+$ ]]
}

backup_btrfs_root_dir_valid(){
  local path=$1 uid mode
  [[ -d "$path" && ! -L "$path" ]] || return 1
  backup_btrfs_root_is_share_root "$path" && return 0
  uid=$(stat -c '%u' -- "$path" 2>/dev/null) || return 1
  mode=$(stat -c '%a' -- "$path" 2>/dev/null) || return 1
  [[ "$uid" == 0 && "$mode" =~ ^[0-7]{3,4}$ ]] || return 1
  (( (8#$mode & 8#022) == 0 ))
}

backup_btrfs_private_dir_valid(){
  local path=$1
  [[ -d "$path" && ! -L "$path" ]] || return 1
  [[ "$(stat -c '%u:%g:%a' -- "$path" 2>/dev/null)" == '0:0:700' ]]
}

# Per-source history directory ROOT/NAME: absent, or a root-owned directory
# not writable by group/others (the root itself may be a world-writable share).
backup_btrfs_history_dir_safe(){
  local path=$1 uid mode
  [[ -e "$path" || -L "$path" ]] || return 0
  [[ -d "$path" && ! -L "$path" ]] || return 1
  uid=$(stat -c '%u' -- "$path" 2>/dev/null) || return 1
  mode=$(stat -c '%a' -- "$path" 2>/dev/null) || return 1
  [[ "$uid" == 0 && "$mode" =~ ^[0-7]{3,4}$ ]] || return 1
  (( (8#$mode & 8#022) == 0 ))
}

backup_btrfs_history_dir_ensure(){
  local path=$1
  [[ -e "$path" || -L "$path" ]] || mkdir -m 0755 -- "$path" || return 1
  backup_btrfs_history_dir_safe "$path" || { sp_die "Btrfs backup source history directory is not root-owned or is writable by others: $path"; return 1; }
}

backup_btrfs_private_file_valid(){
  local path=$1
  [[ -f "$path" && ! -L "$path" ]] || return 1
  [[ "$(stat -c '%u:%g:%a' -- "$path" 2>/dev/null)" == '0:0:600' ]]
}

backup_btrfs_root_secure_ensure(){
  local root=${BTRFS_BACKUP_ROOT:?BTRFS_BACKUP_ROOT not configured}
  [[ -d "$root" && ! -L "$root" ]] || return 1
  # Leave a user share root to Unraid; see backup_btrfs_root_is_share_root.
  backup_btrfs_root_is_share_root "$root" && return 0
  chown 0:0 -- "$root" 2>/dev/null || return 1
  chmod 0700 -- "$root" 2>/dev/null || return 1
  backup_btrfs_root_dir_valid "$root"
}

backup_btrfs_internal_ensure() {
  local root=${BTRFS_BACKUP_ROOT:?BTRFS_BACKUP_ROOT not configured} disk diskroot path
  backup_btrfs_root_dir_valid "$root" || return 1
  disk=$(unraid_array_data_disk_for_path "$root") || return 1
  diskroot="${UNRAID_MNT_ROOT:-/mnt}/$disk"
  for path in "$root/.storage-policy" "$root/.storage-policy/incoming" "$root/.storage-policy/sources"; do
    if [[ -e "$path" || -L "$path" ]]; then
      [[ -d "$path" && ! -L "$path" ]] || return 1
    else
      mkdir -- "$path" || return 1
    fi
    chown 0:0 -- "$path" 2>/dev/null || return 1
    chmod 0700 -- "$path" 2>/dev/null || return 1
    backup_btrfs_private_dir_valid "$path" || return 1
    unraid_path_has_no_symlink_components "$path" "$diskroot" || return 1
  done
}

backup_btrfs_layout_structure_valid(){
  local root=${BTRFS_BACKUP_ROOT:-} marker disk diskroot path
  backup_btrfs_target_validate_base >/dev/null || return 1
  [[ -d "$root" && ! -L "$root" ]] || return 1
  marker="$root/$BTRFS_BACKUP_MARKER"
  [[ -f "$marker" && ! -L "$marker" ]] || return 1
  [[ "$(cat -- "$marker" 2>/dev/null)" == "$BTRFS_BACKUP_FORMAT" ]] || return 1
  disk=$(unraid_array_data_disk_for_path "$root") || return 1
  diskroot="${UNRAID_MNT_ROOT:-/mnt}/$disk"
  for path in "$root/.storage-policy" "$root/.storage-policy/incoming" "$root/.storage-policy/sources"; do
    [[ -d "$path" && ! -L "$path" ]] || return 1
    unraid_path_has_no_symlink_components "$path" "$diskroot" || return 1
  done
}

backup_btrfs_initialized() {
  local root=${BTRFS_BACKUP_ROOT:-} marker
  backup_btrfs_layout_structure_valid || return 1
  backup_btrfs_root_dir_valid "$root" || return 1
  marker="$root/$BTRFS_BACKUP_MARKER"
  backup_btrfs_private_file_valid "$marker" || return 1
  backup_btrfs_private_dir_valid "$root/.storage-policy" || return 1
  backup_btrfs_private_dir_valid "$root/.storage-policy/incoming" || return 1
  backup_btrfs_private_dir_valid "$root/.storage-policy/sources" || return 1
}
backup_backend_description(){ printf '%s\n' 'btrfs-send'; }

backup_backend_init_target() {
  local root=${BTRFS_BACKUP_ROOT:-} tmp list_file
  backup_btrfs_target_validate_base >/dev/null || return 1
  if [[ -e "$root" ]]; then
    [[ -d "$root" && ! -L "$root" ]] || return 1
    if [[ -e "$root/$BTRFS_BACKUP_MARKER" || -L "$root/$BTRFS_BACKUP_MARKER" ]]; then
      backup_btrfs_layout_structure_valid || { sp_die "Btrfs backup root has an invalid Storage Policy marker/layout: $root"; return 1; }
      backup_btrfs_root_secure_ensure || return 1
      backup_btrfs_internal_ensure || { sp_die "Btrfs backup root has an unsafe Storage Policy internal layout: $root"; return 1; }
      chown 0:0 -- "$root/$BTRFS_BACKUP_MARKER" 2>/dev/null || return 1
      chmod 0600 -- "$root/$BTRFS_BACKUP_MARKER" 2>/dev/null || return 1
      backup_btrfs_initialized || { sp_die "Btrfs backup root has an invalid Storage Policy marker/layout: $root"; return 1; }
      return 0
    fi
    list_file=$(mktemp "${RUNTIME_DIR:?RUNTIME_DIR not configured}/btrfs-target.XXXXXX") || return 1
    if ! find "$root" -mindepth 1 -maxdepth 1 -print -quit > "$list_file" 2>/dev/null; then
      rm -f -- "$list_file"
      sp_die "cannot safely enumerate uninitialized Btrfs backup root: $root"
      return 1
    fi
    if [[ -s "$list_file" ]]; then
      rm -f -- "$list_file"
      sp_die "refusing to adopt non-empty uninitialized Btrfs backup root: $root"
      return 1
    fi
    rm -f -- "$list_file"
  else
    mkdir -p -- "$root" || return 1
  fi
  backup_btrfs_target_validate_base >/dev/null || return 1
  backup_btrfs_root_secure_ensure || return 1
  backup_btrfs_internal_ensure || return 1
  tmp="$root/${BTRFS_BACKUP_MARKER}.tmp.$$"
  printf '%s\n' "$BTRFS_BACKUP_FORMAT" > "$tmp" || return 1
  chown 0:0 -- "$tmp" 2>/dev/null || return 1
  chmod 0600 -- "$tmp" 2>/dev/null || return 1
  mv -f -- "$tmp" "$root/$BTRFS_BACKUP_MARKER" || return 1
  backup_btrfs_initialized
}

backup_backend_check_target() {
  backup_btrfs_initialized || { sp_die "Btrfs backup target is not initialized or safe: ${BTRFS_BACKUP_ROOT:-}"; return 1; }
}

backup_btrfs_state_root(){ printf '%s\n' "${STATE_DIR:?STATE_DIR not configured}/btrfs-send"; }
backup_btrfs_parent_dir(){ printf '%s/parents\n' "$(backup_btrfs_state_root)"; }
backup_btrfs_tx_dir(){ printf '%s/transactions\n' "$(backup_btrfs_state_root)"; }
backup_btrfs_parent_file(){ printf '%s/%s.json\n' "$(backup_btrfs_parent_dir)" "$1"; }
backup_btrfs_tx_file(){ printf '%s/%s.json\n' "$(backup_btrfs_tx_dir)" "$1"; }

backup_btrfs_state_dirs_ensure(){ sp_private_dir "$(backup_btrfs_state_root)" && sp_private_dir "$(backup_btrfs_parent_dir)" && sp_private_dir "$(backup_btrfs_tx_dir)"; }

backup_btrfs_json_write(){
  local file=$1 tmp; shift
  (( $# % 2 == 0 )) || return 2
  tmp="${file}.tmp.$$"
  "$PHP_BIN" -r '
    $o=[];
    for($i=1;$i<$argc;$i+=2){ if(!array_key_exists($i+1,$argv)) exit(2); $o[(string)$argv[$i]]=(string)$argv[$i+1]; }
    echo json_encode($o,JSON_UNESCAPED_SLASHES),"\n";
  ' -- "$@" > "$tmp" || { rm -f -- "$tmp"; return 1; }
  chmod 0600 -- "$tmp" 2>/dev/null || { rm -f -- "$tmp"; return 1; }
  mv -f -- "$tmp" "$file"
}

backup_btrfs_json_get(){
  local file=$1 key=$2
  [[ -r "$file" && ! -L "$file" ]] || return 1
  "$PHP_BIN" -r '
    $v=@json_decode(@file_get_contents($argv[1]),true);
    if(!is_array($v)||!array_key_exists($argv[2],$v)||!is_scalar($v[$argv[2]])) exit(1);
    echo (string)$v[$argv[2]];
  ' -- "$file" "$key"
}

# Reads several keys of a JSON state file with one php call (one process per
# field made whole-pool runs spawn thousands of processes). Specs: VAR=key
# (required) or VAR?=key (optional, "" when absent); quote them, '?' is a glob.
# Variables are assigned in order; a missing required key stops there and
# returns 1, like the per-field reads it replaces.
backup_btrfs_json_load(){
  local __file=$1 __spec __var __key __item __i=0 __n
  shift
  local -a __vars=() __keys=() __opt=() __vals=() __have=()
  for __spec in "$@"; do
    __var=${__spec%%=*}; __key=${__spec#*=}
    if [[ "$__var" == *'?' ]]; then __opt+=(1); __var=${__var%'?'}; else __opt+=(0); fi
    __vars+=("$__var"); __keys+=("$__key")
  done
  __n=${#__keys[@]}
  if [[ -r "$__file" && ! -L "$__file" ]]; then
    while IFS= read -r -d '' __item; do
      __have+=("${__item:0:1}"); __vals+=("${__item:1}")
    done < <("$PHP_BIN" -r '
      $v=@json_decode(@file_get_contents($argv[1]),true);
      for($i=2;$i<$argc;$i++){
        $k=$argv[$i];
        if(is_array($v)&&array_key_exists($k,$v)&&is_scalar($v[$k])){
          $s=rtrim((string)$v[$k],"\n");
          if(strpos($s,"\0")===false){ echo "1",$s,"\0"; continue; }
        }
        echo "0\0";
      }
    ' -- "$__file" "${__keys[@]}" 2>/dev/null)
  fi
  (( ${#__have[@]} == __n )) || { __have=(); __vals=(); for ((__i=0;__i<__n;__i++)); do __have+=(0); __vals+=(''); done; }
  for ((__i=0;__i<__n;__i++)); do
    if [[ "${__have[__i]}" != 1 ]]; then
      (( ${__opt[__i]} == 1 )) || return 1
      printf -v "${__vars[__i]}" '%s' ''
      continue
    fi
    printf -v "${__vars[__i]}" '%s' "${__vals[__i]}"
  done
  return 0
}

backup_btrfs_source_path_for_name(){
  local want=$1 name path sources
  sources=$(backup_each_source) || return 1
  while IFS=$'\t' read -r name path; do
    [[ "$name" == "$want" ]] || continue
    readlink -f -- "$path"
    return
  done <<< "$sources"
  return 1
}


backup_btrfs_whole_parent_artifact(){
  local snapshot=$1 key=$2
  if [[ "$key" == root ]]; then dirname -- "$snapshot"; else dirname -- "$(dirname -- "$snapshot")"; fi
}

backup_btrfs_whole_retire_parent_chain(){
  local name=$1 configured_source=$2 configured_mode=$3 dir tx file key need_reset=no artifact
  local -a items=()
  local -A seen_snap=()
  dir=$(backup_btrfs_whole_parents_dir "$name")
  tx=$(backup_btrfs_whole_tx_file "$name")
  [[ ! -e "$dir" || ( -d "$dir" && ! -L "$dir" ) ]] || return 1
  [[ -d "$dir" ]] || return 0
  shopt -s nullglob
  for file in "$dir"/*.json; do
    [[ -f "$file" && ! -L "$file" ]] || { shopt -u nullglob; return 1; }
    key=$(basename -- "$file" .json)
    backup_btrfs_whole_parent_load_any_root "$name" "$key" || { shopt -u nullglob; sp_die "Btrfs whole parent state for $name/$key is invalid; manual review required"; return 1; }
    if [[ "$configured_mode" != whole-filesystem || "$WP_SOURCE" != "$configured_source" || "$WP_ROOT" != "$BTRFS_BACKUP_ROOT" ]]; then need_reset=yes; fi
    [[ -z "${seen_snap[$WP_SOURCE_SNAPSHOT]+x}" ]] || { shopt -u nullglob; sp_die "duplicate whole Btrfs source parent snapshot in state for $name"; return 1; }
    seen_snap["$WP_SOURCE_SNAPSHOT"]=1
    artifact=$(backup_btrfs_whole_parent_artifact "$WP_SOURCE_SNAPSHOT" "$key") || { shopt -u nullglob; return 1; }
    items+=("$file|$WP_SOURCE_SNAPSHOT|$key|$WP_SOURCE|$artifact")
  done
  shopt -u nullglob
  [[ "$need_reset" == yes ]] || return 0
  if [[ -e "$tx" || -L "$tx" ]]; then
    sp_die "Btrfs source mode/path/root changed for $name while a whole-filesystem transaction is active; manual recovery is required"
    return 1
  fi

  # Validate the entire retained source-parent set before deleting any member.
  # A missing snapshot is accepted only in this reset path: it is the durable
  # evidence of a prior interrupted retirement after subvolume delete but before
  # the corresponding marker was removed.
  local item marker snapshot old_key old_source old_artifact
  for item in "${items[@]}"; do
    IFS='|' read -r marker snapshot old_key old_source old_artifact <<< "$item"
    [[ -f "$marker" && ! -L "$marker" ]] || return 1
    backup_btrfs_whole_snapshot_member_path_valid "$snapshot" "$name" "$old_source" "$old_key" || { sp_die "retained whole Btrfs source snapshot is unsafe while resetting $name configuration"; return 1; }
    if [[ -e "$snapshot" || -L "$snapshot" ]]; then
      [[ -d "$snapshot" && ! -L "$snapshot" ]] || return 1
      "$BTRFS_BIN" subvolume show "$snapshot" >/dev/null 2>&1 || return 1
    fi
  done

  # Retire one marker at a time so a delete/cleanup failure is restartable.
  for item in "${items[@]}"; do
    IFS='|' read -r marker snapshot old_key old_source old_artifact <<< "$item"
    if [[ -e "$snapshot" || -L "$snapshot" ]]; then
      backup_remove_snapshot_no_parent "$snapshot" || { sp_die "failed to retire retained whole Btrfs source snapshot while resetting $name configuration"; return 1; }
    fi
    if [[ -e "$old_artifact" || -L "$old_artifact" ]]; then
      backup_snapshot_artifact_cleanup "$old_artifact" || { sp_die "failed to clean retired whole Btrfs snapshot artifact while resetting $name configuration"; return 1; }
    fi
    rm -f -- "$marker" || return 1
  done
  return 0
}

backup_btrfs_reconcile_configured_state(){
  local only=${1:-}
  local sources name configured_source configured_mode parent_file tx_file whole_tx stored_name stored_source stored_snapshot stored_root
  local metadata_file metadata_name metadata_source metadata_mode metadata_root tx_source tx_root tx_mode
  backup_btrfs_state_dirs_ensure || return 1
  sources=$(backup_each_source) || return 1
  while IFS=$'\t' read -r name configured_source; do
    [[ -n "$name" ]] || continue
    [[ -z "$only" || "$name" == "$only" ]] || continue
    backup_source_name_valid "$name" || return 1
    configured_source=$(readlink -f -- "$configured_source") || return 1
    configured_mode=$(backup_source_mode "$configured_source") || return 1
    [[ "$configured_mode" == single-subvolume || "$configured_mode" == whole-filesystem ]] || return 1
    parent_file=$(backup_btrfs_parent_file "$name")
    tx_file=$(backup_btrfs_tx_file "$name")
    whole_tx=$(backup_btrfs_whole_tx_file "$name")

    # Active transactions are authoritative. A configuration/mode change while
    # one exists must stop before any retained parent state is modified.
    if [[ -e "$tx_file" || -L "$tx_file" ]]; then
      [[ -f "$tx_file" && ! -L "$tx_file" ]] || return 1
      backup_btrfs_json_load "$tx_file" 'tx_source?=source_path' 'tx_root?=backup_root'
      [[ -n "$tx_source" && -n "$tx_root" ]] || { sp_die "invalid active Btrfs transaction for $name; manual recovery is required"; return 1; }
      if [[ "$configured_mode" != single-subvolume || "$tx_source" != "$configured_source" || "$tx_root" != "$BTRFS_BACKUP_ROOT" ]]; then
        sp_die "Btrfs source mode/path/root changed for $name while a single-subvolume transaction is active; manual recovery is required"
        return 1
      fi
    fi
    if [[ -e "$whole_tx" || -L "$whole_tx" ]]; then
      [[ -f "$whole_tx" && ! -L "$whole_tx" ]] || return 1
      backup_btrfs_json_load "$whole_tx" 'tx_mode?=source_mode' 'tx_source?=source_path' 'tx_root?=backup_root'
      [[ "$tx_mode" == whole-filesystem && -n "$tx_source" && -n "$tx_root" ]] || { sp_die "invalid active whole Btrfs transaction for $name; manual recovery is required"; return 1; }
      if [[ "$configured_mode" != whole-filesystem || "$tx_source" != "$configured_source" || "$tx_root" != "$BTRFS_BACKUP_ROOT" ]]; then
        sp_die "Btrfs source mode/path/root changed for $name while a whole-filesystem transaction is active; manual recovery is required"
        return 1
      fi
    fi

    # Legacy/v1 single-subvolume chain is implicitly source_mode=single-subvolume.
    if [[ -e "$parent_file" || -L "$parent_file" ]]; then
      [[ -f "$parent_file" && ! -L "$parent_file" ]] || return 1
      backup_btrfs_json_load "$parent_file" 'stored_name?=source_name' 'stored_source?=source_path' 'stored_snapshot?=source_snapshot' 'stored_root?=backup_root'
      [[ "$stored_name" == "$name" && -n "$stored_source" && -n "$stored_snapshot" && -n "$stored_root" ]] || {
        sp_die "Btrfs parent state for $name is invalid; manual review required"
        return 1
      }
      if [[ "$configured_mode" != single-subvolume || "$stored_source" != "$configured_source" || "$stored_root" != "$BTRFS_BACKUP_ROOT" ]]; then
        if [[ -e "$stored_snapshot" || -L "$stored_snapshot" ]]; then
          backup_btrfs_snapshot_marker_path_valid "$stored_snapshot" "$name" "$stored_source" || {
            sp_die "retained Btrfs source snapshot is unsafe while resetting $name configuration"
            return 1
          }
          [[ -d "$stored_snapshot" && ! -L "$stored_snapshot" ]] || return 1
          "$BTRFS_BIN" subvolume show "$stored_snapshot" >/dev/null 2>&1 || return 1
          backup_remove_snapshot "$stored_snapshot" || {
            sp_die "failed to retire retained Btrfs source snapshot while resetting $name configuration"
            return 1
          }
        fi
        rm -f -- "$parent_file" || return 1
      fi
    fi

    backup_btrfs_whole_retire_parent_chain "$name" "$configured_source" "$configured_mode" || return 1

    metadata_file="${BTRFS_BACKUP_ROOT:?}/.storage-policy/sources/$name.json"
    if [[ -e "$metadata_file" || -L "$metadata_file" ]]; then
      [[ -f "$metadata_file" && ! -L "$metadata_file" ]] || return 1
      backup_btrfs_json_load "$metadata_file" 'metadata_name?=source_name' 'metadata_source?=source_path' 'metadata_mode?=source_mode' 'metadata_root?=backup_root'
      [[ -n "$metadata_mode" ]] || metadata_mode=single-subvolume
      [[ -n "$metadata_root" ]] || metadata_root=$BTRFS_BACKUP_ROOT
      [[ "$metadata_name" == "$name" && -n "$metadata_source" && ( "$metadata_mode" == single-subvolume || "$metadata_mode" == whole-filesystem ) ]] || {
        sp_die "Btrfs destination source metadata for $name is invalid"
        return 1
      }
      if [[ "$metadata_source" != "$configured_source" || "$metadata_mode" != "$configured_mode" || "$metadata_root" != "$BTRFS_BACKUP_ROOT" ]]; then
        rm -f -- "$metadata_file" || return 1
      fi
    fi
  done <<< "$sources"
  return 0
}

backup_btrfs_source_metadata_ensure(){
  local name source_path mode file existing_name existing_source existing_mode existing_root
  name=$1; source_path=$2; mode=${3:-}
  [[ -n "$mode" ]] || mode=$(backup_source_mode "$source_path") || return 1
  [[ "$mode" == single-subvolume || "$mode" == whole-filesystem ]] || return 1
  file="${BTRFS_BACKUP_ROOT:?}/.storage-policy/sources/$name.json"
  [[ ! -L "$file" ]] || return 1
  if [[ -e "$file" ]]; then
    [[ -f "$file" ]] || return 1
    backup_btrfs_json_load "$file" 'existing_name?=source_name' 'existing_source?=source_path' 'existing_mode?=source_mode' 'existing_root?=backup_root'
    [[ -n "$existing_mode" ]] || existing_mode=single-subvolume
    [[ -n "$existing_root" ]] || existing_root=$BTRFS_BACKUP_ROOT
    [[ "$existing_name" == "$name" && "$existing_source" == "$source_path" && "$existing_mode" == "$mode" && "$existing_root" == "$BTRFS_BACKUP_ROOT" ]] || {
      sp_die "Btrfs destination source metadata for $name does not match the configured source mode/path/root"
      return 1
    }
    # Upgrade legacy v1 metadata in place once it has been proven compatible.
    if ! backup_btrfs_json_get "$file" source_mode >/dev/null 2>&1 || ! backup_btrfs_json_get "$file" backup_root >/dev/null 2>&1; then
      backup_btrfs_json_write "$file" source_name "$name" source_path "$source_path" source_mode "$mode" backup_root "$BTRFS_BACKUP_ROOT"
    fi
    return 0
  fi
  backup_btrfs_json_write "$file" source_name "$name" source_path "$source_path" source_mode "$mode" backup_root "$BTRFS_BACKUP_ROOT"
}

backup_btrfs_tx_write(){
  local name=$1 state=$2 source_path=$3 current=$4 previous_source=$5 previous_dest=$6 stage_dir=$7 staged=$8 final=$9 epoch=${10}
  backup_btrfs_state_dirs_ensure || return 1
  backup_btrfs_json_write "$(backup_btrfs_tx_file "$name")" \
    state "$state" source_name "$name" source_path "$source_path" current_snapshot "$current" \
    previous_source_snapshot "$previous_source" previous_destination_snapshot "$previous_dest" \
    stage_dir "$stage_dir" staged_subvolume "$staged" final_path "$final" backup_root "$BTRFS_BACKUP_ROOT" epoch "$epoch"
}

backup_btrfs_parent_write(){
  local name=$1 source_path=$2 source_snapshot=$3 destination_snapshot=$4 epoch=$5
  backup_btrfs_state_dirs_ensure || return 1
  backup_btrfs_json_write "$(backup_btrfs_parent_file "$name")" source_name "$name" source_path "$source_path" \
    source_snapshot "$source_snapshot" destination_snapshot "$destination_snapshot" backup_root "$BTRFS_BACKUP_ROOT" epoch "$epoch"
}

backup_btrfs_subvolume_field(){
  local path=$1 field=$2
  "$BTRFS_BIN" subvolume show "$path" 2>/dev/null | awk -v want="$field" '
    {
      line=$0
      pos=index(line, ":")
      if(pos==0) next
      key=substr(line,1,pos-1)
      gsub(/^[[:space:]]+|[[:space:]]+$/, "", key)
      if(key!=want) next
      value=substr(line,pos+1)
      gsub(/^[[:space:]]+|[[:space:]]+$/, "", value)
      print value
      found=1
      exit
    }
    END { if(!found) exit 1 }
  '
}

backup_btrfs_incremental_pair_valid(){
  local name=$1 source_path=$2 previous_source=$3 previous_dest=$4 source_uuid received_uuid
  [[ -n "$previous_source" && -n "$previous_dest" ]] || return 1
  backup_btrfs_snapshot_marker_path_valid "$previous_source" "$name" "$source_path" || return 1
  backup_btrfs_destination_generation_path_valid "$previous_dest" "$name" || return 1
  [[ -d "$previous_source" && ! -L "$previous_source" && -d "$previous_dest" && ! -L "$previous_dest" ]] || return 1
  "$BTRFS_BIN" subvolume show "$previous_source" >/dev/null 2>&1 || return 1
  "$BTRFS_BIN" subvolume show "$previous_dest" >/dev/null 2>&1 || return 1
  source_uuid=$(backup_btrfs_subvolume_field "$previous_source" UUID) || return 1
  received_uuid=$(backup_btrfs_subvolume_field "$previous_dest" 'Received UUID') || return 1
  [[ -n "$source_uuid" && -n "$received_uuid" && "$received_uuid" != '-' && "$source_uuid" == "$received_uuid" ]]
}
backup_btrfs_received_matches_source(){
  local source_snapshot=$1 received_snapshot=$2 source_uuid received_uuid
  [[ -d "$source_snapshot" && -d "$received_snapshot" && ! -L "$source_snapshot" && ! -L "$received_snapshot" ]] || return 1
  "$BTRFS_BIN" subvolume show "$source_snapshot" >/dev/null 2>&1 || return 1
  "$BTRFS_BIN" subvolume show "$received_snapshot" >/dev/null 2>&1 || return 1
  source_uuid=$(backup_btrfs_subvolume_field "$source_snapshot" UUID) || return 1
  received_uuid=$(backup_btrfs_subvolume_field "$received_snapshot" 'Received UUID') || return 1
  [[ -n "$source_uuid" && -n "$received_uuid" && "$received_uuid" != '-' && "$source_uuid" == "$received_uuid" ]]
}

backup_btrfs_snapshot_marker_path_valid(){
  local path=$1 name=$2 live_source=$3 poolroot ns stamp expected
  poolroot=$(backup_pool_root "$live_source") || return 1
  ns="$poolroot/$SP_SNAPSHOT_NAMESPACE"
  stamp=$(basename -- "$(dirname -- "$path")")
  [[ "$stamp" =~ ^[0-9]{8}-[0-9]{6}$ && "$(basename -- "$path")" == "$name" ]] || return 1
  expected="$ns/$stamp/$name"
  [[ "$(readlink -m -- "$path")" == "$(readlink -m -- "$expected")" ]] || return 1
  unraid_path_has_no_symlink_components "$path" "$poolroot"
}

backup_btrfs_destination_generation_path_valid(){
  local path=$1 name=$2 root=${BTRFS_BACKUP_ROOT:-} stamp disk diskroot expected
  stamp=$(basename -- "$path")
  [[ "$stamp" =~ ^[0-9]{8}-[0-9]{6}$ ]] || return 1
  expected="$root/$name/$stamp"
  [[ "$(readlink -m -- "$path")" == "$(readlink -m -- "$expected")" ]] || return 1
  backup_btrfs_history_dir_safe "$root/$name" || return 1
  disk=$(unraid_array_data_disk_for_path "$root") || return 1
  diskroot="${UNRAID_MNT_ROOT:-/mnt}/$disk"
  unraid_path_has_no_symlink_components "$path" "$diskroot"
}

backup_btrfs_tx_load(){
  local name=$1 file field
  file=$(backup_btrfs_tx_file "$name")
  [[ -r "$file" && ! -L "$file" ]] || return 1
  backup_btrfs_json_load "$file" 'BT_STATE=state' 'BT_NAME=source_name' 'BT_SOURCE=source_path' 'BT_CURRENT=current_snapshot' 'BT_PREV_SOURCE?=previous_source_snapshot' 'BT_PREV_DEST?=previous_destination_snapshot' 'BT_STAGE=stage_dir' 'BT_STAGED=staged_subvolume' 'BT_FINAL=final_path' 'BT_ROOT=backup_root' 'BT_EPOCH=epoch' || return 1
  [[ "$BT_EPOCH" =~ ^[0-9]+$ ]] || return 1
}

backup_btrfs_tx_paths_valid(){
  local name=$1 configured_source stamp expected_stage expected_staged expected_final disk diskroot
  [[ "$BT_NAME" == "$name" && "$BT_ROOT" == "$BTRFS_BACKUP_ROOT" ]] || return 1
  case "$BT_STATE" in sending|received|finalized) ;; *) return 1;; esac
  configured_source=$(backup_btrfs_source_path_for_name "$name") || return 1
  [[ "$BT_SOURCE" == "$configured_source" ]] || return 1
  backup_btrfs_snapshot_marker_path_valid "$BT_CURRENT" "$name" "$configured_source" || return 1
  stamp=$(basename -- "$(dirname -- "$BT_CURRENT")")
  expected_stage="$BTRFS_BACKUP_ROOT/.storage-policy/incoming/${name}-${stamp}"
  expected_staged="$expected_stage/$name"
  expected_final="$BTRFS_BACKUP_ROOT/$name/$stamp"
  [[ "$(readlink -m -- "$BT_STAGE")" == "$(readlink -m -- "$expected_stage")" ]] || return 1
  [[ "$(readlink -m -- "$BT_STAGED")" == "$(readlink -m -- "$expected_staged")" ]] || return 1
  [[ "$(readlink -m -- "$BT_FINAL")" == "$(readlink -m -- "$expected_final")" ]] || return 1
  disk=$(unraid_array_data_disk_for_path "$BTRFS_BACKUP_ROOT") || return 1
  diskroot="${UNRAID_MNT_ROOT:-/mnt}/$disk"
  unraid_path_has_no_symlink_components "$BT_STAGE" "$diskroot" || return 1
  unraid_path_has_no_symlink_components "$BT_STAGED" "$diskroot" || return 1
  unraid_path_has_no_symlink_components "$BT_FINAL" "$diskroot" || return 1
  backup_btrfs_history_dir_safe "$(dirname -- "$BT_FINAL")" || return 1
  if [[ -n "$BT_PREV_SOURCE" ]]; then backup_btrfs_snapshot_marker_path_valid "$BT_PREV_SOURCE" "$name" "$configured_source" || return 1; fi
  if [[ -n "$BT_PREV_DEST" ]]; then backup_btrfs_destination_generation_path_valid "$BT_PREV_DEST" "$name" || return 1; fi
}

backup_btrfs_stage_cleanup_owned(){
  local stage=$1 staged=$2 child list_file
  [[ -e "$stage" ]] || return 0
  [[ -d "$stage" && ! -L "$stage" ]] || return 1
  list_file=$(mktemp "${RUNTIME_DIR:?RUNTIME_DIR not configured}/btrfs-stage.XXXXXX") || return 1
  if ! find "$stage" -mindepth 1 -maxdepth 1 -print0 > "$list_file" 2>/dev/null; then
    rm -f -- "$list_file"
    return 1
  fi
  while IFS= read -r -d '' child; do
    if [[ "$child" != "$staged" ]]; then
      rm -f -- "$list_file"
      return 1
    fi
  done < "$list_file"
  rm -f -- "$list_file"
  if [[ -e "$staged" || -L "$staged" ]]; then
    [[ -d "$staged" && ! -L "$staged" ]] || return 1
    "$BTRFS_BIN" subvolume show "$staged" >/dev/null 2>&1 || return 1
    "$BTRFS_BIN" subvolume delete "$staged" >/dev/null 2>&1 || return 1
  fi
  rmdir -- "$stage" 2>/dev/null || return 1
}

backup_btrfs_complete_parent_from_loaded_tx(){
  local parent_file parent_source parent_dest
  [[ -d "$BT_FINAL" && ! -L "$BT_FINAL" ]] || return 1
  "$BTRFS_BIN" subvolume show "$BT_FINAL" >/dev/null 2>&1 || return 1
  [[ -d "$BT_CURRENT" && ! -L "$BT_CURRENT" ]] || { sp_die "finalized Btrfs transaction is missing its retained source snapshot for $BT_NAME"; return 1; }
  "$BTRFS_BIN" subvolume show "$BT_CURRENT" >/dev/null 2>&1 || return 1
  backup_btrfs_received_matches_source "$BT_CURRENT" "$BT_FINAL" || { sp_die "finalized Btrfs destination does not match source snapshot for $BT_NAME"; return 1; }

  # Incremental send needs the old source parent while the new stream is created,
  # but stable state must never accumulate parents. Retire the old snapshot before
  # promoting the new one. If that deletion fails, discard the new source snapshot
  # and keep the previous parent pair; the already verified destination generation
  # remains a valid backup, while source-side snapshot count stays at one.
  if [[ -n "$BT_PREV_SOURCE" && "$BT_PREV_SOURCE" != "$BT_CURRENT" && -e "$BT_PREV_SOURCE" ]]; then
    if ! backup_remove_snapshot "$BT_PREV_SOURCE"; then
      parent_file=$(backup_btrfs_parent_file "$BT_NAME")
      backup_btrfs_json_load "$parent_file" 'parent_source?=source_snapshot' 'parent_dest?=destination_snapshot'
      if [[ "$parent_source" != "$BT_PREV_SOURCE" || "$parent_dest" != "$BT_PREV_DEST" ]]; then
        sp_die "failed to retire previous Btrfs source parent and parent state changed for $BT_NAME"
        return 1
      fi
      backup_remove_snapshot "$BT_CURRENT" || { sp_die "failed to retire both previous and new Btrfs source snapshots for $BT_NAME"; return 1; }
      rm -f -- "$(backup_btrfs_tx_file "$BT_NAME")" || return 1
      return 0
    fi
  fi
  backup_btrfs_parent_write "$BT_NAME" "$BT_SOURCE" "$BT_CURRENT" "$BT_FINAL" "$BT_EPOCH" || return 1
  rm -f -- "$(backup_btrfs_tx_file "$BT_NAME")"
}
backup_btrfs_recover_received_loaded(){
  local stage_exists=0 staged_exists=0 final_exists=0
  [[ -e "$BT_STAGE" ]] && stage_exists=1
  [[ -e "$BT_STAGED" || -L "$BT_STAGED" ]] && staged_exists=1
  [[ -e "$BT_FINAL" || -L "$BT_FINAL" ]] && final_exists=1
  if (( staged_exists == 1 && final_exists == 1 )); then
    sp_die "Btrfs recovery collision for $BT_NAME: staged and final subvolumes both exist"
    return 1
  fi
  if (( final_exists == 1 )); then
    [[ ! -e "$BT_STAGE" ]] || { backup_btrfs_stage_cleanup_owned "$BT_STAGE" "$BT_STAGED" || return 1; }
    [[ -d "$BT_CURRENT" ]] || { sp_die "received-state final exists but source snapshot is missing for $BT_NAME"; return 1; }
    backup_btrfs_received_matches_source "$BT_CURRENT" "$BT_FINAL" || return 1
    backup_btrfs_tx_write "$BT_NAME" finalized "$BT_SOURCE" "$BT_CURRENT" "$BT_PREV_SOURCE" "$BT_PREV_DEST" "$BT_STAGE" "$BT_STAGED" "$BT_FINAL" "$BT_EPOCH" || return 1
    BT_STATE=finalized
    backup_btrfs_complete_parent_from_loaded_tx
    return
  fi
  if (( staged_exists == 1 )); then
    [[ -d "$BT_CURRENT" ]] || { sp_die "received Btrfs staging exists but source snapshot is missing for $BT_NAME"; return 1; }
    backup_btrfs_received_matches_source "$BT_CURRENT" "$BT_STAGED" || return 1
    backup_btrfs_history_dir_ensure "$(dirname -- "$BT_FINAL")" || return 1
    [[ ! -e "$BT_FINAL" && ! -L "$BT_FINAL" ]] || return 1
    mv -- "$BT_STAGED" "$BT_FINAL" || return 1
    rmdir -- "$BT_STAGE" 2>/dev/null || true
    backup_btrfs_tx_write "$BT_NAME" finalized "$BT_SOURCE" "$BT_CURRENT" "$BT_PREV_SOURCE" "$BT_PREV_DEST" "$BT_STAGE" "$BT_STAGED" "$BT_FINAL" "$BT_EPOCH" || return 1
    BT_STATE=finalized
    backup_btrfs_complete_parent_from_loaded_tx
    return
  fi
  if (( stage_exists == 1 )); then backup_btrfs_stage_cleanup_owned "$BT_STAGE" "$BT_STAGED" || return 1; fi
  if [[ -d "$BT_CURRENT" ]]; then
    backup_btrfs_tx_write "$BT_NAME" sending "$BT_SOURCE" "$BT_CURRENT" "$BT_PREV_SOURCE" "$BT_PREV_DEST" "$BT_STAGE" "$BT_STAGED" "$BT_FINAL" "$BT_EPOCH" || return 1
    BT_STATE=sending
    backup_btrfs_recover_sending_loaded
  else
    sp_die "received Btrfs transaction has no recoverable source or destination state for $BT_NAME"
    return 1
  fi
}

# backup_btrfs_send_receive DEST_DIR SNAPSHOT [PARENT]
# Streams SNAPSHOT (incrementally against PARENT when given) into DEST_DIR.
# The stream goes through backup/send-stream-filter.php, which lets large
# xattr replacements (Wine's user.wine.sd) apply without ENOSPC. stderr of
# all three stays on the caller's stderr (the plugin log), as before.
backup_btrfs_send_receive(){
  local dest=$1 snap=$2 parent=${3:-}
  # -q: only errors (no "At subvol ..." line per subvolume in the log).
  local -a send_args=(send -q)
  [[ -n "$parent" ]] && send_args+=(-p "$parent")
  "$BTRFS_BIN" "${send_args[@]}" "$snap" \
    | "$PHP_BIN" "$SP_PLUGIN_DIR/backup/send-stream-filter.php" \
    | "$BTRFS_BIN" receive -q "$dest"
}

backup_btrfs_stream_loaded_tx(){
  backup_btrfs_history_dir_ensure "$(dirname -- "$BT_FINAL")" || return 1
  [[ ! -e "$BT_FINAL" && ! -L "$BT_FINAL" ]] || return 1
  [[ ! -e "$BT_STAGE" && ! -L "$BT_STAGE" ]] || { backup_btrfs_stage_cleanup_owned "$BT_STAGE" "$BT_STAGED" || return 1; }
  mkdir -- "$BT_STAGE" || return 1
  if backup_btrfs_incremental_pair_valid "$BT_NAME" "$BT_SOURCE" "$BT_PREV_SOURCE" "$BT_PREV_DEST"; then
    if ! backup_btrfs_send_receive "$BT_STAGE" "$BT_CURRENT" "$BT_PREV_SOURCE"; then
      sp_die "incremental Btrfs send/receive failed for $BT_NAME"
      return 1
    fi
  else
    if ! backup_btrfs_send_receive "$BT_STAGE" "$BT_CURRENT"; then
      sp_die "full Btrfs send/receive failed for $BT_NAME"
      return 1
    fi
  fi
  "$BTRFS_BIN" subvolume show "$BT_STAGED" >/dev/null 2>&1 || return 1
  backup_btrfs_received_matches_source "$BT_CURRENT" "$BT_STAGED" || return 1
  backup_btrfs_tx_write "$BT_NAME" received "$BT_SOURCE" "$BT_CURRENT" "$BT_PREV_SOURCE" "$BT_PREV_DEST" "$BT_STAGE" "$BT_STAGED" "$BT_FINAL" "$BT_EPOCH" || return 1
  BT_STATE=received
  backup_btrfs_recover_received_loaded
}

backup_btrfs_recover_sending_loaded(){
  if [[ -e "$BT_FINAL" || -L "$BT_FINAL" ]]; then
    sp_die "Btrfs sending-state transaction unexpectedly has final destination for $BT_NAME"
    return 1
  fi
  if [[ -e "$BT_STAGE" || -L "$BT_STAGE" ]]; then backup_btrfs_stage_cleanup_owned "$BT_STAGE" "$BT_STAGED" || { sp_die "Btrfs sending-state staging contains unknown/unsafe content for $BT_NAME"; return 1; }; fi
  if [[ -d "$BT_CURRENT" && ! -L "$BT_CURRENT" ]]; then
    "$BTRFS_BIN" subvolume show "$BT_CURRENT" >/dev/null 2>&1 || return 1
    backup_btrfs_stream_loaded_tx
  else
    rm -f -- "$(backup_btrfs_tx_file "$BT_NAME")"
  fi
}

backup_btrfs_recover_one(){
  local name=$1
  backup_btrfs_tx_load "$name" || { sp_die "invalid Btrfs transaction marker for $name"; return 1; }
  backup_btrfs_tx_paths_valid "$name" || { sp_die "unsafe Btrfs transaction marker paths for $name"; return 1; }
  case "$BT_STATE" in
    sending) backup_btrfs_recover_sending_loaded;;
    received) backup_btrfs_recover_received_loaded;;
    finalized)
      if [[ -e "$BT_STAGED" || -L "$BT_STAGED" ]]; then sp_die "finalized Btrfs transaction still has staged subvolume for $name"; return 1; fi
      if [[ -e "$BT_STAGE" ]]; then backup_btrfs_stage_cleanup_owned "$BT_STAGE" "$BT_STAGED" || return 1; fi
      backup_btrfs_complete_parent_from_loaded_tx;;
  esac
}

backup_btrfs_reconcile_unconfigured_parents(){
  local dir file name configured stored_name stored_source stored_snapshot stored_root
  backup_btrfs_state_dirs_ensure || return 1
  dir=$(backup_btrfs_parent_dir)
  shopt -s nullglob
  for file in "$dir"/*.json; do
    [[ -f "$file" && ! -L "$file" ]] || { shopt -u nullglob; return 1; }
    name=$(basename -- "$file" .json)
    backup_source_name_valid "$name" || { shopt -u nullglob; sp_die "invalid Btrfs parent marker filename: $file"; return 1; }
    configured=$(backup_btrfs_source_path_for_name "$name" 2>/dev/null || true)
    [[ -z "$configured" ]] || continue

    backup_btrfs_json_load "$file" 'stored_name?=source_name' 'stored_source?=source_path' 'stored_snapshot?=source_snapshot' 'stored_root?=backup_root'
    if [[ "$stored_name" != "$name" || -z "$stored_source" || -z "$stored_snapshot" || "$stored_root" != "$BTRFS_BACKUP_ROOT" ]]; then
      shopt -u nullglob
      sp_die "orphan Btrfs parent state for unconfigured source $name is invalid; manual review required"
      return 1
    fi
    if [[ -e "$stored_snapshot" || -L "$stored_snapshot" ]]; then
      backup_btrfs_snapshot_marker_path_valid "$stored_snapshot" "$name" "$stored_source" || {
        shopt -u nullglob; sp_die "orphan Btrfs parent snapshot path is unsafe for removed source $name"; return 1;
      }
      [[ -d "$stored_snapshot" && ! -L "$stored_snapshot" ]] || { shopt -u nullglob; return 1; }
      "$BTRFS_BIN" subvolume show "$stored_snapshot" >/dev/null 2>&1 || { shopt -u nullglob; return 1; }
      backup_remove_snapshot "$stored_snapshot" || { shopt -u nullglob; sp_die "failed to retire retained Btrfs snapshot for removed source $name"; return 1; }
    fi
    rm -f -- "$file" || { shopt -u nullglob; return 1; }
  done
  shopt -u nullglob
  return 0
}

# backup_btrfs_recover_all [NAME]: with NAME, only that source's transaction.
backup_btrfs_recover_all(){
  local only=${1:-} txdir file name configured
  backup_btrfs_state_dirs_ensure || return 1
  txdir=$(backup_btrfs_tx_dir)
  shopt -s nullglob
  for file in "$txdir"/*.json; do
    [[ -f "$file" && ! -L "$file" ]] || { shopt -u nullglob; return 1; }
    name=$(basename -- "$file" .json)
    [[ -z "$only" || "$name" == "$only" ]] || continue
    backup_source_name_valid "$name" || { shopt -u nullglob; sp_die "invalid Btrfs transaction marker filename: $file"; return 1; }
    configured=$(backup_btrfs_source_path_for_name "$name" 2>/dev/null || true)
    [[ -n "$configured" ]] || { shopt -u nullglob; sp_die "orphan Btrfs transaction for unconfigured source $name requires manual review"; return 1; }
    backup_btrfs_recover_one "$name" || { shopt -u nullglob; return 1; }
  done
  shopt -u nullglob
}


backup_btrfs_whole_state_root(){ printf '%s/whole\n' "$(backup_btrfs_state_root)"; }
backup_btrfs_whole_source_state_root(){ printf '%s/%s\n' "$(backup_btrfs_whole_state_root)" "$1"; }
backup_btrfs_whole_parents_dir(){ printf '%s/parents\n' "$(backup_btrfs_whole_source_state_root "$1")"; }
backup_btrfs_whole_parent_file(){ printf '%s/%s.json\n' "$(backup_btrfs_whole_parents_dir "$1")" "$2"; }
backup_btrfs_whole_tx_dir(){ printf '%s/transaction\n' "$(backup_btrfs_whole_source_state_root "$1")"; }
backup_btrfs_whole_tx_file(){ printf '%s/tx.json\n' "$(backup_btrfs_whole_tx_dir "$1")"; }
backup_btrfs_whole_tx_inventory(){ printf '%s/inventory.tsv\n' "$(backup_btrfs_whole_tx_dir "$1")"; }
backup_btrfs_whole_tx_members_dir(){ printf '%s/members\n' "$(backup_btrfs_whole_tx_dir "$1")"; }
backup_btrfs_whole_member_file(){ printf '%s/%s.json\n' "$(backup_btrfs_whole_tx_members_dir "$1")" "$2"; }
backup_btrfs_whole_deletions_dir(){ printf '%s/deletions\n' "$(backup_btrfs_whole_source_state_root "$1")"; }
backup_btrfs_whole_delete_plan_file(){ printf '%s/%s.tsv\n' "$(backup_btrfs_whole_deletions_dir "$1")" "$2"; }

backup_btrfs_whole_member_key_valid(){
  local key=$1
  [[ "$key" == root || "$key" =~ ^sv-[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$ ]]
}

backup_btrfs_whole_uuid_valid(){
  [[ "${1:-}" =~ ^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$ ]]
}

backup_btrfs_whole_relative_path_valid(){
  local rel=${1:-} part
  [[ -n "$rel" ]] || return 1
  [[ "$rel" != /* ]] || return 1
  [[ "$rel" != *$'\n'* && "$rel" != *$'\r'* && "$rel" != *$'\t'* ]] || return 1
  if [[ "$rel" == . ]]; then return 0; fi
  IFS=/ read -r -a _sp_parts <<< "$rel"
  for part in "${_sp_parts[@]}"; do [[ -n "$part" && "$part" != . && "$part" != .. ]] || return 1; done
}

backup_btrfs_whole_source_dirs_ensure(){
  local name=$1
  backup_source_name_valid "$name" || return 1
  sp_private_dir "$(backup_btrfs_whole_state_root)" || return 1
  sp_private_dir "$(backup_btrfs_whole_source_state_root "$name")" || return 1
  sp_private_dir "$(backup_btrfs_whole_parents_dir "$name")" || return 1
}

backup_btrfs_whole_tx_dirs_ensure(){
  local name=$1
  backup_btrfs_whole_source_dirs_ensure "$name" || return 1
  sp_private_dir "$(backup_btrfs_whole_tx_dir "$name")" || return 1
  sp_private_dir "$(backup_btrfs_whole_tx_members_dir "$name")" || return 1
}

# Compatibility name used by Task-3 code/tests and snapshot persistence probes.
backup_btrfs_whole_state_dirs_ensure(){ backup_btrfs_whole_tx_dirs_ensure "$1"; }

backup_btrfs_whole_tx_write_file(){
  local file=$1 name=$2 state=$3 source_path=$4 stamp=$5 epoch=$6 stage=$7 final=$8
  case "$state" in snapshots-ready|sending|received-all|committed|parent-reconciliation) ;; *) return 1;; esac
  backup_btrfs_json_write "$file" \
    schema 2 source_name "$name" source_mode whole-filesystem source_path "$source_path" \
    stamp "$stamp" epoch "$epoch" stage_dir "$stage" final_path "$final" backup_root "$BTRFS_BACKUP_ROOT" state "$state"
}

backup_btrfs_whole_tx_write(){
  local name=$1 state=$2 source_path=$3 stamp=$4 epoch=$5 stage=$6 final=$7
  backup_btrfs_whole_tx_dirs_ensure "$name" || return 1
  backup_btrfs_whole_tx_write_file "$(backup_btrfs_whole_tx_file "$name")" "$name" "$state" "$source_path" "$stamp" "$epoch" "$stage" "$final"
}

backup_btrfs_whole_member_state_write_file(){
  local file=$1 name=$2 key=$3 kind=$4 identity=$5 rel=$6 current=$7 previous_source=$8 previous_dest=$9 staged=${10} final=${11} state=${12} use_parent=${13:-no}
  backup_btrfs_whole_member_key_valid "$key" || return 1
  case "$kind" in root|nested) ;; *) return 1;; esac
  case "$state" in pending|sending|received|removed|reconciled|reconciled-previous) ;; *) return 1;; esac
  [[ "$use_parent" == yes || "$use_parent" == no ]] || return 1
  backup_btrfs_json_write "$file" \
    key "$key" kind "$kind" identity_uuid "$identity" relative_path "$rel" \
    current_snapshot "$current" previous_source_snapshot "$previous_source" previous_destination_snapshot "$previous_dest" \
    staged_path "$staged" final_path "$final" state "$state" use_parent "$use_parent"
}

backup_btrfs_whole_member_state_write(){
  local name=$1 key=$2 kind=$3 identity=$4 rel=$5 current=$6 previous_source=$7 previous_dest=$8 staged=$9 final=${10} state=${11} use_parent=${12:-no}
  backup_btrfs_whole_tx_dirs_ensure "$name" || return 1
  backup_btrfs_whole_member_state_write_file "$(backup_btrfs_whole_member_file "$name" "$key")" "$name" "$key" "$kind" "$identity" "$rel" "$current" "$previous_source" "$previous_dest" "$staged" "$final" "$state" "$use_parent"
}

backup_btrfs_whole_parent_write(){
  local name=$1 key=$2 kind=$3 identity=$4 rel=$5 source_path=$6 source_snapshot=$7 destination_snapshot=$8 epoch=$9 stamp=${10}
  backup_btrfs_whole_member_key_valid "$key" || return 1
  backup_btrfs_whole_source_dirs_ensure "$name" || return 1
  backup_btrfs_json_write "$(backup_btrfs_whole_parent_file "$name" "$key")" \
    schema 2 source_name "$name" source_mode whole-filesystem source_path "$source_path" member_key "$key" kind "$kind" \
    identity_uuid "$identity" relative_path "$rel" source_snapshot "$source_snapshot" destination_snapshot "$destination_snapshot" \
    backup_root "$BTRFS_BACKUP_ROOT" epoch "$epoch" stamp "$stamp"
}

backup_btrfs_whole_parent_load_any_root(){
  local name=$1 key=$2 file
  backup_btrfs_whole_member_key_valid "$key" || return 1
  file=$(backup_btrfs_whole_parent_file "$name" "$key")
  [[ -f "$file" && ! -L "$file" ]] || return 1
  backup_btrfs_json_load "$file" 'WP_SCHEMA=schema' 'WP_NAME=source_name' 'WP_MODE=source_mode' 'WP_SOURCE=source_path' 'WP_KEY=member_key' 'WP_KIND=kind' 'WP_IDENTITY=identity_uuid' 'WP_REL=relative_path' 'WP_SOURCE_SNAPSHOT=source_snapshot' 'WP_DESTINATION=destination_snapshot' 'WP_ROOT=backup_root' 'WP_EPOCH=epoch' 'WP_STAMP=stamp' || return 1
  [[ "$WP_SCHEMA" == 2 && "$WP_NAME" == "$name" && "$WP_MODE" == whole-filesystem && "$WP_KEY" == "$key" ]] || return 1
  unraid_array_data_disk_for_path "$WP_ROOT" >/dev/null || return 1
  [[ "$WP_KIND" == root || "$WP_KIND" == nested ]] || return 1
  backup_btrfs_whole_uuid_valid "$WP_IDENTITY" || return 1
  backup_btrfs_whole_relative_path_valid "$WP_REL" || return 1
  if [[ "$WP_KIND" == root ]]; then [[ "$WP_KEY" == root && "$WP_REL" == . ]] || return 1; else [[ "$WP_KEY" == "sv-$WP_IDENTITY" && "$WP_REL" != . ]] || return 1; fi
  [[ "$WP_EPOCH" =~ ^[0-9]+$ && "$WP_STAMP" =~ ^[0-9]{8}-[0-9]{6}$ ]] || return 1
}

backup_btrfs_whole_parent_load(){
  backup_btrfs_whole_parent_load_any_root "$1" "$2" || return 1
  [[ "$WP_ROOT" == "$BTRFS_BACKUP_ROOT" ]]
}

backup_btrfs_whole_snapshot_member_path_valid(){
  local path=$1 name=$2 source_path=$3 key=$4 artifact expected
  backup_btrfs_whole_member_key_valid "$key" || return 1
  if [[ "$key" == root ]]; then
    artifact=$(dirname -- "$path") || return 1
    expected="$artifact/root"
  else
    artifact=$(dirname -- "$(dirname -- "$path")") || return 1
    expected="$artifact/members/$key"
  fi
  [[ "$(basename -- "$artifact")" == "$name" ]] || return 1
  [[ "$(readlink -m -- "$path")" == "$(readlink -m -- "$expected")" ]] || return 1
  backup_snapshot_artifact_path_valid "$artifact" || return 1
  [[ "$(backup_pool_root "$source_path")" == "$(backup_pool_root "$artifact")" ]] || return 1
  unraid_path_has_no_symlink_components "$path" "$(backup_pool_root "$source_path")"
}

backup_btrfs_whole_destination_member_path_valid(){
  local path=$1 name=$2 key=$3 generation stamp expected
  backup_btrfs_whole_member_key_valid "$key" || return 1
  if [[ "$key" == root ]]; then
    generation=$(dirname -- "$path") || return 1
    expected="$generation/root"
  else
    generation=$(dirname -- "$(dirname -- "$path")") || return 1
    expected="$generation/members/$key"
  fi
  stamp=$(basename -- "$generation")
  [[ "$stamp" =~ ^[0-9]{8}-[0-9]{6}$ ]] || return 1
  [[ "$(readlink -m -- "$generation")" == "$(readlink -m -- "$BTRFS_BACKUP_ROOT/$name/$stamp")" ]] || return 1
  [[ "$(readlink -m -- "$path")" == "$(readlink -m -- "$expected")" ]] || return 1
  backup_btrfs_whole_paths_valid "$name" "$stamp" "$BTRFS_BACKUP_ROOT/.storage-policy/incoming/${name}-${stamp}" "$generation" || return 1
}

backup_btrfs_whole_parent_pair_valid(){
  local name=$1 key=$2 identity=$3 source_path=$4 previous_source=$5 previous_dest=$6 source_uuid received_uuid
  [[ -n "$previous_source" && -n "$previous_dest" ]] || return 1
  backup_btrfs_whole_snapshot_member_path_valid "$previous_source" "$name" "$source_path" "$key" || return 1
  backup_btrfs_whole_destination_member_path_valid "$previous_dest" "$name" "$key" || return 1
  [[ -d "$previous_source" && ! -L "$previous_source" && -d "$previous_dest" && ! -L "$previous_dest" ]] || return 1
  "$BTRFS_BIN" subvolume show "$previous_source" >/dev/null 2>&1 || return 1
  "$BTRFS_BIN" subvolume show "$previous_dest" >/dev/null 2>&1 || return 1
  source_uuid=$(backup_btrfs_subvolume_field "$previous_source" UUID) || return 1
  received_uuid=$(backup_btrfs_subvolume_field "$previous_dest" 'Received UUID') || return 1
  [[ -n "$identity" && -n "$source_uuid" && -n "$received_uuid" && "$received_uuid" != - && "$source_uuid" == "$received_uuid" ]]
}

backup_btrfs_whole_paths_valid(){
  local name=$1 stamp=$2 stage=$3 final=$4 disk diskroot expected_stage expected_final
  backup_source_name_valid "$name" || return 1
  [[ "$stamp" =~ ^[0-9]{8}-[0-9]{6}$ ]] || return 1
  expected_stage="$BTRFS_BACKUP_ROOT/.storage-policy/incoming/${name}-${stamp}"
  expected_final="$BTRFS_BACKUP_ROOT/$name/$stamp"
  [[ "$(readlink -m -- "$stage")" == "$(readlink -m -- "$expected_stage")" ]] || return 1
  [[ "$(readlink -m -- "$final")" == "$(readlink -m -- "$expected_final")" ]] || return 1
  disk=$(unraid_array_data_disk_for_path "$BTRFS_BACKUP_ROOT") || return 1
  diskroot="${UNRAID_MNT_ROOT:-/mnt}/$disk"
  unraid_path_has_no_symlink_components "$stage" "$diskroot" || return 1
  unraid_path_has_no_symlink_components "$final" "$diskroot" || return 1
  backup_btrfs_history_dir_safe "$(dirname -- "$final")" || return 1
}

backup_btrfs_whole_tx_load(){
  local name=$1 file
  file=$(backup_btrfs_whole_tx_file "$name")
  [[ -f "$file" && ! -L "$file" ]] || return 1
  backup_btrfs_json_load "$file" 'WTX_SCHEMA=schema' 'WTX_NAME=source_name' 'WTX_MODE=source_mode' 'WTX_SOURCE=source_path' 'WTX_STAMP=stamp' 'WTX_EPOCH=epoch' 'WTX_STAGE=stage_dir' 'WTX_FINAL=final_path' 'WTX_ROOT=backup_root' 'WTX_STATE=state' || return 1
  [[ "$WTX_SCHEMA" == 2 && "$WTX_NAME" == "$name" && "$WTX_MODE" == whole-filesystem && "$WTX_ROOT" == "$BTRFS_BACKUP_ROOT" ]] || return 1
  [[ "$WTX_EPOCH" =~ ^[0-9]+$ && "$WTX_STAMP" =~ ^[0-9]{8}-[0-9]{6}$ ]] || return 1
  case "$WTX_STATE" in snapshots-ready|sending|received-all|committed|parent-reconciliation) ;; *) return 1;; esac
}

backup_btrfs_whole_member_load(){
  local name=$1 key=$2 file
  file=$(backup_btrfs_whole_member_file "$name" "$key")
  [[ -f "$file" && ! -L "$file" ]] || return 1
  backup_btrfs_json_load "$file" 'WM_KEY=key' 'WM_KIND=kind' 'WM_IDENTITY=identity_uuid' 'WM_REL=relative_path' 'WM_CURRENT?=current_snapshot' 'WM_PREV_SOURCE?=previous_source_snapshot' 'WM_PREV_DEST?=previous_destination_snapshot' 'WM_STAGED?=staged_path' 'WM_FINAL?=final_path' 'WM_STATE=state' 'WM_USE_PARENT=use_parent' || return 1
  [[ "$WM_KEY" == "$key" ]] || return 1
  backup_btrfs_whole_member_key_valid "$WM_KEY" || return 1
  [[ "$WM_KIND" == root || "$WM_KIND" == nested ]] || return 1
  [[ "$WM_USE_PARENT" == yes || "$WM_USE_PARENT" == no ]] || return 1
  case "$WM_STATE" in pending|sending|received|removed|reconciled|reconciled-previous) ;; *) return 1;; esac
}

backup_btrfs_whole_current_member_path_valid(){
  local path=$1 name=$2 source_path=$3 stamp=$4 key=$5 poolroot expected
  poolroot=$(backup_pool_root "$source_path") || return 1
  if [[ "$key" == root ]]; then expected="$poolroot/$SP_SNAPSHOT_NAMESPACE/$stamp/$name/root"; else expected="$poolroot/$SP_SNAPSHOT_NAMESPACE/$stamp/$name/members/$key"; fi
  [[ "$(readlink -m -- "$path")" == "$(readlink -m -- "$expected")" ]] || return 1
  backup_btrfs_whole_snapshot_member_path_valid "$path" "$name" "$source_path" "$key"
}

backup_btrfs_whole_staged_member_path_valid(){
  local path=$1 key=$2 expected
  if [[ "$key" == root ]]; then expected="$WTX_STAGE/root"; else expected="$WTX_STAGE/members/$key"; fi
  [[ "$(readlink -m -- "$path")" == "$(readlink -m -- "$expected")" ]]
}

backup_btrfs_whole_tx_validate(){
  local name=$1 configured tx_inventory key kind identity subvol_id rel live extra file base
  local -A expected=()
  backup_btrfs_whole_tx_load "$name" || return 1
  configured=$(backup_btrfs_source_path_for_name "$name") || return 1
  [[ "$WTX_SOURCE" == "$configured" && "$(backup_source_mode "$configured")" == whole-filesystem ]] || return 1
  backup_btrfs_whole_paths_valid "$name" "$WTX_STAMP" "$WTX_STAGE" "$WTX_FINAL" || return 1
  tx_inventory=$(backup_btrfs_whole_tx_inventory "$name")
  backup_private_snapshot_file_safe "$tx_inventory" || return 1
  backup_whole_inventory_equal "$tx_inventory" "$tx_inventory" || return 1
  while IFS=$'\t' read -r key kind identity subvol_id rel live extra; do
    [[ -z "${extra:-}" ]] || return 1
    expected["$key"]=1
    backup_btrfs_whole_member_load "$name" "$key" || return 1
    [[ "$WM_KIND" == "$kind" && "$WM_IDENTITY" == "$identity" && "$WM_REL" == "$rel" && "$WM_STATE" != removed ]] || return 1
    backup_btrfs_whole_uuid_valid "$WM_IDENTITY" || return 1
    backup_btrfs_whole_relative_path_valid "$WM_REL" || return 1
    backup_btrfs_whole_current_member_path_valid "$WM_CURRENT" "$name" "$WTX_SOURCE" "$WTX_STAMP" "$key" || return 1
    backup_btrfs_whole_staged_member_path_valid "$WM_STAGED" "$key" || return 1
    backup_btrfs_whole_destination_member_path_valid "$WM_FINAL" "$name" "$key" || return 1
    if [[ -n "$WM_PREV_SOURCE" || -n "$WM_PREV_DEST" ]]; then
      [[ -n "$WM_PREV_SOURCE" && -n "$WM_PREV_DEST" ]] || return 1
      backup_btrfs_whole_snapshot_member_path_valid "$WM_PREV_SOURCE" "$name" "$WTX_SOURCE" "$key" || return 1
      backup_btrfs_whole_destination_member_path_valid "$WM_PREV_DEST" "$name" "$key" || return 1
      if [[ "$WTX_STATE" == snapshots-ready || "$WTX_STATE" == sending || "$WTX_STATE" == received-all ]]; then
        backup_btrfs_whole_parent_load "$name" "$key" || return 1
        [[ "$WP_SOURCE" == "$WTX_SOURCE" && "$WP_SOURCE_SNAPSHOT" == "$WM_PREV_SOURCE" && "$WP_DESTINATION" == "$WM_PREV_DEST" ]] || return 1
      fi
    fi
  done < "$tx_inventory"
  shopt -s nullglob
  for file in "$(backup_btrfs_whole_tx_members_dir "$name")"/*.json; do
    [[ -f "$file" && ! -L "$file" ]] || { shopt -u nullglob; return 1; }
    base=$(basename -- "$file" .json)
    backup_btrfs_whole_member_key_valid "$base" || { shopt -u nullglob; return 1; }
    [[ -n "${expected[$base]+x}" ]] && continue
    backup_btrfs_whole_member_load "$name" "$base" || { shopt -u nullglob; return 1; }
    [[ "$WM_STATE" == removed || "$WM_STATE" == reconciled ]] || { shopt -u nullglob; return 1; }
    backup_btrfs_whole_uuid_valid "$WM_IDENTITY" || { shopt -u nullglob; return 1; }
    backup_btrfs_whole_relative_path_valid "$WM_REL" || { shopt -u nullglob; return 1; }
    [[ -z "$WM_CURRENT" && -z "$WM_STAGED" && -z "$WM_FINAL" && -n "$WM_PREV_SOURCE" && -n "$WM_PREV_DEST" ]] || { shopt -u nullglob; return 1; }
    backup_btrfs_whole_snapshot_member_path_valid "$WM_PREV_SOURCE" "$name" "$WTX_SOURCE" "$base" || { shopt -u nullglob; return 1; }
    backup_btrfs_whole_destination_member_path_valid "$WM_PREV_DEST" "$name" "$base" || { shopt -u nullglob; return 1; }
    expected["$base"]=1
  done
  shopt -u nullglob
}

backup_btrfs_whole_state_tree_cleanup_owned(){
  local dir=$1 members entry base key list
  [[ -d "$dir" && ! -L "$dir" ]] || return 1
  members="$dir/members"

  list=$(mktemp "${RUNTIME_DIR:?}/whole-state-clean.XXXXXX") || return 1
  find "$dir" -mindepth 1 -maxdepth 1 -print0 > "$list" 2>/dev/null || { rm -f -- "$list"; return 1; }
  while IFS= read -r -d '' entry; do
    base=$(basename -- "$entry")
    case "$base" in
      tx.json|inventory.tsv)
        [[ -f "$entry" && ! -L "$entry" ]] || { rm -f -- "$list"; return 1; }
        ;;
      tx.json.tmp.*|inventory.tsv.tmp.*)
        [[ "$base" =~ ^(tx\.json|inventory\.tsv)\.tmp\.[0-9]+$ && -f "$entry" && ! -L "$entry" ]] || { rm -f -- "$list"; return 1; }
        ;;
      members)
        [[ -d "$entry" && ! -L "$entry" ]] || { rm -f -- "$list"; return 1; }
        ;;
      *) rm -f -- "$list"; return 1;;
    esac
  done < "$list"
  rm -f -- "$list"

  if [[ -d "$members" ]]; then
    list=$(mktemp "${RUNTIME_DIR:?}/whole-members-clean.XXXXXX") || return 1
    find "$members" -mindepth 1 -maxdepth 1 -print0 > "$list" 2>/dev/null || { rm -f -- "$list"; return 1; }
    while IFS= read -r -d '' entry; do
      base=$(basename -- "$entry")
      if [[ "$base" == *.json ]]; then
        key=${base%.json}
      elif [[ "$base" =~ ^(.+)\.json\.tmp\.[0-9]+$ ]]; then
        key=${BASH_REMATCH[1]}
      else
        rm -f -- "$list"; return 1
      fi
      backup_btrfs_whole_member_key_valid "$key" || { rm -f -- "$list"; return 1; }
      [[ -f "$entry" && ! -L "$entry" ]] || { rm -f -- "$list"; return 1; }
    done < "$list"
    rm -f -- "$list"
    rm -f -- "$members"/*.json "$members"/*.json.tmp.* 2>/dev/null || return 1
    rmdir -- "$members" || return 1
  fi
  rm -f -- "$dir/tx.json" "$dir/inventory.tsv" "$dir"/tx.json.tmp.* "$dir"/inventory.tsv.tmp.* 2>/dev/null || return 1
  rmdir -- "$dir"
}

backup_btrfs_whole_cleanup_preparation_dirs(){
  local name=$1 root dir base list
  root=$(backup_btrfs_whole_source_state_root "$name")
  [[ -d "$root" && ! -L "$root" ]] || return 0
  list=$(mktemp "${RUNTIME_DIR:?}/whole-preparations.XXXXXX") || return 1
  find "$root" -mindepth 1 -maxdepth 1 -name 'transaction.prepare.*' -print0 > "$list" 2>/dev/null || { rm -f -- "$list"; return 1; }
  while IFS= read -r -d '' dir; do
    base=$(basename -- "$dir")
    [[ "$base" =~ ^transaction\.prepare\.[0-9]+$ ]] || { rm -f -- "$list"; return 1; }
    [[ -d "$dir" && ! -L "$dir" ]] || { rm -f -- "$list"; return 1; }
    backup_btrfs_whole_state_tree_cleanup_owned "$dir" || { rm -f -- "$list"; return 1; }
  done < "$list"
  rm -f -- "$list"
}

backup_btrfs_whole_cleanup_legacy_partial_transaction(){
  local name=$1 txdir txfile inventory key kind identity subvol_id rel live extra missing=no
  txdir=$(backup_btrfs_whole_tx_dir "$name")
  [[ -e "$txdir" || -L "$txdir" ]] || return 0
  [[ -d "$txdir" && ! -L "$txdir" ]] || return 1
  txfile=$(backup_btrfs_whole_tx_file "$name")

  if [[ ! -e "$txfile" && ! -L "$txfile" ]]; then
    # 2026.09.14.2 could die after creating/copying transaction preparation
    # state but before publishing tx.json. No send can have started yet.
    backup_btrfs_whole_state_tree_cleanup_owned "$txdir"
    return
  fi

  [[ -f "$txfile" && ! -L "$txfile" ]] || return 1
  backup_btrfs_whole_tx_load "$name" || return 1
  [[ "$WTX_STATE" == snapshots-ready ]] || return 0
  [[ ! -e "$WTX_STAGE" && ! -L "$WTX_STAGE" && ! -e "$WTX_FINAL" && ! -L "$WTX_FINAL" ]] || return 0
  inventory=$(backup_btrfs_whole_tx_inventory "$name")
  backup_private_snapshot_file_safe "$inventory" || return 1
  backup_whole_inventory_equal "$inventory" "$inventory" || return 1
  while IFS=$'\t' read -r key kind identity subvol_id rel live extra; do
    [[ -z "${extra:-}" ]] || return 1
    if [[ ! -f "$(backup_btrfs_whole_member_file "$name" "$key")" || -L "$(backup_btrfs_whole_member_file "$name" "$key")" ]]; then
      missing=yes
      break
    fi
  done < "$inventory"
  [[ "$missing" == yes ]] || return 0
  backup_btrfs_whole_state_tree_cleanup_owned "$txdir"
}

backup_btrfs_whole_tx_clear(){
  local name=$1 txdir
  txdir=$(backup_btrfs_whole_tx_dir "$name")
  backup_btrfs_whole_state_tree_cleanup_owned "$txdir"
}

backup_btrfs_whole_stage_cleanup_known_temps(){
  local stage=$WTX_STAGE file base
  [[ -d "$stage" && ! -L "$stage" ]] || return 1
  shopt -s nullglob
  for file in "$stage"/manifest.json.tmp.*; do
    base=$(basename -- "$file")
    [[ "$base" =~ ^manifest\.json\.tmp\.[0-9]+$ && -f "$file" && ! -L "$file" ]] || { shopt -u nullglob; return 1; }
    rm -f -- "$file" || { shopt -u nullglob; return 1; }
  done
  shopt -u nullglob
}

backup_btrfs_whole_stage_ensure(){
  local name=$1 stage=$WTX_STAGE entry base list
  if [[ -e "$stage" || -L "$stage" ]]; then
    [[ -d "$stage" && ! -L "$stage" ]] || return 1
    list=$(mktemp "${RUNTIME_DIR:?}/whole-stage-init.XXXXXX") || return 1
    find "$stage" -mindepth 1 -maxdepth 1 -print0 > "$list" 2>/dev/null || { rm -f -- "$list"; return 1; }
    while IFS= read -r -d '' entry; do
      base=$(basename -- "$entry")
      case "$base" in
        members) [[ -d "$entry" && ! -L "$entry" ]] || { rm -f -- "$list"; return 1; } ;;
        root) [[ -d "$entry" && ! -L "$entry" ]] && "$BTRFS_BIN" subvolume show "$entry" >/dev/null 2>&1 || { rm -f -- "$list"; return 1; } ;;
        *) rm -f -- "$list"; return 1;;
      esac
    done < "$list"
    rm -f -- "$list"
  else
    mkdir -- "$stage" || return 1
    chmod 0700 -- "$stage" || return 1
  fi

  if [[ -e "$stage/members" || -L "$stage/members" ]]; then
    [[ -d "$stage/members" && ! -L "$stage/members" ]] || return 1
  else
    mkdir -- "$stage/members" || return 1
    chmod 0700 -- "$stage/members" || return 1
  fi
  backup_btrfs_whole_stage_validate_owned "$name" no
}

backup_btrfs_whole_stage_validate_owned(){
  local name=$1 allow_manifest=${2:-no} stage=$WTX_STAGE entry base list
  [[ -d "$stage" && ! -L "$stage" ]] || return 1
  [[ -d "$stage/members" && ! -L "$stage/members" ]] || return 1
  list=$(mktemp "${RUNTIME_DIR:?}/whole-stage.XXXXXX") || return 1
  find "$stage" -mindepth 1 -maxdepth 1 -print0 > "$list" 2>/dev/null || { rm -f -- "$list"; return 1; }
  while IFS= read -r -d '' entry; do
    base=$(basename -- "$entry")
    case "$base" in
      members) ;;
      root) [[ -d "$entry" && ! -L "$entry" ]] && "$BTRFS_BIN" subvolume show "$entry" >/dev/null 2>&1 || { rm -f -- "$list"; return 1; } ;;
      manifest.json) [[ "$allow_manifest" == yes && -f "$entry" && ! -L "$entry" ]] || { rm -f -- "$list"; return 1; } ;;
      *) rm -f -- "$list"; return 1;;
    esac
  done < "$list"
  rm -f -- "$list"
  list=$(mktemp "${RUNTIME_DIR:?}/whole-members.XXXXXX") || return 1
  find "$stage/members" -mindepth 1 -maxdepth 1 -print0 > "$list" 2>/dev/null || { rm -f -- "$list"; return 1; }
  while IFS= read -r -d '' entry; do
    base=$(basename -- "$entry")
    backup_btrfs_whole_member_key_valid "$base" || { rm -f -- "$list"; return 1; }
    [[ "$base" != root && -f "$(backup_btrfs_whole_member_file "$name" "$base")" && ! -L "$(backup_btrfs_whole_member_file "$name" "$base")" ]] || { rm -f -- "$list"; return 1; }
    [[ -d "$entry" && ! -L "$entry" ]] && "$BTRFS_BIN" subvolume show "$entry" >/dev/null 2>&1 || { rm -f -- "$list"; return 1; }
  done < "$list"
  rm -f -- "$list"
}

backup_btrfs_whole_stage_member_delete(){
  local path=$1
  [[ -e "$path" || -L "$path" ]] || return 0
  [[ -d "$path" && ! -L "$path" ]] || return 1
  "$BTRFS_BIN" subvolume show "$path" >/dev/null 2>&1 || return 1
  "$BTRFS_BIN" subvolume delete "$path" >/dev/null 2>&1
}

backup_btrfs_whole_manifest_rows(){
  local name=$1 out=$2 inventory key kind identity subvol_id rel live extra source_uuid received_path
  inventory=$(backup_btrfs_whole_tx_inventory "$name")
  : > "$out" || return 1
  while IFS=$'\t' read -r key kind identity subvol_id rel live extra; do
    backup_btrfs_whole_member_load "$name" "$key" || return 1
    [[ -d "$WM_CURRENT" && ! -L "$WM_CURRENT" ]] || return 1
    source_uuid=$(backup_btrfs_subvolume_field "$WM_CURRENT" UUID) || return 1
    case "$kind" in root) received_path=root;; nested) received_path="members/$key";; *) return 1;; esac
    printf '%s\t%s\t%s\t%s\t%s\t%s\n' "$key" "$kind" "$identity" "$source_uuid" "$rel" "$received_path" >> "$out" || return 1
  done < "$inventory"
}

backup_btrfs_whole_stream_members(){
  local name=$1 key kind identity subvol_id rel live extra received_dir
  backup_btrfs_whole_stage_validate_owned "$name" no || return 1
  while IFS=$'\t' read -r key kind identity subvol_id rel live extra; do
    backup_btrfs_whole_member_load "$name" "$key" || return 1
    if [[ -e "$WM_STAGED" || -L "$WM_STAGED" ]]; then
      if [[ -d "$WM_STAGED" && ! -L "$WM_STAGED" ]] && backup_btrfs_received_matches_source "$WM_CURRENT" "$WM_STAGED"; then
        backup_btrfs_whole_member_state_write "$name" "$key" "$kind" "$identity" "$rel" "$WM_CURRENT" "$WM_PREV_SOURCE" "$WM_PREV_DEST" "$WM_STAGED" "$WM_FINAL" received "$WM_USE_PARENT" || return 1
        continue
      fi
      backup_btrfs_whole_stage_member_delete "$WM_STAGED" || { sp_die "whole Btrfs staged member is unsafe or cannot be reset: $name/$key"; return 1; }
    fi
    [[ -d "$WM_CURRENT" && ! -L "$WM_CURRENT" ]] || { sp_die "whole Btrfs current source snapshot is missing: $name/$key"; return 1; }
    "$BTRFS_BIN" subvolume show "$WM_CURRENT" >/dev/null 2>&1 || return 1
    backup_btrfs_whole_member_state_write "$name" "$key" "$kind" "$identity" "$rel" "$WM_CURRENT" "$WM_PREV_SOURCE" "$WM_PREV_DEST" "$WM_STAGED" "$WM_FINAL" sending "$WM_USE_PARENT" || return 1
    if [[ "$kind" == root ]]; then received_dir="$WTX_STAGE"; else received_dir="$WTX_STAGE/members"; fi
    if [[ "$WM_USE_PARENT" == yes ]]; then
      backup_btrfs_whole_parent_pair_valid "$name" "$key" "$identity" "$WTX_SOURCE" "$WM_PREV_SOURCE" "$WM_PREV_DEST" || { sp_die "whole Btrfs incremental parent became invalid: $name/$key"; return 1; }
      if ! backup_btrfs_send_receive "$received_dir" "$WM_CURRENT" "$WM_PREV_SOURCE"; then
        sp_die "whole Btrfs incremental receive failed for $name member $key"
        return 1
      fi
    else
      if ! backup_btrfs_send_receive "$received_dir" "$WM_CURRENT"; then
        sp_die "whole Btrfs receive failed for $name member $key"
        return 1
      fi
    fi
    [[ -d "$WM_STAGED" && ! -L "$WM_STAGED" ]] || return 1
    backup_btrfs_received_matches_source "$WM_CURRENT" "$WM_STAGED" || { sp_die "received whole Btrfs member does not match source snapshot: $name/$key"; return 1; }
    backup_btrfs_whole_member_state_write "$name" "$key" "$kind" "$identity" "$rel" "$WM_CURRENT" "$WM_PREV_SOURCE" "$WM_PREV_DEST" "$WM_STAGED" "$WM_FINAL" received "$WM_USE_PARENT" || return 1
  done < "$(backup_btrfs_whole_tx_inventory "$name")"
  backup_btrfs_whole_tx_write "$name" received-all "$WTX_SOURCE" "$WTX_STAMP" "$WTX_EPOCH" "$WTX_STAGE" "$WTX_FINAL"
}

backup_btrfs_whole_commit_received(){
  local name=$1 rows fs_uuid=''
  if [[ -e "$WTX_FINAL" || -L "$WTX_FINAL" ]]; then
    [[ ! -e "$WTX_STAGE" && -f "$WTX_FINAL/manifest.json" && ! -L "$WTX_FINAL/manifest.json" ]] || { sp_die "whole Btrfs recovery collision for $name"; return 1; }
    "$PHP_BIN" "$SP_PLUGIN_DIR/backup/btrfs-structure.php" manifest-validate "$WTX_FINAL/manifest.json" "$WTX_FINAL" "$name" "$WTX_SOURCE" "$WTX_STAMP" || return 1
    backup_btrfs_whole_tx_write "$name" committed "$WTX_SOURCE" "$WTX_STAMP" "$WTX_EPOCH" "$WTX_STAGE" "$WTX_FINAL"
    return
  fi
  backup_btrfs_whole_stage_cleanup_known_temps || return 1
  backup_btrfs_whole_stage_validate_owned "$name" yes || return 1
  local key kind identity subvol_id rel live extra
  while IFS=$'\t' read -r key kind identity subvol_id rel live extra; do
    backup_btrfs_whole_member_load "$name" "$key" || return 1
    [[ -d "$WM_STAGED" && ! -L "$WM_STAGED" ]] || return 1
    backup_btrfs_received_matches_source "$WM_CURRENT" "$WM_STAGED" || return 1
    [[ "$kind" != root ]] || fs_uuid=$identity
  done < "$(backup_btrfs_whole_tx_inventory "$name")"
  [[ -n "$fs_uuid" ]] || return 1
  if [[ ! -e "$WTX_STAGE/manifest.json" ]]; then
    rows=$(mktemp "${RUNTIME_DIR:?}/whole-manifest.XXXXXX") || return 1
    backup_btrfs_whole_manifest_rows "$name" "$rows" || { rm -f -- "$rows"; return 1; }
    "$PHP_BIN" "$SP_PLUGIN_DIR/backup/btrfs-structure.php" manifest-write "$name" "$WTX_SOURCE" "$fs_uuid" "$WTX_STAMP" "$WTX_EPOCH" "$rows" "$WTX_STAGE/manifest.json" || { rm -f -- "$rows"; return 1; }
    rm -f -- "$rows"
    chmod 0600 -- "$WTX_STAGE/manifest.json" || return 1
  fi
  "$PHP_BIN" "$SP_PLUGIN_DIR/backup/btrfs-structure.php" manifest-validate "$WTX_STAGE/manifest.json" "$WTX_STAGE" "$name" "$WTX_SOURCE" "$WTX_STAMP" || return 1
  [[ ! -e "$WTX_FINAL" && ! -L "$WTX_FINAL" ]] || return 1
  backup_btrfs_history_dir_ensure "$(dirname -- "$WTX_FINAL")" || return 1
  mv -- "$WTX_STAGE" "$WTX_FINAL" || return 1
  "$PHP_BIN" "$SP_PLUGIN_DIR/backup/btrfs-structure.php" manifest-validate "$WTX_FINAL/manifest.json" "$WTX_FINAL" "$name" "$WTX_SOURCE" "$WTX_STAMP" || return 1
  backup_btrfs_whole_tx_write "$name" committed "$WTX_SOURCE" "$WTX_STAMP" "$WTX_EPOCH" "$WTX_STAGE" "$WTX_FINAL"
}

backup_btrfs_whole_reconcile_member(){
  local name=$1 key=$2 parent_file marker_source marker_dest
  backup_btrfs_whole_member_load "$name" "$key" || return 1
  parent_file=$(backup_btrfs_whole_parent_file "$name" "$key")
  if [[ "$WM_STATE" == reconciled || "$WM_STATE" == reconciled-previous ]]; then return 0; fi

  if [[ "$WM_STATE" == removed ]]; then
    [[ -n "$WM_PREV_SOURCE" && -n "$WM_PREV_DEST" ]] || return 1
    if [[ -f "$parent_file" && ! -L "$parent_file" ]]; then
      backup_btrfs_whole_parent_load "$name" "$key" || return 1
      [[ "$WP_SOURCE_SNAPSHOT" == "$WM_PREV_SOURCE" && "$WP_DESTINATION" == "$WM_PREV_DEST" ]] || return 1
    else
      # A crash after marker removal is complete for this removed member.
      backup_btrfs_whole_member_state_write "$name" "$key" "$WM_KIND" "$WM_IDENTITY" "$WM_REL" '' "$WM_PREV_SOURCE" "$WM_PREV_DEST" '' '' reconciled no
      return 0
    fi
    if [[ -e "$WM_PREV_SOURCE" || -L "$WM_PREV_SOURCE" ]]; then
      backup_btrfs_whole_snapshot_member_path_valid "$WM_PREV_SOURCE" "$name" "$WTX_SOURCE" "$key" || return 1
      backup_remove_snapshot_no_parent "$WM_PREV_SOURCE" || { backup_btrfs_whole_tx_write "$name" parent-reconciliation "$WTX_SOURCE" "$WTX_STAMP" "$WTX_EPOCH" "$WTX_STAGE" "$WTX_FINAL"; return 1; }
    fi
    rm -f -- "$parent_file" || return 1
    backup_btrfs_whole_member_state_write "$name" "$key" "$WM_KIND" "$WM_IDENTITY" "$WM_REL" '' "$WM_PREV_SOURCE" "$WM_PREV_DEST" '' '' reconciled no
    return 0
  fi

  [[ -d "$WM_FINAL" && ! -L "$WM_FINAL" ]] || return 1
  if [[ -e "$WM_CURRENT" || -L "$WM_CURRENT" ]]; then
    [[ -d "$WM_CURRENT" && ! -L "$WM_CURRENT" ]] || return 1
    backup_btrfs_received_matches_source "$WM_CURRENT" "$WM_FINAL" || return 1
  fi

  # Crash-safe fallback: if the current snapshot is already gone but the old
  # parent marker/pair is still intact, the previous reconciliation attempt
  # reached the deliberate fallback path and died before persisting its member
  # state. Preserve that only valid incremental pair instead of deleting it.
  if [[ ! -e "$WM_CURRENT" && ! -L "$WM_CURRENT" && -n "$WM_PREV_SOURCE" && -n "$WM_PREV_DEST" ]]; then
    [[ -f "$parent_file" && ! -L "$parent_file" ]] || return 1
    backup_btrfs_whole_parent_load "$name" "$key" || return 1
    [[ "$WP_SOURCE" == "$WTX_SOURCE" && "$WP_IDENTITY" == "$WM_IDENTITY" \
       && "$WP_SOURCE_SNAPSHOT" == "$WM_PREV_SOURCE" && "$WP_DESTINATION" == "$WM_PREV_DEST" ]] || return 1
    backup_btrfs_whole_parent_pair_valid "$name" "$key" "$WM_IDENTITY" "$WTX_SOURCE" "$WM_PREV_SOURCE" "$WM_PREV_DEST" || return 1
    backup_btrfs_whole_member_state_write "$name" "$key" "$WM_KIND" "$WM_IDENTITY" "$WM_REL" "$WM_CURRENT" "$WM_PREV_SOURCE" "$WM_PREV_DEST" "$WM_STAGED" "$WM_FINAL" reconciled-previous "$WM_USE_PARENT" || return 1
    return 0
  fi

  # Idempotent recovery: a new parent marker may already have been published.
  if [[ -f "$parent_file" && ! -L "$parent_file" ]]; then
    backup_btrfs_whole_parent_load "$name" "$key" || return 1
    if [[ "$WP_SOURCE_SNAPSHOT" == "$WM_CURRENT" && "$WP_DESTINATION" == "$WM_FINAL" && "$WP_IDENTITY" == "$WM_IDENTITY" ]]; then
      [[ -d "$WM_CURRENT" && ! -L "$WM_CURRENT" ]] || return 1
      backup_btrfs_whole_member_state_write "$name" "$key" "$WM_KIND" "$WM_IDENTITY" "$WM_REL" "$WM_CURRENT" "$WM_PREV_SOURCE" "$WM_PREV_DEST" "$WM_STAGED" "$WM_FINAL" reconciled "$WM_USE_PARENT" || return 1
      return 0
    fi
  fi

  if [[ -n "$WM_PREV_SOURCE" && "$WM_PREV_SOURCE" != "$WM_CURRENT" ]]; then
    if [[ -e "$WM_PREV_SOURCE" || -L "$WM_PREV_SOURCE" ]]; then
      backup_btrfs_whole_snapshot_member_path_valid "$WM_PREV_SOURCE" "$name" "$WTX_SOURCE" "$key" || return 1
      if ! backup_remove_snapshot_no_parent "$WM_PREV_SOURCE"; then
        if [[ -e "$WM_CURRENT" || -L "$WM_CURRENT" ]] && backup_remove_snapshot_no_parent "$WM_CURRENT"; then
          # Keep the previous parent pair for this member; destination generation remains valid.
          [[ -f "$parent_file" && ! -L "$parent_file" ]] || return 1
          backup_btrfs_whole_parent_load "$name" "$key" || return 1
          [[ "$WP_SOURCE_SNAPSHOT" == "$WM_PREV_SOURCE" && "$WP_DESTINATION" == "$WM_PREV_DEST" ]] || return 1
          backup_btrfs_whole_member_state_write "$name" "$key" "$WM_KIND" "$WM_IDENTITY" "$WM_REL" "$WM_CURRENT" "$WM_PREV_SOURCE" "$WM_PREV_DEST" "$WM_STAGED" "$WM_FINAL" reconciled-previous "$WM_USE_PARENT" || return 1
          return 0
        fi
        backup_btrfs_whole_tx_write "$name" parent-reconciliation "$WTX_SOURCE" "$WTX_STAMP" "$WTX_EPOCH" "$WTX_STAGE" "$WTX_FINAL"
        return 1
      fi
    fi
  fi

  [[ -d "$WM_CURRENT" && ! -L "$WM_CURRENT" ]] || { sp_die "whole Btrfs current parent snapshot disappeared before promotion: $name/$key"; return 1; }
  backup_btrfs_whole_parent_write "$name" "$key" "$WM_KIND" "$WM_IDENTITY" "$WM_REL" "$WTX_SOURCE" "$WM_CURRENT" "$WM_FINAL" "$WTX_EPOCH" "$WTX_STAMP" || { backup_btrfs_whole_tx_write "$name" parent-reconciliation "$WTX_SOURCE" "$WTX_STAMP" "$WTX_EPOCH" "$WTX_STAGE" "$WTX_FINAL"; return 1; }
  backup_btrfs_whole_member_state_write "$name" "$key" "$WM_KIND" "$WM_IDENTITY" "$WM_REL" "$WM_CURRENT" "$WM_PREV_SOURCE" "$WM_PREV_DEST" "$WM_STAGED" "$WM_FINAL" reconciled "$WM_USE_PARENT"
}

backup_btrfs_whole_reconcile_parents(){
  local name=$1 file key artifact current_artifact
  local -A previous_artifacts=()
  backup_btrfs_whole_tx_write "$name" parent-reconciliation "$WTX_SOURCE" "$WTX_STAMP" "$WTX_EPOCH" "$WTX_STAGE" "$WTX_FINAL" || return 1
  shopt -s nullglob
  for file in "$(backup_btrfs_whole_tx_members_dir "$name")"/*.json; do
    key=$(basename -- "$file" .json)
    backup_btrfs_whole_reconcile_member "$name" "$key" || { shopt -u nullglob; return 1; }
    if [[ -n "$WM_PREV_SOURCE" ]]; then
      artifact=$(backup_btrfs_whole_parent_artifact "$WM_PREV_SOURCE" "$key") || continue
      current_artifact=''
      [[ -z "$WM_CURRENT" ]] || current_artifact=$(backup_btrfs_whole_parent_artifact "$WM_CURRENT" "$key") || true
      [[ "$artifact" == "$current_artifact" ]] || previous_artifacts["$artifact"]=1
    fi
  done
  shopt -u nullglob
  backup_btrfs_whole_tx_clear "$name" || return 1
  # Member promotion deletes the previous parent snapshots one by one; remove the
  # emptied bundle (inventory.tsv, members/, stamp directory) now instead of
  # leaving it for the next run's stale sweep. Snapshots still recorded as
  # parents (reconciled-previous fallback) are kept by the cleanup itself.
  for artifact in "${!previous_artifacts[@]}"; do
    backup_snapshot_artifact_cleanup "$artifact" || printf 'storage.policy: previous whole Btrfs snapshot bundle left for the next run: %s\n' "$artifact" >&2
  done
  return 0
}

backup_btrfs_whole_recover_one(){
  local name=$1
  while :; do
    backup_btrfs_whole_tx_validate "$name" || { sp_die "invalid/unsafe whole Btrfs transaction for $name"; return 1; }
    case "$WTX_STATE" in
      snapshots-ready|sending)
        [[ ! -e "$WTX_FINAL" && ! -L "$WTX_FINAL" ]] || { sp_die "whole Btrfs sending transaction unexpectedly has a final generation: $name"; return 1; }
        backup_btrfs_whole_stage_ensure "$name" || { sp_die "whole Btrfs staging layout is unsafe for $name"; return 1; }
        backup_btrfs_whole_tx_write "$name" sending "$WTX_SOURCE" "$WTX_STAMP" "$WTX_EPOCH" "$WTX_STAGE" "$WTX_FINAL" || return 1
        backup_btrfs_whole_tx_load "$name" || return 1
        backup_btrfs_whole_stream_members "$name" || return 1
        ;;
      received-all)
        backup_btrfs_whole_commit_received "$name" || return 1
        ;;
      committed|parent-reconciliation)
        [[ -d "$WTX_FINAL" && ! -L "$WTX_FINAL" && ! -e "$WTX_STAGE" ]] || { sp_die "whole Btrfs committed transaction has unsafe destination state: $name"; return 1; }
        "$PHP_BIN" "$SP_PLUGIN_DIR/backup/btrfs-structure.php" manifest-validate "$WTX_FINAL/manifest.json" "$WTX_FINAL" "$name" "$WTX_SOURCE" "$WTX_STAMP" || return 1
        backup_btrfs_whole_reconcile_parents "$name"
        return
        ;;
    esac
  done
}

backup_btrfs_reconcile_unconfigured_whole_parents(){
  local root dir name configured txdir parents
  root=$(backup_btrfs_whole_state_root)
  [[ -e "$root" ]] || return 0
  [[ -d "$root" && ! -L "$root" ]] || return 1
  shopt -s nullglob
  for dir in "$root"/*; do
    [[ -d "$dir" && ! -L "$dir" ]] || { shopt -u nullglob; return 1; }
    name=$(basename -- "$dir")
    backup_source_name_valid "$name" || { shopt -u nullglob; return 1; }
    configured=$(backup_btrfs_source_path_for_name "$name" 2>/dev/null || true)
    [[ -z "$configured" ]] || continue

    txdir=$(backup_btrfs_whole_tx_dir "$name")
    if [[ -e "$txdir" || -L "$txdir" ]]; then
      [[ -d "$txdir" && ! -L "$txdir" ]] || { shopt -u nullglob; return 1; }
      if find "$txdir" -mindepth 1 -print -quit 2>/dev/null | grep -q .; then
        shopt -u nullglob
        sp_die "orphan whole Btrfs transaction/preparation for unconfigured source $name requires manual review"
        return 1
      fi
      rmdir -- "$txdir" 2>/dev/null || true
    fi

    parents=$(backup_btrfs_whole_parents_dir "$name")
    if [[ -d "$parents" && ! -L "$parents" ]]; then
      backup_btrfs_whole_retire_parent_chain "$name" '' removed || { shopt -u nullglob; return 1; }
      rmdir -- "$parents" 2>/dev/null || true
    elif [[ -e "$parents" || -L "$parents" ]]; then
      shopt -u nullglob
      return 1
    fi

    # Keep the source-state root only when it contains another known state object.
    rmdir -- "$dir" 2>/dev/null || true
  done
  shopt -u nullglob
  return 0
}

# backup_btrfs_whole_recover_all [NAME]: with NAME, only that source's state.
backup_btrfs_whole_recover_all(){
  local only=${1:-} root dir name configured tx
  root=$(backup_btrfs_whole_state_root)
  [[ -e "$root" ]] || return 0
  [[ -d "$root" && ! -L "$root" ]] || return 1
  shopt -s nullglob
  for dir in "$root"/*; do
    [[ -z "$only" || "$(basename -- "$dir")" == "$only" ]] || continue
    [[ -d "$dir" && ! -L "$dir" ]] || { shopt -u nullglob; return 1; }
    name=$(basename -- "$dir"); backup_source_name_valid "$name" || { shopt -u nullglob; return 1; }
    backup_btrfs_whole_cleanup_preparation_dirs "$name" || { shopt -u nullglob; return 1; }
    backup_btrfs_whole_cleanup_legacy_partial_transaction "$name" || { shopt -u nullglob; return 1; }
    tx=$(backup_btrfs_whole_tx_file "$name")
    [[ -e "$tx" || -L "$tx" ]] || continue
    configured=$(backup_btrfs_source_path_for_name "$name" 2>/dev/null || true)
    [[ -n "$configured" ]] || { shopt -u nullglob; sp_die "orphan whole Btrfs transaction for unconfigured source $name requires manual review"; return 1; }
    backup_btrfs_whole_recover_one "$name" || { shopt -u nullglob; return 1; }
  done
  shopt -u nullglob
}

backup_btrfs_whole_prepare_transaction() (
  local name source_path artifact stamp epoch inventory stage final txdir prepare tx_inventory published=no
  local key kind identity subvol_id rel live extra snap staged final_member parent_file use_parent prev_source prev_dest file pkey
  local -A current=()
  name=$1
  source_path=$2
  artifact=$3
  stamp=$4
  epoch=$5
  inventory="$artifact/inventory.tsv"
  stage="$BTRFS_BACKUP_ROOT/.storage-policy/incoming/${name}-${stamp}"
  final="$BTRFS_BACKUP_ROOT/$name/$stamp"
  txdir=$(backup_btrfs_whole_tx_dir "$name")
  prepare="$(backup_btrfs_whole_source_state_root "$name")/transaction.prepare.$$"

  cleanup_prepare(){
    if [[ "$published" != yes && -d "$prepare" && ! -L "$prepare" ]]; then
      backup_btrfs_whole_state_tree_cleanup_owned "$prepare" >/dev/null 2>&1 || true
    fi
  }
  trap cleanup_prepare EXIT

  backup_btrfs_whole_paths_valid "$name" "$stamp" "$stage" "$final" || return 1
  [[ ! -e "$stage" && ! -L "$stage" && ! -e "$final" && ! -L "$final" ]] || { sp_die "Btrfs whole backup destination/staging collision for $name"; return 1; }
  backup_btrfs_whole_source_dirs_ensure "$name" || return 1
  backup_btrfs_whole_cleanup_preparation_dirs "$name" || return 1
  [[ ! -e "$txdir" && ! -L "$txdir" ]] || { sp_die "whole Btrfs transaction already exists for $name"; return 1; }
  [[ ! -e "$prepare" && ! -L "$prepare" ]] || return 1
  mkdir -- "$prepare" || return 1
  chmod 0700 -- "$prepare" || return 1
  mkdir -- "$prepare/members" || return 1
  chmod 0700 -- "$prepare/members" || return 1

  tx_inventory="$prepare/inventory.tsv"
  cp -- "$inventory" "$tx_inventory" || return 1
  chown 0:0 -- "$tx_inventory" 2>/dev/null || return 1
  chmod 0600 -- "$tx_inventory" || return 1
  backup_whole_inventory_equal "$inventory" "$tx_inventory" || return 1

  while IFS=$'\t' read -r key kind identity subvol_id rel live extra; do
    [[ -z "${extra:-}" ]] || return 1
    current["$key"]=1
    case "$kind" in
      root) snap="$artifact/root"; staged="$stage/root"; final_member="$final/root";;
      nested) snap="$artifact/members/$key"; staged="$stage/members/$key"; final_member="$final/members/$key";;
      *) return 1;;
    esac
    [[ -d "$snap" && ! -L "$snap" ]] || return 1
    "$BTRFS_BIN" subvolume show "$snap" >/dev/null 2>&1 || return 1
    prev_source=''; prev_dest=''; use_parent=no
    parent_file=$(backup_btrfs_whole_parent_file "$name" "$key")
    if [[ -e "$parent_file" || -L "$parent_file" ]]; then
      [[ -f "$parent_file" && ! -L "$parent_file" ]] || return 1
      backup_btrfs_whole_parent_load "$name" "$key" || { sp_die "invalid whole Btrfs parent marker: $name/$key"; return 1; }
      [[ "$WP_SOURCE" == "$source_path" ]] || return 1
      prev_source=$WP_SOURCE_SNAPSHOT; prev_dest=$WP_DESTINATION
      if [[ "$WP_IDENTITY" == "$identity" ]] && backup_btrfs_whole_parent_pair_valid "$name" "$key" "$identity" "$source_path" "$prev_source" "$prev_dest"; then use_parent=yes; fi
    fi
    backup_btrfs_whole_member_state_write_file "$prepare/members/$key.json" "$name" "$key" "$kind" "$identity" "$rel" "$snap" "$prev_source" "$prev_dest" "$staged" "$final_member" pending "$use_parent" || return 1
  done < "$inventory"

  # Parent identities that disappeared from the live inventory are transaction-owned removals.
  shopt -s nullglob
  for file in "$(backup_btrfs_whole_parents_dir "$name")"/*.json; do
    pkey=$(basename -- "$file" .json)
    backup_btrfs_whole_member_key_valid "$pkey" || { shopt -u nullglob; return 1; }
    [[ -n "${current[$pkey]+x}" ]] && continue
    backup_btrfs_whole_parent_load "$name" "$pkey" || { shopt -u nullglob; return 1; }
    [[ "$WP_SOURCE" == "$source_path" ]] || { shopt -u nullglob; return 1; }
    backup_btrfs_whole_member_state_write_file "$prepare/members/$pkey.json" "$name" "$pkey" "$WP_KIND" "$WP_IDENTITY" "$WP_REL" '' "$WP_SOURCE_SNAPSHOT" "$WP_DESTINATION" '' '' removed no || { shopt -u nullglob; return 1; }
  done
  shopt -u nullglob

  # tx.json is written last inside the private prepare tree. The whole state becomes
  # authoritative only when the complete tree is atomically renamed to transaction/.
  backup_btrfs_whole_tx_write_file "$prepare/tx.json" "$name" snapshots-ready "$source_path" "$stamp" "$epoch" "$stage" "$final" || return 1
  [[ -f "$prepare/tx.json" && ! -L "$prepare/tx.json" && -f "$prepare/inventory.tsv" && ! -L "$prepare/inventory.tsv" ]] || return 1
  mv -- "$prepare" "$txdir" || return 1
  published=yes
)

backup_btrfs_whole_store_one(){
  local epoch=$1 artifact=$2 name stamp source_path
  name=$(basename -- "$artifact"); backup_source_name_valid "$name" || return 1
  stamp=$(basename -- "$(dirname -- "$artifact")"); [[ "$stamp" =~ ^[0-9]{8}-[0-9]{6}$ ]] || return 1
  source_path=$(backup_btrfs_source_path_for_name "$name") || return 1
  [[ "$(backup_source_mode "$source_path")" == whole-filesystem ]] || return 1
  backup_whole_snapshot_artifact_validate "$artifact" no || return 1
  backup_btrfs_source_metadata_ensure "$name" "$source_path" whole-filesystem || return 1
  backup_btrfs_whole_prepare_transaction "$name" "$source_path" "$artifact" "$stamp" "$epoch" || return 1
  backup_btrfs_whole_recover_one "$name"
}

backup_btrfs_store_one(){
  local epoch=$1 snap=$2 name stamp source_path final_dir final stage_dir staged parent_file previous_source='' previous_dest=''
  name=$(basename -- "$snap"); backup_source_name_valid "$name" || return 1
  stamp=$(basename -- "$(dirname -- "$snap")"); [[ "$stamp" =~ ^[0-9]{8}-[0-9]{6}$ ]] || return 1
  source_path=$(backup_btrfs_source_path_for_name "$name") || return 1
  backup_btrfs_source_metadata_ensure "$name" "$source_path" single-subvolume || return 1
  final_dir="$BTRFS_BACKUP_ROOT/$name"; final="$final_dir/$stamp"
  stage_dir="$BTRFS_BACKUP_ROOT/.storage-policy/incoming/${name}-${stamp}"
  staged="$stage_dir/$name"
  parent_file=$(backup_btrfs_parent_file "$name")
  if [[ -r "$parent_file" && ! -L "$parent_file" ]]; then
    backup_btrfs_json_load "$parent_file" 'previous_source?=source_snapshot' 'previous_dest?=destination_snapshot'
  fi
  [[ ! -e "$final" && ! -L "$final" && ! -e "$stage_dir" && ! -L "$stage_dir" ]] || { sp_die "Btrfs backup destination/staging collision for $name"; return 1; }
  backup_btrfs_history_dir_ensure "$final_dir" || return 1
  [[ -d "$final_dir" && ! -L "$final_dir" ]] || return 1
  backup_btrfs_tx_write "$name" sending "$source_path" "$snap" "$previous_source" "$previous_dest" "$stage_dir" "$staged" "$final" "$epoch" || return 1
  backup_btrfs_tx_load "$name" || return 1
  backup_btrfs_tx_paths_valid "$name" || return 1
  backup_btrfs_recover_sending_loaded
}

backup_backend_supports_whole_filesystem(){ return 0; }
backup_backend_preflight(){ backup_backend_check_target; }
# Run-wide housekeeping. Anything here that concerns one source only (pending
# deletions, state of sources no longer configured) is reported as a warning and
# never blocks the backup of the other sources; per-source recovery runs in
# backup_backend_prepare_source.
backup_btrfs_warn(){ printf 'storage.policy: warning: %s\n' "$*" >&2; logger -t storage.policy -p user.warning -- "warning: $*" 2>/dev/null || true; }
backup_btrfs_report_orphan_transactions(){
  local file name configured
  shopt -s nullglob
  for file in "$(backup_btrfs_tx_dir)"/*.json "$(backup_btrfs_whole_state_root)"/*/transaction/tx.json; do
    if [[ "$file" == */transaction/tx.json ]]; then name=$(basename -- "$(dirname -- "$(dirname -- "$file")")"); else name=$(basename -- "$file" .json); fi
    configured=$(backup_btrfs_source_path_for_name "$name" 2>/dev/null || true)
    [[ -n "$configured" ]] || backup_btrfs_warn "orphan Btrfs transaction for unconfigured source $name is left for manual review: $file"
  done
  shopt -u nullglob
}
backup_backend_before_run(){
  backup_btrfs_state_dirs_ensure || return 1
  backup_btrfs_whole_recover_delete_plans || backup_btrfs_warn 'an interrupted retention deletion could not be completed; Prune now retries it'
  backup_btrfs_report_orphan_transactions
  backup_btrfs_reconcile_unconfigured_whole_parents || backup_btrfs_warn 'state of a removed whole-pool source could not be retired; left for manual review'
  backup_btrfs_reconcile_unconfigured_parents || backup_btrfs_warn 'state of a removed source could not be retired; left for manual review'
  return 0
}
# Recovery of one configured source: configuration transitions and interrupted
# transactions (which may resend a whole generation). Runs before the snapshot
# phase; a failure fails this source only.
backup_backend_prepare_source(){
  local name=${1:?source name required}
  backup_btrfs_state_dirs_ensure \
    && backup_btrfs_reconcile_configured_state "$name" \
    && backup_btrfs_recover_all "$name" \
    && backup_btrfs_whole_recover_all "$name"
}
backup_backend_store(){
  local epoch=${1:?epoch required} snap; shift
  for snap in "$@"; do
    if [[ -f "$snap/inventory.tsv" && ! -L "$snap/inventory.tsv" ]]; then
      backup_btrfs_whole_store_one "$epoch" "$snap" || return 1
    else
      backup_btrfs_store_one "$epoch" "$snap" || return 1
    fi
  done
}
backup_btrfs_retention_delete_stamps(){
  local daily=${KEEP_DAILY:-7} weekly=${KEEP_WEEKLY:-8} monthly=${KEEP_MONTHLY:-12} yearly=${KEEP_YEARLY:-3} protected_stamps=${1:-}
  shift || true
  [[ "$daily" =~ ^[0-9]+$ && "$weekly" =~ ^[0-9]+$ && "$monthly" =~ ^[0-9]+$ && "$yearly" =~ ^[0-9]+$ ]] || return 1
  "$PHP_BIN" -r '
    $daily=(int)$argv[1]; $weekly=(int)$argv[2]; $monthly=(int)$argv[3]; $yearly=(int)$argv[4]; $protected=$argv[5];
    $stamps=array_slice($argv,6);
    if(!$stamps) exit(0);
    rsort($stamps,SORT_STRING);
    $keep=[];
    $keep[$stamps[0]]=true; // newest is always protected
    if($protected!=="") foreach(explode(",",$protected) as $stamp){ if($stamp!=="") $keep[$stamp]=true; }
    $groups=["day"=>[],"week"=>[],"month"=>[],"year"=>[]];
    foreach($stamps as $stamp){
      $dt=DateTimeImmutable::createFromFormat("!Ymd-His",$stamp);
      if(!$dt || $dt->format("Ymd-His")!==$stamp) exit(2);
      $keys=["day"=>$dt->format("Ymd"),"week"=>$dt->format("o-W"),"month"=>$dt->format("Ym"),"year"=>$dt->format("Y")];
      foreach($keys as $kind=>$key){ if(!isset($groups[$kind][$key])) $groups[$kind][$key]=$stamp; }
    }
    foreach([["day",$daily],["week",$weekly],["month",$monthly],["year",$yearly]] as [$kind,$count]){
      if($count<=0) continue;
      $keys=array_keys($groups[$kind]); rsort($keys,SORT_STRING);
      foreach(array_slice($keys,0,$count) as $key) $keep[$groups[$kind][$key]]=true;
    }
    foreach($stamps as $stamp) if(!isset($keep[$stamp])) echo $stamp,"\n";
  ' -- "$daily" "$weekly" "$monthly" "$yearly" "$protected_stamps" "$@"
}

backup_btrfs_whole_generation_members(){
  local generation manifest
  generation=$1
  manifest="$generation/manifest.json"
  [[ -f "$manifest" && ! -L "$manifest" ]] || return 1
  "$PHP_BIN" -r '
    function uuid_ok($v){ return is_string($v) && preg_match("/^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/D",$v); }
    function rel_ok($v){
      if(!is_string($v)||$v===""||$v[0]==="/"||preg_match("/[\\x00-\\x1f\\x7f]/",$v)) return false;
      foreach(explode("/",$v) as $p) if($p===""||$p==="."||$p==="..") return false;
      return true;
    }
    $m=@json_decode(@file_get_contents($argv[1]),true);
    if(!is_array($m)||($m["schema"]??null)!==1||($m["source_mode"]??null)!=="whole-filesystem"||!isset($m["members"])||!is_array($m["members"])) exit(1);
    $nested=[]; $root=null; $keys=[]; $received=[]; $rels=[];
    foreach($m["members"] as $x){
      if(!is_array($x)||array_keys($x)!==["key","kind","identity_uuid","source_uuid","relative_path","received_path"]) exit(1);
      foreach($x as $v) if(!is_string($v)) exit(1);
      $key=$x["key"]; $kind=$x["kind"]; $identity=$x["identity_uuid"]; $sourceUuid=$x["source_uuid"]; $rel=$x["relative_path"]; $rp=$x["received_path"];
      if(!uuid_ok($identity)||!uuid_ok($sourceUuid)) exit(1);
      if($kind==="root"){
        if($key!=="root"||$rel!==""||$rp!=="root"||$root!==null) exit(1);
        $root=$x; $relKey="";
      }elseif($kind==="nested"){
        if($key!=="sv-".$identity||!rel_ok($rel)||$rp!=="members/".$key) exit(1);
        $nested[]=$x; $relKey=$rel;
      }else exit(1);
      if(isset($keys[$key])||isset($received[$rp])||isset($rels[$relKey])) exit(1);
      $keys[$key]=1; $received[$rp]=1; $rels[$relKey]=1;
    }
    if($root===null) exit(1);
    usort($nested,static function($a,$b){
      $da=substr_count($a["relative_path"],"/"); $db=substr_count($b["relative_path"],"/");
      if($da!==$db) return $db<=>$da;
      return strcmp($b["relative_path"],$a["relative_path"]);
    });
    foreach($nested as $x) echo $x["received_path"],"\t",$x["source_uuid"],"\n";
    echo $root["received_path"],"\t",$root["source_uuid"],"\n";
  ' -- "$manifest"
}

backup_btrfs_whole_generation_validate(){
  local name=$1 generation=$2 stamp manifest source_path rows rel source_uuid extra path received_uuid
  stamp=$(basename -- "$generation")
  [[ "$stamp" =~ ^[0-9]{8}-[0-9]{6}$ ]] || return 1
  backup_btrfs_whole_paths_valid "$name" "$stamp" "$BTRFS_BACKUP_ROOT/.storage-policy/incoming/${name}-${stamp}" "$generation" || return 1
  manifest="$generation/manifest.json"
  [[ -f "$manifest" && ! -L "$manifest" ]] || return 1
  source_path=$(backup_btrfs_json_get "$manifest" source_path 2>/dev/null || true)
  [[ -n "$source_path" ]] || return 1
  "$PHP_BIN" "$SP_PLUGIN_DIR/backup/btrfs-structure.php" manifest-validate "$manifest" "$generation" "$name" "$source_path" "$stamp" >/dev/null || return 1
  rows=$(mktemp "${RUNTIME_DIR:?RUNTIME_DIR not configured}/whole-retention-members.XXXXXX") || return 1
  if ! backup_btrfs_whole_generation_members "$generation" > "$rows"; then rm -f -- "$rows"; return 1; fi
  while IFS=$'\t' read -r rel source_uuid extra; do
    [[ -z "${extra:-}" && -n "$rel" && -n "$source_uuid" ]] || { rm -f -- "$rows"; return 1; }
    case "$rel" in root|members/sv-*) ;; *) rm -f -- "$rows"; return 1;; esac
    source_uuid=$(backup_uuid_normalize "$source_uuid") || { rm -f -- "$rows"; return 1; }
    path="$generation/$rel"
    [[ -d "$path" && ! -L "$path" ]] || { rm -f -- "$rows"; return 1; }
    "$BTRFS_BIN" subvolume show "$path" >/dev/null 2>&1 || { rm -f -- "$rows"; return 1; }
    received_uuid=$(backup_btrfs_subvolume_field "$path" 'Received UUID') || { rm -f -- "$rows"; return 1; }
    received_uuid=$(backup_uuid_normalize "$received_uuid") || { rm -f -- "$rows"; return 1; }
    [[ "$received_uuid" == "$source_uuid" ]] || { rm -f -- "$rows"; return 1; }
  done < "$rows"
  rm -f -- "$rows"
}

backup_btrfs_whole_delete_plan_write(){
  local name=$1 generation=$2 stamp plan tmp rows
  stamp=$(basename -- "$generation")
  [[ "$stamp" =~ ^[0-9]{8}-[0-9]{6}$ ]] || return 1
  backup_btrfs_whole_generation_validate "$name" "$generation" || return 1
  backup_btrfs_whole_source_dirs_ensure "$name" || return 1
  sp_private_dir "$(backup_btrfs_whole_deletions_dir "$name")" || return 1
  plan=$(backup_btrfs_whole_delete_plan_file "$name" "$stamp")
  [[ ! -e "$plan" && ! -L "$plan" ]] || return 1
  rows=$(mktemp "${RUNTIME_DIR:?RUNTIME_DIR not configured}/whole-delete-plan-rows.XXXXXX") || return 1
  backup_btrfs_whole_generation_members "$generation" > "$rows" || { rm -f -- "$rows"; return 1; }
  tmp="$plan.tmp.$$"
  {
    printf 'schema\t1\n'
    printf 'source_name\t%s\n' "$name"
    printf 'backup_root\t%s\n' "$BTRFS_BACKUP_ROOT"
    printf 'generation\t%s\n' "$generation"
    printf 'stamp\t%s\n' "$stamp"
    printf '%s\n' '--'
    cat -- "$rows"
  } > "$tmp" || { rm -f -- "$tmp" "$rows"; return 1; }
  rm -f -- "$rows"
  chown 0:0 -- "$tmp" 2>/dev/null || { rm -f -- "$tmp"; return 1; }
  chmod 0600 -- "$tmp" || { rm -f -- "$tmp"; return 1; }
  mv -- "$tmp" "$plan"
}

backup_btrfs_whole_delete_plan_load(){
  local name=$1 stamp=$2 file=$3 k v
  [[ -f "$file" && ! -L "$file" ]] || return 1
  [[ "$stamp" =~ ^[0-9]{8}-[0-9]{6}$ ]] || return 1
  exec 9< "$file" || return 1
  IFS=$'\t' read -r k v <&9 || { exec 9<&-; return 1; }; [[ "$k" == schema && "$v" == 1 ]] || { exec 9<&-; return 1; }
  IFS=$'\t' read -r k v <&9 || { exec 9<&-; return 1; }; [[ "$k" == source_name && "$v" == "$name" ]] || { exec 9<&-; return 1; }
  IFS=$'\t' read -r k v <&9 || { exec 9<&-; return 1; }; [[ "$k" == backup_root && "$v" == "$BTRFS_BACKUP_ROOT" ]] || { exec 9<&-; return 1; }
  IFS=$'\t' read -r k v <&9 || { exec 9<&-; return 1; }; [[ "$k" == generation ]] || { exec 9<&-; return 1; }; WDEL_GENERATION=$v
  IFS=$'\t' read -r k v <&9 || { exec 9<&-; return 1; }; [[ "$k" == stamp && "$v" == "$stamp" ]] || { exec 9<&-; return 1; }
  IFS= read -r k <&9 || { exec 9<&-; return 1; }; [[ "$k" == -- ]] || { exec 9<&-; return 1; }
  WDEL_ROWS_FD=9
}

backup_btrfs_whole_delete_plan_rows_to_file(){
  local name=$1 stamp=$2 plan=$3 out=$4
  backup_btrfs_whole_delete_plan_load "$name" "$stamp" "$plan" || return 1
  cat <&9 > "$out" || { exec 9<&-; return 1; }
  exec 9<&-
  [[ -s "$out" ]] || return 1
}

backup_btrfs_whole_partial_generation_validate_for_delete(){
  local name=$1 generation=$2 plan=$3 stamp rows current rel source_uuid extra path received_uuid entry base list
  local -A expected=()
  stamp=$(basename -- "$generation")
  backup_btrfs_whole_paths_valid "$name" "$stamp" "$BTRFS_BACKUP_ROOT/.storage-policy/incoming/${name}-${stamp}" "$generation" || return 1
  [[ -d "$generation" && ! -L "$generation" ]] || return 1
  rows=$(mktemp "${RUNTIME_DIR:?}/whole-delete-rows.XXXXXX") || return 1
  backup_btrfs_whole_delete_plan_rows_to_file "$name" "$stamp" "$plan" "$rows" || { rm -f -- "$rows"; return 1; }
  [[ "$WDEL_GENERATION" == "$generation" ]] || { rm -f -- "$rows"; return 1; }

  # If the manifest still exists, it must still describe exactly the durable plan.
  if [[ -e "$generation/manifest.json" || -L "$generation/manifest.json" ]]; then
    [[ -f "$generation/manifest.json" && ! -L "$generation/manifest.json" ]] || { rm -f -- "$rows"; return 1; }
    current=$(mktemp "${RUNTIME_DIR:?}/whole-delete-current.XXXXXX") || { rm -f -- "$rows"; return 1; }
    backup_btrfs_whole_generation_members "$generation" > "$current" || { rm -f -- "$rows" "$current"; return 1; }
    cmp -s -- "$rows" "$current" || { rm -f -- "$rows" "$current"; return 1; }
    rm -f -- "$current"
  fi

  while IFS=$'\t' read -r rel source_uuid extra; do
    [[ -z "${extra:-}" && -n "$rel" && -n "$source_uuid" ]] || { rm -f -- "$rows"; return 1; }
    case "$rel" in root|members/sv-*) ;; *) rm -f -- "$rows"; return 1;; esac
    backup_btrfs_whole_uuid_valid "$source_uuid" || { rm -f -- "$rows"; return 1; }
    expected["$rel"]=$source_uuid
  done < "$rows"

  list=$(mktemp "${RUNTIME_DIR:?}/whole-delete-top.XXXXXX") || { rm -f -- "$rows"; return 1; }
  find "$generation" -mindepth 1 -maxdepth 1 -print0 > "$list" 2>/dev/null || { rm -f -- "$rows" "$list"; return 1; }
  while IFS= read -r -d '' entry; do
    base=$(basename -- "$entry")
    case "$base" in
      manifest.json) [[ -f "$entry" && ! -L "$entry" ]] || { rm -f -- "$rows" "$list"; return 1; } ;;
      members) [[ -d "$entry" && ! -L "$entry" ]] || { rm -f -- "$rows" "$list"; return 1; } ;;
      root)
        [[ -n "${expected[root]+x}" && -d "$entry" && ! -L "$entry" ]] || { rm -f -- "$rows" "$list"; return 1; }
        "$BTRFS_BIN" subvolume show "$entry" >/dev/null 2>&1 || { rm -f -- "$rows" "$list"; return 1; }
        received_uuid=$(backup_btrfs_subvolume_field "$entry" 'Received UUID') || { rm -f -- "$rows" "$list"; return 1; }
        [[ "$(backup_uuid_normalize "$received_uuid")" == "${expected[root]}" ]] || { rm -f -- "$rows" "$list"; return 1; }
        ;;
      *) rm -f -- "$rows" "$list"; return 1;;
    esac
  done < "$list"
  rm -f -- "$list"

  if [[ -e "$generation/members" || -L "$generation/members" ]]; then
    [[ -d "$generation/members" && ! -L "$generation/members" ]] || { rm -f -- "$rows"; return 1; }
    list=$(mktemp "${RUNTIME_DIR:?}/whole-delete-members.XXXXXX") || { rm -f -- "$rows"; return 1; }
    find "$generation/members" -mindepth 1 -maxdepth 1 -print0 > "$list" 2>/dev/null || { rm -f -- "$rows" "$list"; return 1; }
    while IFS= read -r -d '' entry; do
      base=$(basename -- "$entry"); rel="members/$base"
      [[ -n "${expected[$rel]+x}" && -d "$entry" && ! -L "$entry" ]] || { rm -f -- "$rows" "$list"; return 1; }
      "$BTRFS_BIN" subvolume show "$entry" >/dev/null 2>&1 || { rm -f -- "$rows" "$list"; return 1; }
      received_uuid=$(backup_btrfs_subvolume_field "$entry" 'Received UUID') || { rm -f -- "$rows" "$list"; return 1; }
      [[ "$(backup_uuid_normalize "$received_uuid")" == "${expected[$rel]}" ]] || { rm -f -- "$rows" "$list"; return 1; }
    done < "$list"
    rm -f -- "$list"
  fi
  rm -f -- "$rows"
}

backup_btrfs_whole_generation_delete(){
  local name=$1 generation=$2 stamp plan rows rel source_uuid extra path received_uuid
  stamp=$(basename -- "$generation")
  [[ "$stamp" =~ ^[0-9]{8}-[0-9]{6}$ ]] || return 1
  plan=$(backup_btrfs_whole_delete_plan_file "$name" "$stamp")

  if [[ ! -e "$plan" && ! -L "$plan" ]]; then
    backup_btrfs_whole_delete_plan_write "$name" "$generation" || { sp_die "whole Btrfs generation failed validation before deletion: $generation"; return 1; }
  fi
  [[ -f "$plan" && ! -L "$plan" ]] || return 1

  # Validate the durable plan against the currently configured backup root before
  # treating a missing generation as an already-completed delete. Otherwise a
  # backup-root change could make the old generation appear "missing" and cause
  # us to discard the only recovery plan for it.
  backup_btrfs_whole_delete_plan_load "$name" "$stamp" "$plan" || return 1
  [[ "$WDEL_GENERATION" == "$generation" ]] || { exec 9<&-; return 1; }
  exec 9<&-

  if [[ ! -e "$generation" && ! -L "$generation" ]]; then
    # Crash after final generation removal but before plan cleanup.
    rm -f -- "$plan" || return 1
    return 0
  fi
  backup_btrfs_whole_partial_generation_validate_for_delete "$name" "$generation" "$plan" || { sp_die "whole Btrfs partial generation failed deletion-plan validation: $generation"; return 1; }

  rows=$(mktemp "${RUNTIME_DIR:?RUNTIME_DIR not configured}/whole-retention-delete.XXXXXX") || return 1
  backup_btrfs_whole_delete_plan_rows_to_file "$name" "$stamp" "$plan" "$rows" || { rm -f -- "$rows"; return 1; }
  while IFS=$'\t' read -r rel source_uuid extra; do
    [[ -z "${extra:-}" && -n "$rel" ]] || { rm -f -- "$rows"; return 1; }
    path="$generation/$rel"
    if [[ -e "$path" || -L "$path" ]]; then
      [[ -d "$path" && ! -L "$path" ]] || { rm -f -- "$rows"; return 1; }
      "$BTRFS_BIN" subvolume show "$path" >/dev/null 2>&1 || { rm -f -- "$rows"; return 1; }
      received_uuid=$(backup_btrfs_subvolume_field "$path" 'Received UUID') || { rm -f -- "$rows"; return 1; }
      [[ "$(backup_uuid_normalize "$received_uuid")" == "$source_uuid" ]] || { rm -f -- "$rows"; return 1; }
      "$BTRFS_BIN" subvolume delete "$path" >/dev/null 2>&1 || { rm -f -- "$rows"; sp_die "failed to delete expired whole Btrfs member: $path"; return 1; }
    fi
  done < "$rows"
  rm -f -- "$rows"

  if [[ -e "$generation/members" || -L "$generation/members" ]]; then
    [[ -d "$generation/members" && ! -L "$generation/members" ]] || return 1
    rmdir -- "$generation/members" || return 1
  fi
  if [[ -e "$generation/manifest.json" || -L "$generation/manifest.json" ]]; then
    [[ -f "$generation/manifest.json" && ! -L "$generation/manifest.json" ]] || return 1
    rm -f -- "$generation/manifest.json" || return 1
  fi
  rmdir -- "$generation" || return 1
  rm -f -- "$plan" || return 1
  rmdir -- "$(backup_btrfs_whole_deletions_dir "$name")" 2>/dev/null || true
}

backup_btrfs_whole_recover_delete_plans(){
  local root source_dir name ddir file base stamp generation
  root=$(backup_btrfs_whole_state_root)
  [[ -e "$root" ]] || return 0
  [[ -d "$root" && ! -L "$root" ]] || return 1
  shopt -s nullglob
  for source_dir in "$root"/*; do
    [[ -d "$source_dir" && ! -L "$source_dir" ]] || { shopt -u nullglob; return 1; }
    name=$(basename -- "$source_dir"); backup_source_name_valid "$name" || { shopt -u nullglob; return 1; }
    ddir=$(backup_btrfs_whole_deletions_dir "$name")
    [[ -e "$ddir" ]] || continue
    [[ -d "$ddir" && ! -L "$ddir" ]] || { shopt -u nullglob; return 1; }
    for file in "$ddir"/*; do
      [[ -f "$file" && ! -L "$file" ]] || { shopt -u nullglob; return 1; }
      base=$(basename -- "$file")
      if [[ "$base" =~ ^([0-9]{8}-[0-9]{6})\.tsv\.tmp\.[0-9]+$ ]]; then
        rm -f -- "$file" || { shopt -u nullglob; return 1; }
        continue
      fi
      [[ "$base" =~ ^([0-9]{8}-[0-9]{6})\.tsv$ ]] || { shopt -u nullglob; return 1; }
      stamp=${BASH_REMATCH[1]}
      generation="$BTRFS_BACKUP_ROOT/$name/$stamp"
      backup_btrfs_whole_generation_delete "$name" "$generation" || { shopt -u nullglob; return 1; }
    done
    rmdir -- "$ddir" 2>/dev/null || true
  done
  shopt -u nullglob
}

backup_btrfs_whole_protected_stamps(){
  local name=$1 dir file key generation stamp
  local -A seen=()
  dir=$(backup_btrfs_whole_parents_dir "$name")
  [[ ! -e "$dir" || ( -d "$dir" && ! -L "$dir" ) ]] || return 1
  if [[ -d "$dir" ]]; then
    shopt -s nullglob
    for file in "$dir"/*.json; do
      [[ -f "$file" && ! -L "$file" ]] || { shopt -u nullglob; return 1; }
      key=$(basename -- "$file" .json)
      backup_btrfs_whole_parent_load "$name" "$key" || { shopt -u nullglob; return 1; }
      backup_btrfs_whole_parent_pair_valid "$name" "$key" "$WP_IDENTITY" "$WP_SOURCE" "$WP_SOURCE_SNAPSHOT" "$WP_DESTINATION" || { shopt -u nullglob; return 1; }
      if [[ "$key" == root ]]; then generation=$(dirname -- "$WP_DESTINATION"); else generation=$(dirname -- "$(dirname -- "$WP_DESTINATION")"); fi
      stamp=$(basename -- "$generation")
      [[ "$stamp" =~ ^[0-9]{8}-[0-9]{6}$ ]] || { shopt -u nullglob; return 1; }
      seen["$stamp"]=1
    done
    shopt -u nullglob
  fi
  if (( ${#seen[@]} > 0 )); then
    printf '%s\n' "${!seen[@]}" | sort | paste -sd, -
  fi
}

# Optional arguments after the epoch limit retention to those source names (a
# partially failed run prunes only the sources that succeeded).
backup_backend_prune(){
  local now=${1:-$(date +%s)} sources name source_path history entry stamp parent_file parent_dest parent_stamp='' protected='' whole_protected deletions list_file gen_mode
  local -a delete_paths=() delete_modes=() stamps=()
  local -A only=()
  shift || true
  for name in "$@"; do only["$name"]=1; done
  backup_backend_check_target || return 1
  backup_btrfs_whole_recover_delete_plans || return 1
  sources=$(backup_each_source) || return 1

  # Validate every configured destination history first. If any unknown entry exists,
  # fail before deleting anything so manual investigation sees the original state.
  while IFS=$'\t' read -r name source_path; do
    [[ -n "$name" ]] || continue
    (( ${#only[@]} == 0 )) || [[ -n "${only[$name]+x}" ]] || continue
    backup_source_name_valid "$name" || return 1
    history="$BTRFS_BACKUP_ROOT/$name"
    [[ -e "$history" ]] || continue
    [[ -d "$history" && ! -L "$history" ]] && backup_btrfs_history_dir_safe "$history" || { sp_die "Btrfs retention source history is unsafe: $history"; return 1; }
    stamps=()
    list_file=$(mktemp "${RUNTIME_DIR:?RUNTIME_DIR not configured}/btrfs-retention.XXXXXX") || return 1
    if ! find "$history" -mindepth 1 -maxdepth 1 -print0 > "$list_file" 2>/dev/null; then
      rm -f -- "$list_file"
      sp_die "Btrfs retention could not fully traverse source history: $history"
      return 1
    fi
    while IFS= read -r -d '' entry; do
      stamp=$(basename -- "$entry")
      if [[ ! "$stamp" =~ ^[0-9]{8}-[0-9]{6}$ || ! -d "$entry" || -L "$entry" ]]; then
        rm -f -- "$list_file"
        sp_die "Btrfs retention found unknown content in $history: $entry"
        return 1
      fi
      if "$BTRFS_BIN" subvolume show "$entry" >/dev/null 2>&1; then
        backup_btrfs_destination_generation_path_valid "$entry" "$name" || { rm -f -- "$list_file"; sp_die "Btrfs retention found unsafe single-subvolume generation path: $entry"; return 1; }
        gen_mode=single-subvolume
      else
        backup_btrfs_whole_generation_validate "$name" "$entry" || { rm -f -- "$list_file"; sp_die "Btrfs retention found invalid whole-filesystem generation: $entry"; return 1; }
        gen_mode=whole-filesystem
      fi
      stamps+=("$stamp")
      # Preserve mode along with path until selection has been calculated.
      printf '%s\t%s\n' "$stamp" "$gen_mode" >> "$list_file.modes"
    done < "$list_file"
    rm -f -- "$list_file"
    (( ${#stamps[@]} > 0 )) || { rm -f -- "$list_file.modes"; continue; }

    protected=''
    parent_stamp=''
    parent_file=$(backup_btrfs_parent_file "$name")
    if [[ -e "$parent_file" || -L "$parent_file" ]]; then
      [[ -f "$parent_file" && ! -L "$parent_file" ]] || { rm -f -- "$list_file.modes"; sp_die "Btrfs retention parent state is unsafe for $name"; return 1; }
      parent_dest=$(backup_btrfs_json_get "$parent_file" destination_snapshot 2>/dev/null || true)
      [[ -n "$parent_dest" ]] || { rm -f -- "$list_file.modes"; sp_die "Btrfs retention parent state is invalid for $name"; return 1; }
      if [[ -e "$parent_dest" ]]; then
        backup_btrfs_destination_generation_path_valid "$parent_dest" "$name" || { rm -f -- "$list_file.modes"; sp_die "Btrfs retention parent destination is unsafe for $name"; return 1; }
        parent_stamp=$(basename -- "$parent_dest")
        protected=$parent_stamp
      fi
    fi
    whole_protected=$(backup_btrfs_whole_protected_stamps "$name") || { rm -f -- "$list_file.modes"; sp_die "Btrfs whole retention parent state is invalid for $name"; return 1; }
    if [[ -n "$whole_protected" ]]; then
      if [[ -n "$protected" ]]; then protected="$protected,$whole_protected"; else protected=$whole_protected; fi
    fi

    deletions=$(backup_btrfs_retention_delete_stamps "$protected" "${stamps[@]}") || { rm -f -- "$list_file.modes"; return 1; }
    while IFS= read -r stamp; do
      [[ -n "$stamp" ]] || continue
      gen_mode=$(awk -F '\t' -v s="$stamp" '$1==s{print $2; exit}' "$list_file.modes")
      [[ "$gen_mode" == single-subvolume || "$gen_mode" == whole-filesystem ]] || { rm -f -- "$list_file.modes"; return 1; }
      delete_paths+=("$history/$stamp")
      delete_modes+=("$gen_mode")
    done <<< "$deletions"
    rm -f -- "$list_file.modes"
  done <<< "$sources"

  local i
  for ((i=0;i<${#delete_paths[@]};i++)); do
    entry=${delete_paths[$i]}; gen_mode=${delete_modes[$i]}
    [[ -d "$entry" && ! -L "$entry" ]] || return 1
    if [[ "$gen_mode" == whole-filesystem ]]; then
      name=$(basename -- "$(dirname -- "$entry")")
      backup_btrfs_whole_generation_delete "$name" "$entry" || return 1
    else
      "$BTRFS_BIN" subvolume show "$entry" >/dev/null 2>&1 || return 1
      "$BTRFS_BIN" subvolume delete "$entry" >/dev/null 2>&1 || { sp_die "failed to delete expired Btrfs generation: $entry"; return 1; }
    fi
  done
  return 0
}

# Every source snapshot the backend state still references, NUL-separated and
# ended by "END", read in one php pass (the per-snapshot check below starts one
# php per state file, i.e. members x parents calls for a whole-pool cleanup).
# "\x01" means "treat every snapshot as persistent" (unsafe/incomplete state),
# matching the fail-closed answers of backup_backend_snapshot_persistent.
backup_backend_persistent_snapshots(){
  backup_btrfs_state_dirs_ensure || return 1
  "$PHP_BIN" -r '
    $all=function(){ echo "\x01\0END\0"; exit(0); };
    $get=function($file,$key){ $v=@json_decode(@file_get_contents($file),true); return (is_array($v)&&array_key_exists($key,$v)&&is_scalar($v[$key]))?(string)$v[$key]:""; };
    $files=function($dir){ $r=glob($dir."/*.json"); return $r===false?[]:$r; };
    $emit=function($v){ if($v!=="" && strpos($v,"\0")===false) echo $v,"\0"; };
    [$parentDir,$txDir,$root]=array_slice($argv,1,3);
    foreach($files($parentDir) as $f) if(is_readable($f)&&!is_link($f)) $emit($get($f,"source_snapshot"));
    foreach($files($txDir) as $f) if(is_readable($f)&&!is_link($f)) $emit($get($f,"current_snapshot"));
    if(is_dir($root)&&!is_link($root)){
      $dirs=glob($root."/*"); if($dirs===false) $all();
      foreach($dirs as $sd){
        if(!is_dir($sd)||is_link($sd)) $all();
        if(is_dir("$sd/parents")&&!is_link("$sd/parents")){
          foreach($files("$sd/parents") as $f){
            if(!is_file($f)||is_link($f)) $all();
            $v=$get($f,"source_snapshot"); if($v==="") $all();
            $emit($v);
          }
        }
        if(is_dir("$sd/transaction/members")&&!is_link("$sd/transaction/members")){
          foreach($files("$sd/transaction/members") as $f){
            if(!is_file($f)||is_link($f)) $all();
            $emit($get($f,"current_snapshot")); $emit($get($f,"previous_source_snapshot"));
          }
        }
      }
    }
    echo "END\0";
  ' -- "$(backup_btrfs_parent_dir)" "$(backup_btrfs_tx_dir)" "$(backup_btrfs_whole_state_root)"
}

backup_backend_snapshot_persistent(){
  local candidate=${1:-} file stored root source_dir member_file
  [[ -n "$candidate" ]] || return 1
  backup_btrfs_state_dirs_ensure || return 1
  shopt -s nullglob
  for file in "$(backup_btrfs_parent_dir)"/*.json; do
    stored=$(backup_btrfs_json_get "$file" source_snapshot 2>/dev/null || true)
    [[ -n "$stored" && "$stored" == "$candidate" ]] && { shopt -u nullglob; return 0; }
  done
  for file in "$(backup_btrfs_tx_dir)"/*.json; do
    stored=$(backup_btrfs_json_get "$file" current_snapshot 2>/dev/null || true)
    [[ -n "$stored" && "$stored" == "$candidate" ]] && { shopt -u nullglob; return 0; }
  done

  root=$(backup_btrfs_whole_state_root)
  if [[ -d "$root" && ! -L "$root" ]]; then
    for source_dir in "$root"/*; do
      [[ -d "$source_dir" && ! -L "$source_dir" ]] || { shopt -u nullglob; return 0; }
      if [[ -d "$source_dir/parents" && ! -L "$source_dir/parents" ]]; then
        for file in "$source_dir/parents"/*.json; do
          [[ -f "$file" && ! -L "$file" ]] || { shopt -u nullglob; return 0; }
          stored=$(backup_btrfs_json_get "$file" source_snapshot 2>/dev/null || true)
          [[ -n "$stored" ]] || { shopt -u nullglob; return 0; }
          [[ "$stored" == "$candidate" ]] && { shopt -u nullglob; return 0; }
        done
      fi
      if [[ -d "$source_dir/transaction/members" && ! -L "$source_dir/transaction/members" ]]; then
        for member_file in "$source_dir/transaction/members"/*.json; do
          [[ -f "$member_file" && ! -L "$member_file" ]] || { shopt -u nullglob; return 0; }
          stored=$(backup_btrfs_json_get "$member_file" current_snapshot 2>/dev/null || true)
          [[ -z "$stored" || "$stored" != "$candidate" ]] || { shopt -u nullglob; return 0; }
          stored=$(backup_btrfs_json_get "$member_file" previous_source_snapshot 2>/dev/null || true)
          [[ -z "$stored" || "$stored" != "$candidate" ]] || { shopt -u nullglob; return 0; }
        done
      fi
    done
  fi
  shopt -u nullglob
  return 1
}

# ---------------------------------------------------------------------------
# Listing, manual deletion and restore of stored generations.
# ---------------------------------------------------------------------------

# Cached copy of the last listing, shown by the settings page without touching
# the (possibly spun down) destination disk. Refreshed after every backup,
# prune, deletion and on request.
BACKUP_LIST_CACHE=${BACKUP_LIST_CACHE:-${STATE_DIR:-/boot/config/plugins/storage.policy/state}/backups.json}

# Generations of NAME protected from deletion: the destination parents of the
# incremental chain (whole-pool members and the single-subvolume parent).
# Prints comma-separated stamps; fails when the state cannot be read.
backup_btrfs_protected_stamps_for(){
  local name=$1 protected='' parent_file parent_dest whole
  parent_file=$(backup_btrfs_parent_file "$name")
  if [[ -f "$parent_file" && ! -L "$parent_file" ]]; then
    parent_dest=$(backup_btrfs_json_get "$parent_file" destination_snapshot 2>/dev/null || true)
    [[ -n "$parent_dest" ]] && protected=$(basename -- "$parent_dest")
  fi
  whole=$(backup_btrfs_whole_protected_stamps "$name") || return 1
  [[ -n "$whole" ]] && protected="${protected:+$protected,}$whole"
  printf '%s\n' "$protected"
}

backup_backend_list_json(){
  local root=${BTRFS_BACKUP_ROOT:?BTRFS_BACKUP_ROOT not configured} dir name protected out
  local -a args=()
  backup_backend_check_target >/dev/null || return 1
  shopt -s nullglob
  for dir in "$root"/*; do
    name=$(basename -- "$dir")
    [[ -d "$dir" && ! -L "$dir" ]] && backup_source_name_valid "$name" || continue
    if protected=$(backup_btrfs_protected_stamps_for "$name" 2>/dev/null); then args+=("$name=$protected"); else args+=("$name=?"); fi
  done
  shopt -u nullglob
  local tz; tz=$(date +%z); tz=$(( (10#${tz:1:2}*3600 + 10#${tz:3:2}*60) * (${tz:0:1}1) ))
  TZOFF="$tz" ROOT="$root" CONFIGURED="${BACKUP_SOURCES:-}" DISK="$(unraid_array_data_disk_for_path "$root" 2>/dev/null || true)" "$PHP_BIN" -r '
    $root=getenv("ROOT"); $configured=[];
    foreach(explode(";",(string)getenv("CONFIGURED")) as $e){ $p=explode("|",$e,2); if(count($p)===2) $configured[trim($p[0])]=trim($p[1]); }
    $out=["root"=>$root,"disk"=>getenv("DISK"),"listed_at"=>time(),"sources"=>[]];
    foreach(array_slice($argv,1) as $arg){
      [$name,$prot]=explode("=",$arg,2);
      $gens=[]; $dirs=glob("$root/$name/*",GLOB_ONLYDIR)?:[];
      rsort($dirs,SORT_STRING);
      foreach($dirs as $i=>$g){
        $stamp=basename($g);
        if(!preg_match("/^(\d{4})(\d{2})(\d{2})-(\d{2})(\d{2})(\d{2})$/",$stamp,$m)) continue;
        // Stamps are local time; prefer the exact epoch from the manifest.
        $man=@json_decode((string)@file_get_contents("$g/manifest.json"),true);
        $off=(int)getenv("TZOFF");
        $t=is_array($man)&&isset($man["epoch"])&&is_numeric($man["epoch"]) ? (int)$man["epoch"] : gmmktime((int)$m[4],(int)$m[5],(int)$m[6],(int)$m[2],(int)$m[3],(int)$m[1])-$off;
        $gen=["stamp"=>$stamp,"time"=>$t,"newest"=>$i===0];
        if(is_array($man)&&isset($man["members"])&&is_array($man["members"])){
          $gen["mode"]="whole pool";
          $gen["source_path"]=(string)($man["source_path"]??"");
          $gen["members"]=array_values(array_map(fn($x)=>["path"=>$x["relative_path"]===""?"/":$x["relative_path"],"key"=>$x["key"]],$man["members"]));
        } else {
          $gen["mode"]="subvolume";
          $gen["members"]=[["path"=>"/","key"=>"root"]];
        }
        $gen["protected"]=$prot==="?" ? true : in_array($stamp,explode(",",$prot),true);
        $gens[]=$gen;
      }
      $out["sources"][]=["name"=>$name,"configured"=>isset($configured[$name]),"path"=>$configured[$name]??($gens[0]["source_path"]??""),"protection_known"=>$prot!=="?","generations"=>$gens];
    }
    echo json_encode($out,JSON_UNESCAPED_SLASHES),"\n";
  ' -- "${args[@]}"
}

backup_backend_list_cache(){
  local tmp
  tmp="${BACKUP_LIST_CACHE}.tmp.$$"
  backup_backend_list_json > "$tmp" 2>/dev/null || { rm -f -- "$tmp"; return 1; }
  mv -f -- "$tmp" "$BACKUP_LIST_CACHE"
}

backup_backend_delete_generation(){
  local name=${1:-} stamp=${2:-} gen protected
  backup_source_name_valid "$name" || { sp_die "invalid source name: $name"; return 2; }
  [[ "$stamp" =~ ^[0-9]{8}-[0-9]{6}$ ]] || { sp_die "invalid backup name: $stamp"; return 2; }
  backup_backend_check_target || return 1
  gen="$BTRFS_BACKUP_ROOT/$name/$stamp"
  [[ -d "$gen" && ! -L "$gen" ]] || { sp_die "backup $name/$stamp does not exist"; return 1; }
  protected=$(backup_btrfs_protected_stamps_for "$name") || { sp_die "cannot tell which backups of $name the next incremental backup needs; nothing deleted"; return 1; }
  if [[ ",$protected," == *",$stamp,"* ]]; then
    sp_die "backup $name/$stamp is the base of the next incremental backup of $name and cannot be deleted (it is replaced as the base after the next successful backup)"
    return 1
  fi
  if "$BTRFS_BIN" subvolume show "$gen" >/dev/null 2>&1; then
    backup_btrfs_destination_generation_path_valid "$gen" "$name" || { sp_die "unsafe backup path: $gen"; return 1; }
    "$BTRFS_BIN" subvolume delete "$gen" >/dev/null || { sp_die "failed to delete $gen"; return 1; }
  else
    backup_btrfs_whole_generation_validate "$name" "$gen" || { sp_die "backup $name/$stamp failed validation; nothing deleted"; return 1; }
    backup_btrfs_whole_generation_delete "$name" "$gen" || return 1
  fi
  printf 'storage.policy: deleted backup %s/%s\n' "$name" "$stamp"
  backup_backend_list_cache || true
}

# Members of a generation as "received<TAB>relative" lines, root first, then
# nested members by increasing depth (parents before children).
backup_btrfs_generation_layout(){
  local gen=$1
  if "$BTRFS_BIN" subvolume show "$gen" >/dev/null 2>&1; then printf '.\t\n'; return 0; fi
  [[ -f "$gen/manifest.json" ]] || return 1
  "$PHP_BIN" -r '
    $m=json_decode((string)file_get_contents($argv[1]),true);
    if(!is_array($m)||!is_array($m["members"]??null)) exit(1);
    $rows=$m["members"];
    usort($rows,fn($a,$b)=>[substr_count($a["relative_path"],"/")+($a["relative_path"]===""?-1:0),$a["relative_path"]]<=>[substr_count($b["relative_path"],"/")+($b["relative_path"]===""?-1:0),$b["relative_path"]]);
    foreach($rows as $r){
      if(!preg_match("#^(root|members/sv-[0-9a-f-]{36})$#",$r["received_path"])) exit(2);
      $rel=$r["relative_path"];
      if($rel!==""&&(str_starts_with($rel,"/")||preg_match("#(^|/)\.\.?(/|$)#",$rel)||preg_match("/[\x00-\x1f]/",$rel))) exit(2);
      echo $r["received_path"],"\t",$rel,"\n";
    }
  ' -- "$gen/manifest.json"
}

backup_btrfs_mount_identity(){ "$FINDMNT_BIN" -n -o UUID,FSTYPE --target "$1" 2>/dev/null | head -n1; }

# Places read-only subvolume SRC at DEST as a writable subvolume: a snapshot on
# the same filesystem, send/receive and a snapshot on another Btrfs filesystem.
backup_btrfs_restore_subvolume(){
  local src=$1 dest=$2 same=$3 tmp base
  if [[ "$same" == yes ]]; then
    "$BTRFS_BIN" subvolume snapshot "$src" "$dest" >/dev/null || return 1
    return 0
  fi
  tmp="$(dirname -- "$dest")/.storage-policy-receive.$$"
  mkdir -- "$tmp" || return 1
  base=$(basename -- "$src")
  if ! backup_btrfs_send_receive "$tmp" "$src"; then
    "$BTRFS_BIN" subvolume delete "$tmp/$base" >/dev/null 2>&1; rmdir -- "$tmp" 2>/dev/null; return 1
  fi
  "$BTRFS_BIN" subvolume snapshot "$tmp/$base" "$dest" >/dev/null || { "$BTRFS_BIN" subvolume delete "$tmp/$base" >/dev/null 2>&1; rmdir -- "$tmp" 2>/dev/null; return 1; }
  "$BTRFS_BIN" subvolume delete "$tmp/$base" >/dev/null 2>&1
  rmdir -- "$tmp" 2>/dev/null || true
}

# backup_backend_restore NAME STAMP TARGET [PATH]
# Restores generation NAME/STAMP into the new folder TARGET (/mnt/<disk or
# pool>/...). Nothing existing is overwritten: TARGET must not exist, the work
# happens in TARGET.storage-policy-partial and is renamed when complete. On a
# Btrfs target the subvolume layout is rebuilt; on any other filesystem the
# files are copied. With PATH only that file or folder of the backup is copied.
backup_backend_restore(){
  local name=${1:-} stamp=${2:-} target=${3:-} sub=${4:-} gen mnt partial fstype same=no layout received rel n=0 total src dest
  backup_source_name_valid "$name" || { sp_die "invalid source name: $name"; return 2; }
  [[ "$stamp" =~ ^[0-9]{8}-[0-9]{6}$ ]] || { sp_die "invalid backup name: $stamp"; return 2; }
  backup_backend_check_target || return 1
  gen="$BTRFS_BACKUP_ROOT/$name/$stamp"
  [[ -d "$gen" && ! -L "$gen" ]] || { sp_die "backup $name/$stamp does not exist"; return 1; }

  local mroot=${UNRAID_MNT_ROOT:-/mnt} top
  mroot=${mroot%/}
  target=${target%/}
  [[ "$target" == "$mroot"/*/* && "$target" != *$'\n'* && "/$target/" != *'/../'* && "/$target/" != *'/./'* && "$target" != *'//'* ]] || { sp_die "restore folder must be a new folder on a disk or pool, like /mnt/disk2/restore/nvm"; return 2; }
  top=${target#"$mroot"/}; top=${top%%/*}
  [[ "$top" =~ ^[A-Za-z0-9._-]+$ ]] || { sp_die "invalid disk or pool in $target"; return 2; }
  mnt="$mroot/$top"
  case "$top" in user|user0|disks|remotes|addons|rootshare) sp_die "restore into $mnt is not supported; pick a disk or pool directly"; return 2;; esac
  [[ "$("$FINDMNT_BIN" -n -o TARGET --target "$mnt" 2>/dev/null | head -n1)" == "$mnt" ]] || { sp_die "$mnt is not mounted"; return 1; }
  [[ "$(readlink -m -- "$target")/" != "$(readlink -m -- "$BTRFS_BACKUP_ROOT")/"* ]] || { sp_die "cannot restore into the backup folder itself"; return 2; }
  [[ ! -e "$target" && ! -L "$target" ]] || { sp_die "$target already exists; restore never overwrites, choose a new folder"; return 1; }
  partial="$target.storage-policy-partial"
  [[ ! -e "$partial" && ! -L "$partial" ]] || { sp_die "$partial is left over from an interrupted restore; delete it first"; return 1; }
  mkdir -p -- "$(dirname -- "$target")" || return 1
  unraid_path_has_no_symlink_components "$(dirname -- "$target")" "$mnt" 2>/dev/null || [[ "$(dirname -- "$target")" == "$mnt" ]] || { sp_die "the restore path contains a symlink"; return 1; }
  fstype=$("$FINDMNT_BIN" -n -o FSTYPE --target "$(dirname -- "$target")" | head -n1)
  [[ "$(backup_btrfs_mount_identity "$(dirname -- "$target")")" == "$(backup_btrfs_mount_identity "$BTRFS_BACKUP_ROOT")" ]] && same=yes
  layout=$(backup_btrfs_generation_layout "$gen") || { sp_die "cannot read the layout of $name/$stamp"; return 1; }
  total=$(grep -c . <<< "$layout")
  printf 'storage.policy: restore %s/%s (%s subvolume(s)) to %s on %s\n' "$name" "$stamp" "$total" "$target" "$fstype"

  if [[ -n "$sub" ]]; then
    sub=${sub#/}; sub=${sub%/}
    [[ -n "$sub" && "/$sub/" != *'/../'* && "/$sub/" != *'/./'* && "$sub" != *$'\n'* ]] || { sp_die "invalid path inside the backup: $sub"; return 2; }
    local best_rec='' best_rel='' r l
    while IFS=$'\t' read -r r l; do
      if [[ -z "$l" || "$sub" == "$l" || "$sub" == "$l/"* ]]; then
        if [[ -z "$best_rec" || ${#l} -gt ${#best_rel} ]]; then best_rec=$r; best_rel=$l; fi
      fi
    done <<< "$layout"
    if [[ "$best_rec" == . ]]; then src="$gen/$sub"; elif [[ -z "$best_rel" ]]; then src="$gen/$best_rec/$sub"; elif [[ "$sub" == "$best_rel" ]]; then src="$gen/$best_rec"; else src="$gen/$best_rec/${sub#"$best_rel"/}"; fi
    [[ -e "$src" || -L "$src" ]] || { sp_die "$sub is not in backup $name/$stamp"; return 1; }
    mkdir -- "$partial" || return 1
    printf 'storage.policy: copying %s\n' "$sub"
    # The new folder holds the restored item under its own name (file or folder).
    rsync -aHAX --numeric-ids -- "$src" "$partial/" || { sp_die "copy failed; the partial copy is in $partial"; return 1; }
  else
    while IFS=$'\t' read -r received rel; do
      n=$((n+1))
      if [[ "$received" == . ]]; then src=$gen; else src="$gen/$received"; fi
      if [[ -z "$rel" ]]; then dest=$partial; else dest="$partial/$rel"; fi
      printf 'storage.policy: [%s/%s] %s\n' "$n" "$total" "${rel:-/ (pool root)}"
      if [[ "$fstype" == btrfs ]]; then
        if [[ -n "$rel" ]]; then
          # The parent snapshot holds an empty placeholder where the nested
          # subvolume was; replace it with the subvolume.
          if [[ -d "$dest" && ! -L "$dest" ]]; then rmdir -- "$dest" || { sp_die "$dest is not an empty placeholder; restore stopped"; return 1; }; fi
          mkdir -p -- "$(dirname -- "$dest")" || return 1
        fi
        backup_btrfs_restore_subvolume "$src" "$dest" "$same" || { sp_die "restoring ${rel:-the pool root} failed; the partial restore is in $partial"; return 1; }
      else
        mkdir -p -- "$dest" || return 1
        rsync -aHAX --numeric-ids -- "$src/" "$dest/" || { sp_die "copy of ${rel:-the pool root} failed; the partial restore is in $partial"; return 1; }
      fi
    done <<< "$layout"
    while IFS=$'\t' read -r received rel; do
      [[ -z "$rel" || -d "$partial/$rel" ]] || { sp_die "restored layout is missing $rel; the partial restore is in $partial"; return 1; }
    done <<< "$layout"
  fi
  mv -T -- "$partial" "$target" || { sp_die "could not rename $partial to $target"; return 1; }
  printf 'storage.policy: restore finished: %s\n' "$target"
}
