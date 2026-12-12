#!/bin/bash
set -o pipefail

# Shared Btrfs source classification and whole-filesystem inventory helpers.
# The caller provides BTRFS_BIN, FINDMNT_BIN, PHP_BIN, RUNTIME_DIR,
# UNRAID_MNT_ROOT, SP_PLUGIN_DIR and SP_SNAPSHOT_NAMESPACE.

backup_uuid_normalize() {
  local uuid=${1:-}
  [[ "$uuid" =~ ^[0-9A-Fa-f]{8}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{12}$ ]] || return 1
  printf '%s\n' "${uuid,,}"
}

backup_pool_root() {
  local src=$1 mnt_root=${UNRAID_MNT_ROOT:-/mnt} real rel pool
  mnt_root=${mnt_root%/}
  # Keep -m here: state/recovery code may need to derive the old pool from a
  # configured path after that live source has disappeared.
  real=$(readlink -m -- "$src") || return 1
  [[ "$real" == "$mnt_root/"* ]] || return 1
  rel=${real#"$mnt_root/"}
  [[ -n "$rel" && "$rel" != */../* && "$rel" != ../* ]] || return 1
  pool=${rel%%/*}
  [[ -n "$pool" && "$pool" != "." && "$pool" != ".." ]] || return 1
  printf '%s/%s\n' "$mnt_root" "$pool"
}

backup_source_mode() {
  local real pool
  real=$(readlink -f -- "$1") || return 1
  pool=$(backup_pool_root "$real") || return 1
  if [[ "$real" == "$(readlink -m -- "$pool")" ]]; then
    printf '%s\n' 'whole-filesystem'
  else
    printf '%s\n' 'single-subvolume'
  fi
}

backup_findmnt_field() {
  local path=$1 field=$2 line extra
  line=$("$FINDMNT_BIN" -rn -o "$field" --target "$path" 2>/dev/null) || return 1
  [[ -n "$line" ]] || return 1
  # --target without -R must identify exactly one filesystem. Multiple rows are
  # ambiguous and fail closed.
  if [[ "$line" == *$'\n'* ]]; then return 1; fi
  printf '%s\n' "$line"
}

# One findmnt call for the mount of PATH. Sets MNT_FSTYPE, MNT_TARGET, MNT_FSROOT
# and MNT_UUID (may be empty). Raw (-r) output escapes blanks as \x20, so the row
# splits on spaces; anything but exactly one row fails closed.
backup_findmnt_mount_info() {
  local path=$1 line extra=''
  MNT_FSTYPE='' MNT_TARGET='' MNT_FSROOT='' MNT_UUID=''
  line=$("$FINDMNT_BIN" -rn -o FSTYPE,TARGET,FSROOT,UUID --target "$path" 2>/dev/null) || return 1
  [[ -n "$line" && "$line" != *$'\n'* ]] || return 1
  read -r MNT_FSTYPE MNT_TARGET MNT_FSROOT MNT_UUID extra <<< "$line"
  [[ -n "$MNT_FSTYPE" && -n "$MNT_TARGET" && -n "$MNT_FSROOT" && -z "$extra" ]]
}

# Value of KEY in captured `btrfs subvolume show` output (first match).
backup_subvol_show_value() {
  local text=$1 want=$2 line key value
  while IFS= read -r line; do
    [[ "$line" == *:* ]] || continue
    key=${line%%:*}
    key=${key#"${key%%[![:space:]]*}"}; key=${key%"${key##*[![:space:]]}"}
    [[ "$key" == "$want" ]] || continue
    value=${line#*:}
    value=${value#"${value%%[![:space:]]*}"}; value=${value%"${value##*[![:space:]]}"}
    printf '%s\n' "$value"
    return 0
  done <<< "$text"
  return 1
}

backup_btrfs_fs_uuid() {
  local uuid
  uuid=$(backup_findmnt_field "$1" UUID) || return 1
  backup_uuid_normalize "$uuid"
}

backup_btrfs_subvol_field() {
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

backup_source_has_no_nested_mounts() {
  local path=$1 real_path listed target decoded real_target
  real_path=$(readlink -f -- "$path") || return 1
  listed=$("$FINDMNT_BIN" -rn -o TARGET -R --target "$real_path" 2>/dev/null) || return 1
  while IFS= read -r target; do
    [[ -n "$target" ]] || continue
    decoded=$(printf '%b' "$target") || return 1
    real_target=$(readlink -m -- "$decoded") || return 1
    [[ "$real_target" != "$real_path/"* ]] || return 1
  done <<< "$listed"
  return 0
}

# Whole-filesystem sources may contain subvolumes from the same Btrfs
# filesystem mounted separately at their canonical live path. Foreign
# filesystems, another Btrfs filesystem, and alias/bind mounts remain unsafe.
backup_whole_nested_mounts_safe() {
  local path=$1 real_root root_uuid listed target decoded real_target
  local fstype nested_uuid fsroot expected_target

  # Failure details are intentionally exported through shell globals so the
  # verbose policy layer can explain *why* a topology was rejected while the
  # shared library keeps its boolean contract for non-verbose callers.
  BACKUP_WHOLE_MOUNT_ERROR_KIND=''
  BACKUP_WHOLE_MOUNT_ERROR_TARGET=''
  BACKUP_WHOLE_MOUNT_ERROR_FSTYPE=''
  BACKUP_WHOLE_MOUNT_ERROR_EXPECTED_UUID=''
  BACKUP_WHOLE_MOUNT_ERROR_ACTUAL_UUID=''
  BACKUP_WHOLE_MOUNT_ERROR_FSROOT=''
  BACKUP_WHOLE_MOUNT_ERROR_EXPECTED_TARGET=''
  BACKUP_WHOLE_MOUNT_CANONICAL_COUNT=0
  BACKUP_WHOLE_MOUNT_SUBVOLUME_COUNT=0
  BACKUP_WHOLE_MOUNT_TRANSPARENT_COUNT=0

  real_root=$(readlink -f -- "$path") || { BACKUP_WHOLE_MOUNT_ERROR_KIND=resolve-root; return 1; }
  root_uuid=$(backup_btrfs_fs_uuid "$real_root") || { BACKUP_WHOLE_MOUNT_ERROR_KIND=root-uuid; return 1; }
  listed=$("$FINDMNT_BIN" -rn -o TARGET -R --target "$real_root" 2>/dev/null) || { BACKUP_WHOLE_MOUNT_ERROR_KIND=list-mounts; return 1; }
  while IFS= read -r target; do
    [[ -n "$target" ]] || continue
    decoded=$(printf '%b' "$target") || { BACKUP_WHOLE_MOUNT_ERROR_KIND=decode-target; BACKUP_WHOLE_MOUNT_ERROR_TARGET=$target; return 1; }
    real_target=$(readlink -m -- "$decoded") || { BACKUP_WHOLE_MOUNT_ERROR_KIND=resolve-target; BACKUP_WHOLE_MOUNT_ERROR_TARGET=$decoded; return 1; }
    [[ "$real_target" == "$real_root" ]] && continue
    BACKUP_WHOLE_MOUNT_ERROR_TARGET=$real_target
    [[ "$real_target" == "$real_root/"* ]] || { BACKUP_WHOLE_MOUNT_ERROR_KIND=outside-root; return 1; }

    fstype=$(backup_findmnt_field "$real_target" FSTYPE) || { BACKUP_WHOLE_MOUNT_ERROR_KIND=mount-metadata; return 1; }
    BACKUP_WHOLE_MOUNT_ERROR_FSTYPE=$fstype
    [[ "$fstype" == btrfs ]] || { BACKUP_WHOLE_MOUNT_ERROR_KIND=foreign-filesystem; return 1; }

    nested_uuid=$(backup_btrfs_fs_uuid "$real_target") || { BACKUP_WHOLE_MOUNT_ERROR_KIND=mount-uuid; return 1; }
    BACKUP_WHOLE_MOUNT_ERROR_EXPECTED_UUID=$root_uuid
    BACKUP_WHOLE_MOUNT_ERROR_ACTUAL_UUID=$nested_uuid
    [[ "$nested_uuid" == "$root_uuid" ]] || { BACKUP_WHOLE_MOUNT_ERROR_KIND=different-btrfs-filesystem; return 1; }

    fsroot=$(backup_findmnt_field "$real_target" FSROOT) || { BACKUP_WHOLE_MOUNT_ERROR_KIND=mount-fsroot; return 1; }
    BACKUP_WHOLE_MOUNT_ERROR_FSROOT=$fsroot
    [[ "$fsroot" == /* && "$fsroot" != / ]] || { BACKUP_WHOLE_MOUNT_ERROR_KIND=invalid-fsroot; return 1; }
    [[ "$fsroot" != *'/../'* && "$fsroot" != '/..' && "$fsroot" != *'/./'* ]] || { BACKUP_WHOLE_MOUNT_ERROR_KIND=invalid-fsroot; return 1; }
    expected_target=$(readlink -m -- "$real_root/${fsroot#/}") || { BACKUP_WHOLE_MOUNT_ERROR_KIND=expected-target; return 1; }
    BACKUP_WHOLE_MOUNT_ERROR_EXPECTED_TARGET=$expected_target
    [[ "$expected_target" == "$real_target" ]] || { BACKUP_WHOLE_MOUNT_ERROR_KIND=non-canonical; return 1; }

    # Canonical same-filesystem mounts are safe topology boundaries even when
    # the mountpoint itself is only an ordinary directory from the top-level
    # Btrfs namespace (for example Unraid Docker's .../system/docker/btrfs
    # self-mount). Actual backup members are still enumerated independently by
    # `btrfs subvolume list` and every inventory member is validated with
    # `btrfs subvolume show` later.
    if "$BTRFS_BIN" subvolume show "$real_target" >/dev/null 2>&1; then
      BACKUP_WHOLE_MOUNT_SUBVOLUME_COUNT=$((BACKUP_WHOLE_MOUNT_SUBVOLUME_COUNT + 1))
    else
      BACKUP_WHOLE_MOUNT_TRANSPARENT_COUNT=$((BACKUP_WHOLE_MOUNT_TRANSPARENT_COUNT + 1))
    fi
    BACKUP_WHOLE_MOUNT_CANONICAL_COUNT=$((BACKUP_WHOLE_MOUNT_CANONICAL_COUNT + 1))
  done <<< "$listed"
  return 0
}

backup_whole_canonical_nested_mount_count() {
  backup_whole_nested_mounts_safe "$1" || return 1
  printf '%s\n' "${BACKUP_WHOLE_MOUNT_CANONICAL_COUNT:-0}"
}

backup_whole_canonical_nested_mount_stats() {
  backup_whole_nested_mounts_safe "$1" || return 1
  printf '%s\t%s\t%s\n' \
    "${BACKUP_WHOLE_MOUNT_CANONICAL_COUNT:-0}" \
    "${BACKUP_WHOLE_MOUNT_SUBVOLUME_COUNT:-0}" \
    "${BACKUP_WHOLE_MOUNT_TRANSPARENT_COUNT:-0}"
}

backup_source_receive_target_disjoint() {
  local source=$1 real_source target real_target
  [[ "${BACKUP_BACKEND:-btrfs-send}" == btrfs-send ]] || return 0
  target=${BTRFS_BACKUP_ROOT:-}
  [[ -n "$target" ]] || return 0
  real_source=$(readlink -f -- "$source") || return 1
  if [[ -e "$target" ]]; then real_target=$(readlink -f -- "$target") || return 1; else real_target=$(readlink -m -- "$target") || return 1; fi
  [[ "$real_target" != "$real_source" && "$real_target" != "$real_source/"* && "$real_source" != "$real_target/"* ]]
}

backup_source_on_pool_mount() {
  local path=$1 real_path poolroot source_mount pool_mount
  real_path=$(readlink -f -- "$path") || return 1
  poolroot=$(backup_pool_root "$real_path") || return 1
  source_mount=$(backup_findmnt_field "$real_path" TARGET) || return 1
  pool_mount=$(backup_findmnt_field "$poolroot" TARGET) || return 1
  [[ "$(readlink -m -- "$source_mount")" == "$(readlink -m -- "$pool_mount")" ]]
}

backup_whole_root_validate() {
  local path=$1 real pool fstype target fsroot uuid MNT_FSTYPE MNT_TARGET MNT_FSROOT MNT_UUID
  real=$(readlink -f -- "$path") || return 1
  pool=$(backup_pool_root "$real") || return 1
  [[ "$real" == "$(readlink -m -- "$pool")" ]] || return 1
  backup_findmnt_mount_info "$real" || return 1
  fstype=$MNT_FSTYPE target=$MNT_TARGET fsroot=$MNT_FSROOT
  [[ "$fstype" == btrfs ]] || return 1
  [[ "$(readlink -m -- "$target")" == "$real" ]] || return 1
  [[ "$fsroot" == / ]] || return 1
  [[ -n "$MNT_UUID" ]] || return 1
  uuid=$(backup_uuid_normalize "$MNT_UUID") || return 1
  [[ -n "$uuid" ]] || return 1
  backup_whole_nested_mounts_safe "$real"
}

backup_whole_member_mount_safe() {
  local real_root=$1 real_live=$2 fs_uuid=$3
  local fstype target real_target live_uuid fsroot expected_target MNT_FSTYPE MNT_TARGET MNT_FSROOT MNT_UUID

  backup_findmnt_mount_info "$real_live" || return 1
  fstype=$MNT_FSTYPE target=$MNT_TARGET fsroot=$MNT_FSROOT
  [[ "$fstype" == btrfs ]] || return 1

  real_target=$(readlink -m -- "$target") || return 1
  [[ "$real_target" == "$real_root" || "$real_target" == "$real_root/"* ]] || return 1
  [[ "$real_live" == "$real_target" || "$real_live" == "$real_target/"* ]] || return 1

  [[ -n "$MNT_UUID" ]] || return 1
  live_uuid=$(backup_uuid_normalize "$MNT_UUID") || return 1
  [[ "$live_uuid" == "$fs_uuid" ]] || return 1

  [[ "$fsroot" == /* ]] || return 1
  [[ "$fsroot" != *'/../'* && "$fsroot" != '/..' && "$fsroot" != *'/./'* ]] || return 1
  if [[ "$fsroot" == / ]]; then
    expected_target=$real_root
  else
    expected_target=$(readlink -m -- "$real_root/${fsroot#/}") || return 1
  fi
  [[ "$expected_target" == "$real_target" ]]
}

# Unraid Docker in directory mode with the btrfs storage driver keeps every image
# and container layer as a Btrfs subvolume below its directory (DOCKER_IMAGE_FILE
# in docker.cfg, e.g. /mnt/user/system/docker/). They are re-creatable from the
# images and change whenever a container starts or stops, so whole-filesystem
# backups leave them out when BACKUP_EXCLUDE_DOCKER=yes. Files in that directory
# that are not inside a subvolume (named volumes, metadata) stay in the root.
backup_docker_relative_dir() {
  local cfg=${UNRAID_DOCKER_CFG:-/boot/config/docker.cfg} mnt_root=${UNRAID_MNT_ROOT:-/mnt} line key value type='' file='' rel
  [[ -r "$cfg" && ! -L "$cfg" ]] || return 1
  while IFS= read -r line || [[ -n "$line" ]]; do
    [[ "$line" =~ ^[[:space:]]*([A-Z_]+)=\"?([^\"]*)\"?[[:space:]]*$ ]] || continue
    key=${BASH_REMATCH[1]}; value=${BASH_REMATCH[2]}
    case "$key" in
      DOCKER_IMAGE_TYPE) type=$value;;
      DOCKER_IMAGE_FILE) file=$value;;
    esac
  done < "$cfg"
  [[ "$type" == folder && -n "$file" ]] || return 1
  mnt_root=${mnt_root%/}
  file=${file%/}
  # /mnt/user/system/docker and /mnt/<pool>/system/docker both mean system/docker on the pool.
  [[ "$file" == "$mnt_root"/*/* ]] || return 1
  rel=${file#"$mnt_root"/}
  rel=${rel#*/}
  [[ -n "$rel" && "$rel" != /* && "/$rel/" != *'/../'* && "/$rel/" != *'/./'* && "$rel" != *'//'* ]] || return 1
  printf '%s\n' "$rel"
}

# Btrfs refuses to snapshot a subvolume holding an active swap file ("Could not
# create subvolume: Text file busy"), so such a subvolume would fail the whole
# pool on every run. Prints the relative path of each subvolume below ROOT that
# holds an active swap file; fails when one lives in the top-level subvolume
# itself (that cannot be left out of a whole-pool backup).
backup_swap_subvolume_rels() {
  local real_root=$1 swaps=${SP_PROC_SWAPS:-/proc/swaps} file type rest id rel real_file
  [[ -r "$swaps" ]] || return 0
  while read -r file type rest; do
    [[ "$type" == file ]] || continue
    file=$(printf '%b' "${file//\\040/ }")
    real_file=$(readlink -f -- "$file" 2>/dev/null) || continue
    [[ "$real_file" == "$real_root/"* ]] || continue
    [[ "$(backup_findmnt_field "$real_file" UUID 2>/dev/null)" == "$(backup_findmnt_field "$real_root" UUID 2>/dev/null)" ]] || continue
    id=$("$BTRFS_BIN" inspect-internal rootid "$real_file" 2>/dev/null) || return 1
    [[ "$id" =~ ^[0-9]+$ ]] || return 1
    if [[ "$id" == 5 ]]; then
      sp_die "active swap file in the top-level subvolume blocks whole-pool snapshots: $real_file (move it into its own subvolume)"
      return 1
    fi
    rel=$("$BTRFS_BIN" inspect-internal subvolid-resolve "$id" "$real_root" 2>/dev/null) || return 1
    rel=${rel#/}
    [[ -n "$rel" ]] || return 1
    printf '%s\n' "$rel"
  done < <(tail -n +2 -- "$swaps")
}

backup_whole_excluded_rels() {
  local real_root=${1:-} rel
  if [[ -n "$real_root" ]]; then backup_swap_subvolume_rels "$real_root" || return 1; fi
  sp_bool_yes "${BACKUP_EXCLUDE_DOCKER:-yes}" || return 0
  rel=$(backup_docker_relative_dir) || return 0
  printf '%s\n' "$rel"
}

backup_whole_inventory_capture() {
  local source_root=$1 output=$2 real_root fs_uuid raw candidate final_tmp
  local key kind identity subvol_id rel live extra real_live expected_live show show_uuid show_id
  real_root=$(readlink -f -- "$source_root") || return 1
  backup_whole_root_validate "$real_root" || return 1
  fs_uuid=$(backup_btrfs_fs_uuid "$real_root") || return 1
  [[ -n "${RUNTIME_DIR:-}" && -d "$RUNTIME_DIR" ]] || return 1
  [[ ! -L "$output" ]] || return 1

  raw=$(mktemp "$RUNTIME_DIR/btrfs-inventory-raw.XXXXXX") || return 1
  candidate=$(mktemp "$RUNTIME_DIR/btrfs-inventory-candidate.XXXXXX") || { rm -f -- "$raw"; return 1; }
  final_tmp="${output}.tmp.$$"
  rm -f -- "$final_tmp"
  if ! LC_ALL=C "$BTRFS_BIN" subvolume list -u -p "$real_root" > "$raw" 2>/dev/null; then
    rm -f -- "$raw" "$candidate"
    return 1
  fi
  local -a excluded=()
  local excluded_raw
  excluded_raw=$(backup_whole_excluded_rels "$real_root") || { rm -f -- "$raw" "$candidate"; return 1; }
  [[ -z "$excluded_raw" ]] || mapfile -t excluded <<< "$excluded_raw"
  if ! "$PHP_BIN" "$SP_PLUGIN_DIR/backup/btrfs-structure.php" parse-inventory \
      "$real_root" "$fs_uuid" "$SP_SNAPSHOT_NAMESPACE" "${excluded[@]}" < "$raw" > "$candidate"; then
    rm -f -- "$raw" "$candidate"
    return 1
  fi
  rm -f -- "$raw"

  local rows=0 root_seen=0
  while IFS=$'\t' read -r key kind identity subvol_id rel live extra; do
    [[ -z "${extra:-}" && -n "$key" && -n "$kind" && -n "$identity" && -n "$subvol_id" && -n "$rel" && -n "$live" ]] || { rm -f -- "$candidate"; return 1; }
    rows=$((rows+1))
    identity=$(backup_uuid_normalize "$identity") || { rm -f -- "$candidate"; return 1; }
    if [[ "$kind" == root ]]; then
      [[ "$root_seen" -eq 0 && "$key" == root && "$identity" == "$fs_uuid" && "$subvol_id" == 5 && "$rel" == . ]] || { rm -f -- "$candidate"; return 1; }
      real_live=$(readlink -f -- "$live") || { rm -f -- "$candidate"; return 1; }
      [[ "$real_live" == "$real_root" ]] || { rm -f -- "$candidate"; return 1; }
      root_seen=1
      continue
    fi
    [[ "$kind" == nested && "$key" == "sv-$identity" && "$subvol_id" =~ ^[0-9]+$ ]] || { rm -f -- "$candidate"; return 1; }
    expected_live=$(readlink -m -- "$real_root/$rel") || { rm -f -- "$candidate"; return 1; }
    real_live=$(readlink -f -- "$live") || { rm -f -- "$candidate"; return 1; }
    [[ "$real_live" == "$expected_live" && "$real_live" == "$real_root/"* ]] || { rm -f -- "$candidate"; return 1; }
    backup_whole_member_mount_safe "$real_root" "$real_live" "$fs_uuid" || { rm -f -- "$candidate"; return 1; }
    show=$("$BTRFS_BIN" subvolume show "$real_live" 2>/dev/null) || { rm -f -- "$candidate"; return 1; }
    show_uuid=$(backup_subvol_show_value "$show" UUID) || { rm -f -- "$candidate"; return 1; }
    show_uuid=$(backup_uuid_normalize "$show_uuid") || { rm -f -- "$candidate"; return 1; }
    [[ "$show_uuid" == "$identity" ]] || { rm -f -- "$candidate"; return 1; }
    show_id=$(backup_subvol_show_value "$show" 'Subvolume ID') || { rm -f -- "$candidate"; return 1; }
    [[ "$show_id" =~ ^[0-9]+$ && "$show_id" == "$subvol_id" ]] || { rm -f -- "$candidate"; return 1; }
  done < "$candidate"
  [[ "$rows" -ge 1 && "$root_seen" -eq 1 ]] || { rm -f -- "$candidate"; return 1; }

  cat -- "$candidate" > "$final_tmp" || { rm -f -- "$candidate" "$final_tmp"; return 1; }
  chmod 0600 -- "$final_tmp" 2>/dev/null || { rm -f -- "$candidate" "$final_tmp"; return 1; }
  mv -f -- "$final_tmp" "$output" || { rm -f -- "$candidate" "$final_tmp"; return 1; }
  rm -f -- "$candidate"
}

backup_whole_inventory_equal() {
  "$PHP_BIN" "$SP_PLUGIN_DIR/backup/btrfs-structure.php" compare-inventory "$1" "$2"
}
