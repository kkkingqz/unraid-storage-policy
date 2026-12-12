#!/bin/bash
set -o pipefail

backup_backend_load() {
  local backend=${BACKUP_BACKEND:-btrfs-send} file
  case "$backend" in
    restic)
      sp_bool_yes "${SP_RESTIC_AVAILABLE:-no}" || { sp_die 'the restic backend is disabled in this version; set Backup backend to Btrfs send/receive'; return 2; }
      file="$SP_PLUGIN_DIR/backup/backends/restic.sh";;
    btrfs-send) file="$SP_PLUGIN_DIR/backup/backends/btrfs-send.sh";;
    *) sp_die "unsupported backup backend: $backend"; return 2;;
  esac
  [[ -r "$file" ]] || { sp_die "backup backend implementation missing: $file"; return 2; }
  # shellcheck source=/dev/null
  source "$file"
  local fn
  for fn in backup_backend_preflight backup_backend_init_target backup_backend_check_target backup_backend_before_run backup_backend_store backup_backend_prune backup_backend_snapshot_persistent backup_backend_description; do
    declare -F "$fn" >/dev/null || { sp_die "backup backend $backend does not implement $fn"; return 2; }
  done
  # Per-source recovery is optional: backends without durable per-source state
  # have nothing to recover.
  if ! declare -F backup_backend_prepare_source >/dev/null; then
    backup_backend_prepare_source(){ return 0; }
  fi
  # Capability is optional for legacy backends and defaults fail-closed.
  if ! declare -F backup_backend_supports_whole_filesystem >/dev/null; then
    backup_backend_supports_whole_filesystem(){ return 1; }
  fi
}
