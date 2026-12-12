#!/bin/bash
set -o pipefail

SP_PLUGIN_DIR=${SP_PLUGIN_DIR:-/usr/local/emhttp/plugins/storage.policy}
STORAGE_POLICY_CONF=${STORAGE_POLICY_CONF:-/boot/config/plugins/storage.policy/storage.policy.cfg}
SP_DEFAULT_CONFIG=${SP_DEFAULT_CONFIG:-$SP_PLUGIN_DIR/default.cfg}
CURL_BIN=${CURL_BIN:-curl}
PHP_BIN=${PHP_BIN:-php}
# The restic backend is disabled for now; SP_RESTIC_AVAILABLE=yes re-enables it (tests).
SP_RESTIC_AVAILABLE=${SP_RESTIC_AVAILABLE:-no}
SP_LOCK_DIR=${SP_LOCK_DIR:-/var/run/storage.policy}
BACKUP_LOCK_FILE=${BACKUP_LOCK_FILE:-$SP_LOCK_DIR/backup.lock}
# Held by a mover run started by the cache policy for its whole duration.
MOVER_JOB_LOCK_FILE=${MOVER_JOB_LOCK_FILE:-$SP_LOCK_DIR/mover-job.lock}
# Held by a torrent archive job (scheduled or manual) for its whole duration.
TORRENT_JOB_LOCK_FILE=${TORRENT_JOB_LOCK_FILE:-$SP_LOCK_DIR/torrent-job.lock}

sp_die(){ printf 'storage.policy: %s\n' "$*" >&2; return 1; }

sp_config_key_allowed() {
  case "$1" in
    ENABLED|CONTROLLER_INTERVAL_MINUTES|NOTIFY_COOLDOWN_SECONDS|\
    CACHE_ENABLED|CACHE_POOL|CACHE_THRESHOLD_PERCENT|CACHE_CHECK_INTERVAL_MINUTES|\
    TORRENT_ENABLED|TORRENT_CLIENT|TORRENT_URL|TORRENT_USERNAME|TORRENT_PASSWORD|DELUGE_HOST_ID|\
    TORRENT_POOL|TORRENT_CONTAINER_ROOT|TORRENT_HOST_ROOT|TORRENT_ARCHIVE_ROOT|\
    TORRENT_REQUIRED_RATIO|TORRENT_MAX_SEEDING_DAYS|TORRENT_CHECK_INTERVAL_MINUTES|TORRENT_EMERGENCY_PERCENT|TORRENT_EMERGENCY_ACTION|\
    TORRENT_ARCHIVE_PRESERVE_CATEGORY|TORRENT_REMOVE_AFTER_ARCHIVE|\
    BACKUP_ENABLED|BACKUP_BACKEND|BTRFS_BACKUP_ROOT|BACKUP_EXCLUDE_DOCKER|MIN_BACKUP_INTERVAL_HOURS|MAX_BACKUP_AGE_HOURS|PRUNE_INTERVAL_HOURS|BACKUP_SOURCES|\
    RESTIC_BIN|RESTIC_REPOSITORY|RESTIC_PASSWORD_FILE|RESTIC_PASSWORD|PRE_BACKUP_HOOK|POST_BACKUP_HOOK|\
    KEEP_DAILY|KEEP_WEEKLY|KEEP_MONTHLY|KEEP_YEARLY)
      return 0;;
    *) return 1;;
  esac
}

sp_config_key_decimal_int() {
  case "$1" in
    CONTROLLER_INTERVAL_MINUTES|NOTIFY_COOLDOWN_SECONDS|CACHE_THRESHOLD_PERCENT|CACHE_CHECK_INTERVAL_MINUTES|\
    TORRENT_MAX_SEEDING_DAYS|TORRENT_CHECK_INTERVAL_MINUTES|TORRENT_EMERGENCY_PERCENT|\
    MIN_BACKUP_INTERVAL_HOURS|MAX_BACKUP_AGE_HOURS|PRUNE_INTERVAL_HOURS|KEEP_DAILY|KEEP_WEEKLY|KEEP_MONTHLY|KEEP_YEARLY)
      return 0;;
    *) return 1;;
  esac
}

