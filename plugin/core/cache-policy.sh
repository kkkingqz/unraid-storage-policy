#!/bin/bash
set -uo pipefail
SELF_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
PLUGIN_DIR=$(cd "$SELF_DIR/.." && pwd)
export SP_PLUGIN_DIR=${SP_PLUGIN_DIR:-$PLUGIN_DIR}
# shellcheck source=/dev/null
source "$PLUGIN_DIR/lib/common.sh"
sp_load_config || { [[ "${BASH_SOURCE[0]}" == "$0" ]] && exit 2 || return 2; }
# shellcheck source=/dev/null
source "$PLUGIN_DIR/lib/unraid.sh"
# shellcheck source=/dev/null
source "$PLUGIN_DIR/lib/notify.sh"

RUNTIME_DIR=${RUNTIME_DIR:-/var/tmp/storage.policy}
LOG_FILE=${LOG_FILE:-$RUNTIME_DIR/storage-policy.log}
# A mover run after which the pool stays at/above the threshold within this many
# points of its starting usage is treated as ineffective (files it cannot move).
CACHE_STUCK_MIN_DROP=${CACHE_STUCK_MIN_DROP:-5}
CACHE_STUCK_RETRY_HOURS=${CACHE_STUCK_RETRY_HOURS:-24}
# Descriptor holding the mover-job lock in this process (closed for mover itself).
CACHE_MOVER_LOCK_FD=''
sp_private_dir "$RUNTIME_DIR" || { [[ "${BASH_SOURCE[0]}" == "$0" ]] && exit 1 || return 1; }

# Runtime state (tmpfs):
#   last-cache-check      epoch of the last completed check
#   last-cache-percent    last cached pool usage
#   cache-mover-last      "epoch percent-before" of a mover run that left the pool above the threshold
#   cache-stuck           "epoch percent" while mover restarts are suspended
#   cache-deferred-backup mover is waiting for a running backup (logged once)
#   mover-wanted          mover is waiting for a torrent archive job; the job stops
#                         after its current copy (refreshed by every check)

# Important events go to storage-policy.log and the Unraid syslog.
cache_event() {
  local level=$1; shift
  printf '%s %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$*" >> "$LOG_FILE" 2>/dev/null || true
  logger -t storage.policy -p "user.$level" -- "$*" 2>/dev/null || true
}

cache_fmt_duration() {
  local s=${1:-0}
  if (( s >= 3600 )); then printf '%dh %dm' $((s/3600)) $((s%3600/60))
  elif (( s >= 60 )); then printf '%dm %ds' $((s/60)) $((s%60))
  else printf '%ds' "$s"; fi
}

cache_last_check_epoch() {
  local f="$RUNTIME_DIR/last-cache-check" v=0
  [[ -r "$f" ]] && read -r v < "$f" || true
  [[ "$v" =~ ^[0-9]+$ ]] || v=0
  printf '%s\n' "$v"
}

cache_mark_checked() { date +%s > "$RUNTIME_DIR/last-cache-check"; }

cache_policy_due() {
  sp_bool_yes "${CACHE_ENABLED:-yes}" || return 1
  local now=${1:-$(date +%s)} last interval
  last=$(cache_last_check_epoch)
  interval=$(( ${CACHE_CHECK_INTERVAL_MINUTES:-60} * 60 ))
  # Ticks come once per controller interval; a few seconds of start jitter must
  # not postpone the check by a whole tick.
  (( interval > 30 )) && interval=$(( interval - 30 ))
  (( last == 0 || now < last || now - last >= interval ))
}

cache_pool_percent() {
  unraid_pool_usage_percent "${CACHE_POOL:?CACHE_POOL is not configured}"
}

# Reads two integers from a state file into the named variables.
cache_read_pair() {
  local file=$1 __a=0 __b=0
  [[ -r "$file" ]] || return 1
  read -r __a __b < "$file" || true
  [[ "$__a" =~ ^[0-9]+$ && "$__b" =~ ^[0-9]+$ ]] || return 1
  printf -v "$2" '%s' "$__a"; printf -v "$3" '%s' "$__b"
}

