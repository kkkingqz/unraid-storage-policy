#!/bin/bash
set -o pipefail

backup_repository_target_valid(){ unraid_user_path_is_array_only "${RESTIC_REPOSITORY:-}"; }

backup_restic_run(){
  if [[ -n "${RESTIC_PASSWORD:-}" ]]; then
    RESTIC_REPOSITORY="$RESTIC_REPOSITORY" RESTIC_PASSWORD="$RESTIC_PASSWORD" "$RESTIC_BIN" "$@"
  else
    RESTIC_REPOSITORY="$RESTIC_REPOSITORY" RESTIC_PASSWORD_FILE="$RESTIC_PASSWORD_FILE" "$RESTIC_BIN" "$@"
  fi
}

backup_credentials_valid(){ [[ -n "${RESTIC_PASSWORD:-}" || -r "${RESTIC_PASSWORD_FILE:-}" ]]; }

backup_repository_preflight(){
  backup_repository_target_valid || { sp_die "restic repository is not on an explicitly configured ARRAY-only user share: ${RESTIC_REPOSITORY:-}"; return 1; }
  [[ -x "${RESTIC_BIN:-}" ]] || { sp_die "restic executable not found: ${RESTIC_BIN:-}"; return 1; }
  backup_credentials_valid || { sp_die "restic password is not configured"; return 1; }
}

backup_backend_description(){ printf '%s\n' 'restic'; }
backup_backend_preflight(){ backup_repository_preflight; }
backup_backend_init_target(){ backup_repository_preflight || return 1; mkdir -p "${RESTIC_REPOSITORY:?RESTIC_REPOSITORY not configured}" || return 1; backup_restic_run init; }
backup_backend_check_target(){ backup_repository_preflight || return 1; backup_restic_run snapshots --tag storage-policy >/dev/null; }
backup_backend_before_run(){ return 0; }
backup_backend_store(){ local now=${1:?epoch required}; shift; : "$now"; mkdir -p "${RESTIC_REPOSITORY:?RESTIC_REPOSITORY not configured}" || return 1; backup_restic_run backup --tag storage-policy --one-file-system "$@"; }
backup_backend_prune(){ local now=${1:?epoch required}; : "$now"; backup_restic_run forget --tag storage-policy --group-by host --keep-daily "${KEEP_DAILY:-7}" --keep-weekly "${KEEP_WEEKLY:-8}" --keep-monthly "${KEEP_MONTHLY:-12}" --keep-yearly "${KEEP_YEARLY:-3}" --prune; }
backup_backend_snapshot_persistent(){ return 1; }

backup_backend_supports_whole_filesystem(){ return 1; }
backup_backend_list_json(){ sp_die 'listing backups is available for the Btrfs backend only'; return 1; }
backup_backend_list_cache(){ return 0; }
backup_backend_delete_generation(){ sp_die 'use restic forget for the restic backend'; return 1; }
backup_backend_restore(){ sp_die 'use restic restore for the restic backend'; return 1; }