sp_load_config() {
  [[ -r "$STORAGE_POLICY_CONF" ]] || { sp_die "config not readable: $STORAGE_POLICY_CONF"; return 1; }
  local tmp key value
  tmp=$(mktemp "${TMPDIR:-/tmp}/storage-policy-config.XXXXXX") || return 1
  chmod 0600 "$tmp" 2>/dev/null || true
  if ! DEFAULT_CONF="$SP_DEFAULT_CONFIG" USER_CONF="$STORAGE_POLICY_CONF" "$PHP_BIN" -r '
    function load_ini($p){ if(!$p || !is_readable($p)) return []; $v=@parse_ini_file($p,false,INI_SCANNER_RAW); return is_array($v)?$v:[]; }
    function decode_v($v){ $v=(string)$v; if(strncmp($v,"b64:",4)===0){ $d=base64_decode(substr($v,4),true); if($d===false){fwrite(STDERR,"invalid b64 config value\n"); exit(3);} return $d; } return $v; }
    $cfg=load_ini(getenv("DEFAULT_CONF"));
    $user=load_ini(getenv("USER_CONF"));
    foreach($user as $k=>$v) $cfg[$k]=$v;
    foreach($cfg as $k=>$v){ if(!is_string($k)||!is_scalar($v)) continue; fwrite(STDOUT,$k."\0".decode_v($v)."\0"); }
  ' > "$tmp"; then
    rm -f -- "$tmp"; sp_die "config parse failed: $STORAGE_POLICY_CONF"; return 1
  fi
  while IFS= read -r -d '' key && IFS= read -r -d '' value; do
    sp_config_key_allowed "$key" || continue
    if sp_config_key_decimal_int "$key" && [[ "$value" =~ ^[0-9]+$ ]]; then
      while [[ ${#value} -gt 1 && ${value:0:1} == 0 ]]; do value=${value:1}; done
    fi
    printf -v "$key" '%s' "$value"
  done < "$tmp"
  rm -f -- "$tmp"
}

sp_http_base_url_valid() {
  local url=${1:-}
  [[ -n "$url" ]] || return 1
  URL="$url" "$PHP_BIN" -r '
    $u=getenv("URL");
    if ($u===false || $u==="" || preg_match("/[\\x00-\\x20\\x7f]/",$u) || str_contains($u,"\\\\")) exit(1);
    $p=@parse_url($u); if(!is_array($p)) exit(1);
    $scheme=strtolower((string)($p["scheme"]??""));
    if(!in_array($scheme,["http","https"],true) || empty($p["host"])) exit(1);
    foreach(["user","pass","query","fragment"] as $k) if(array_key_exists($k,$p)) exit(1);
    if(isset($p["port"]) && ((int)$p["port"]<1 || (int)$p["port"]>65535)) exit(1);
    $path=(string)($p["path"]??"");
    foreach(explode("/",$path) as $seg){
      $d=rawurldecode($seg);
      if($d==="." || $d===".." || preg_match("/[\\x00-\\x1f\\x7f]/",$d) || str_contains($d,"\\\\")) exit(1);
    }
    exit(0);
  ' >/dev/null 2>&1
}

sp_private_dir(){ local d=${1:?directory required}; mkdir -p -- "$d" || return 1; chmod 0700 -- "$d" 2>/dev/null || return 1; }
sp_require_cmd(){ command -v "$1" >/dev/null 2>&1 || { sp_die "required command not found: $1"; return 1; }; }
sp_bool_yes(){ case "${1:-}" in yes|true|1|on) return 0;; *) return 1;; esac; }
# True when another process holds the flock on FILE.
sp_lock_busy(){
  local f=${1:?lock file required} fd
  [[ -e "$f" ]] || return 1
  exec {fd}>>"$f" || return 1
  if flock -n "$fd"; then flock -u "$fd"; exec {fd}>&-; return 1; fi
  exec {fd}>&-
  return 0
}
# Last thing a policy did, for the status views: STATE_DIR/last-action-<area>
# holds "epoch<TAB>ok|fail<TAB>text" (flash; written once per real action).
sp_record_action(){
  local area=${1:?area} ok=${2:?ok} text=${3:-} dir tmp
  dir=${STATE_DIR:-/boot/config/plugins/storage.policy/state}
  mkdir -p -- "$dir" 2>/dev/null || return 0
  tmp="$dir/last-action-$area.tmp.$$"
  printf '%s\t%s\t%s\n' "$(date +%s)" "$ok" "${text//$'\n'/ }" > "$tmp" 2>/dev/null && mv -f -- "$tmp" "$dir/last-action-$area" 2>/dev/null || rm -f -- "$tmp"
}