# Runs the native mover in the foreground. The caller holds MOVER_JOB_LOCK_FILE.
cache_mover_job() {
  local before=${1:-} mover start rc after out line pool=${CACHE_POOL:-?} threshold=${CACHE_THRESHOLD_PERCENT:-50}
  [[ "$before" =~ ^[0-9]+$ ]] || before=$(cache_pool_percent) || before=0
  if mover_is_running; then
    : > "$RUNTIME_DIR/mover-seen"
    cache_mark_checked
    return 0
  fi
  if ! mover=$(unraid_find_mover); then
    cache_event err 'cache policy: native Unraid mover command not found'
    sp_die 'native Unraid mover command not found'
    cache_mark_checked
    return 1
  fi
  cache_event notice "cache policy: pool $pool at ${before}% (threshold ${threshold}%): starting native mover"
  start=$(date +%s)
  # Output goes to a file, not a pipe: a background child of mover keeping the
  # pipe open must not make this job wait for it.
  out=$(mktemp "$RUNTIME_DIR/mover-out.XXXXXX") || out=/dev/null
  # The lock is not passed to mover: a lingering child of mover must not keep it.
  if [[ "$CACHE_MOVER_LOCK_FD" =~ ^[0-9]+$ ]]; then
    eval '"$mover" start >"$out" 2>&1 '"$CACHE_MOVER_LOCK_FD"'>&-'
  else
    "$mover" start >"$out" 2>&1
  fi
  rc=$?
  if [[ "$out" != /dev/null ]]; then
    while IFS= read -r line; do
      printf '%s mover: %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$line" >> "$LOG_FILE" 2>/dev/null || true
    done < "$out"
    rm -f -- "$out"
  fi
  if (( rc != 0 )); then
    if mover_is_running; then
      # Another caller won the start race: benign contention.
      cache_event info 'cache policy: native mover was already started by another caller'
      : > "$RUNTIME_DIR/mover-seen"
      cache_mark_checked
      return 0
    fi
    sp_record_action cache fail "Mover failed (rc=$rc) at ${before}% on $pool"
    cache_event err "cache policy: native mover failed (rc=$rc) after $(cache_fmt_duration $(( $(date +%s) - start ))); next attempt after the check interval"
    sp_notify alert 'Mover failed' "Native mover started at ${before}% on $pool exited with rc=$rc." cache-mover-failed
    cache_mark_checked
    return 1
  fi
  : > "$RUNTIME_DIR/mover-seen"
  if after=$(cache_pool_percent); then
    printf '%s\n' "$after" > "$RUNTIME_DIR/last-cache-percent"
    cache_event notice "cache policy: native mover finished in $(cache_fmt_duration $(( $(date +%s) - start ))); pool $pool now at ${after}%"
    sp_record_action cache ok "Mover ran: ${before}% → ${after}% on $pool ($(cache_fmt_duration $(( $(date +%s) - start ))))"
    if (( after < threshold )); then
      rm -f -- "$RUNTIME_DIR/cache-mover-last"
    else
      printf '%s %s\n' "$(date +%s)" "$before" > "$RUNTIME_DIR/cache-mover-last"
    fi
  else
    rm -f -- "$RUNTIME_DIR/last-cache-percent"
    printf '%s %s\n' "$(date +%s)" "$before" > "$RUNTIME_DIR/cache-mover-last"
    cache_event notice "cache policy: native mover finished in $(cache_fmt_duration $(( $(date +%s) - start ))); pool usage unavailable"
    sp_record_action cache ok "Mover ran from ${before}% on $pool"
  fi
  cache_mark_checked
  return 0
}

# mode: spawn (scheduled tick: mover runs detached) or foreground (maintenance).
cache_policy_run() {
  local mode=${1:-foreground} pct now threshold=${CACHE_THRESHOLD_PERCENT:-50} pool=${CACHE_POOL:-?}
  local s_epoch s_pct m_epoch m_pct lockfd
  now=$(date +%s)
  rm -f -- "$RUNTIME_DIR/mover-wanted"
  if ! pct=$(cache_pool_percent); then
    rm -f -- "$RUNTIME_DIR/last-cache-percent"
    return 1
  fi
  printf '%s\n' "$pct" > "$RUNTIME_DIR/last-cache-percent"

  if (( pct < threshold )); then
    if [[ -e "$RUNTIME_DIR/cache-stuck" ]]; then
      cache_event notice "cache policy: pool $pool back below threshold (${pct}%); automatic mover re-enabled"
    fi
    rm -f -- "$RUNTIME_DIR/cache-stuck" "$RUNTIME_DIR/cache-mover-last" "$RUNTIME_DIR/cache-deferred-backup" "$RUNTIME_DIR/cache-deferred-torrent"
    cache_mark_checked
    return 0
  fi

  if mover_is_running || sp_lock_busy "$MOVER_JOB_LOCK_FILE"; then
    : > "$RUNTIME_DIR/mover-seen"
    cache_mark_checked
    return 0
  fi
  if ! unraid_mover_schedule_disabled; then
    sp_die 'native Unraid mover scheduler must be Disabled before Storage Policy can start mover'
    return 1
  fi
  # Mover and a backup writing to the same parity-protected ARRAY slow each other
  # down; the mover waits for the backup. No cadence marker: rechecked every tick.
  if sp_lock_busy "$BACKUP_LOCK_FILE"; then
    if [[ ! -e "$RUNTIME_DIR/cache-deferred-backup" ]]; then
      : > "$RUNTIME_DIR/cache-deferred-backup"
      cache_event notice "cache policy: pool $pool at ${pct}% (threshold ${threshold}%): mover deferred while a backup is running"
    fi
    return 0
  fi
  rm -f -- "$RUNTIME_DIR/cache-deferred-backup"
  # A torrent archive job finishes the payload it is copying, then stops and
  # lets the mover go first. No cadence marker: rechecked on the next tick.
  if sp_lock_busy "$TORRENT_JOB_LOCK_FILE"; then
    if [[ ! -e "$RUNTIME_DIR/cache-deferred-torrent" ]]; then
      : > "$RUNTIME_DIR/cache-deferred-torrent"
      cache_event notice "cache policy: pool $pool at ${pct}% (threshold ${threshold}%): mover waits for the torrent archive job to finish its current copy"
    fi
    : > "$RUNTIME_DIR/mover-wanted"
    return 0
  fi
  rm -f -- "$RUNTIME_DIR/cache-deferred-torrent"

  # A previous mover run could not bring the pool down: do not restart it every
  # interval (each run may spin up the ARRAY) until usage grows or time passes.
  # A manual maintenance run (foreground) always starts the mover.
  if [[ "$mode" == foreground ]]; then
    rm -f -- "$RUNTIME_DIR/cache-stuck" "$RUNTIME_DIR/cache-mover-last"
  elif cache_read_pair "$RUNTIME_DIR/cache-stuck" s_epoch s_pct; then
    if (( now >= s_epoch && now - s_epoch < CACHE_STUCK_RETRY_HOURS*3600 && pct < s_pct + CACHE_STUCK_MIN_DROP )); then
      cache_mark_checked
      return 0
    fi
    rm -f -- "$RUNTIME_DIR/cache-stuck" "$RUNTIME_DIR/cache-mover-last"
    cache_event notice "cache policy: pool $pool at ${pct}%: retrying native mover"
  elif cache_read_pair "$RUNTIME_DIR/cache-mover-last" m_epoch m_pct; then
    # Usage still about where it was when that mover run started (neither moved
    # down nor grown with new data): the remaining files cannot be moved.
    if (( pct > m_pct - CACHE_STUCK_MIN_DROP && pct < m_pct + CACHE_STUCK_MIN_DROP )); then
      printf '%s %s\n' "$now" "$pct" > "$RUNTIME_DIR/cache-stuck"
      rm -f -- "$RUNTIME_DIR/cache-mover-last"
      cache_event warning "cache policy: pool $pool still at ${pct}% after mover (was ${m_pct}%, threshold ${threshold}%): the remaining files cannot be moved (share settings, open files or no space on ARRAY); mover restarts suspended until usage grows by ${CACHE_STUCK_MIN_DROP} points or ${CACHE_STUCK_RETRY_HOURS}h pass"
      sp_notify warning 'Cache pool stays above threshold' "Pool $pool is at ${pct}% after mover (threshold ${threshold}%). Check share settings; mover restarts are suspended for ${CACHE_STUCK_RETRY_HOURS}h." cache-stuck
      cache_mark_checked
      return 0
    fi
  fi

  if [[ "$mode" == foreground ]]; then
    exec {lockfd}>"$MOVER_JOB_LOCK_FILE" || return 1
    if ! flock -n "$lockfd"; then exec {lockfd}>&-; : > "$RUNTIME_DIR/mover-seen"; cache_mark_checked; return 0; fi
    CACHE_MOVER_LOCK_FD=$lockfd
    cache_mover_job "$pct"
    local rc=$?
    CACHE_MOVER_LOCK_FD=''
    exec {lockfd}>&-
    return "$rc"
  fi

  # Detached run: the lock is taken here and inherited by the job, so the caller
  # sees the mover as active as soon as this returns. Inherited controller/manual
  # lock descriptors are closed so they are not held for the whole mover run.
  mkdir -p -- "$(dirname -- "$MOVER_JOB_LOCK_FILE")" || return 1
  exec {lockfd}>"$MOVER_JOB_LOCK_FILE" || return 1
  if ! flock -n "$lockfd"; then exec {lockfd}>&-; : > "$RUNTIME_DIR/mover-seen"; cache_mark_checked; return 0; fi
  SP_MOVER_JOB_LOCK_FD=$lockfd setsid "$SELF_DIR/cache-policy.sh" mover-job "$pct" </dev/null >/dev/null 2>&1 5>&- 6>&- 7>&- 8>&- 9>&- &
  exec {lockfd}>&-
  return 0
}

cache_policy_check() {
  local now
  now=$(date +%s)
  # A mover waiting for an archive job is checked on every tick.
  if [[ ! -e "$RUNTIME_DIR/mover-wanted" ]]; then cache_policy_due "$now" || return 0; fi
  cache_policy_run spawn
}

cache_policy_mover_job_main() {
  local lockfd=${SP_MOVER_JOB_LOCK_FD:-}
  unset SP_MOVER_JOB_LOCK_FD
  if [[ ! "$lockfd" =~ ^[0-9]+$ ]]; then
    exec {lockfd}>"$MOVER_JOB_LOCK_FILE" || return 1
    flock -n "$lockfd" || return 0
  fi
  CACHE_MOVER_LOCK_FD=$lockfd
  cache_mover_job "${1:-}"
}

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
  case "${1:-check}" in
    check) cache_policy_check;;
    run) cache_policy_run foreground;;
    mover-job) cache_policy_mover_job_main "${2:-}";;
    *) sp_die "usage: $0 [check|run|mover-job]"; exit 2;;
  esac
fi
