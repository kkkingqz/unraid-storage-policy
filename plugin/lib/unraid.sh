#!/bin/bash
set -o pipefail
UNRAID_DISKS_INI=${UNRAID_DISKS_INI:-}
UNRAID_DISKS_INI_PRIMARY=${UNRAID_DISKS_INI_PRIMARY:-/usr/local/emhttp/state/disks.ini}
UNRAID_DISKS_INI_FALLBACK=${UNRAID_DISKS_INI_FALLBACK:-/var/local/emhttp/disks.ini}
MOVER_PID_FILE=${MOVER_PID_FILE:-/var/run/mover.pid}
MOVER_CANDIDATES=${MOVER_CANDIDATES:-/usr/local/sbin/mover:/usr/local/bin/mover}
# Installed = registered with the plugin manager or unpacked; an uninstalled plugin
# leaves its /boot/config/plugins/<name> directory behind.
MOVER_TUNING_PLUGIN_PATHS=${MOVER_TUNING_PLUGIN_PATHS:-/var/log/plugins/ca.mover.tuning.plg:/usr/local/emhttp/plugins/ca.mover.tuning}
UNRAID_SHARE_GLOBAL_CFG=${UNRAID_SHARE_GLOBAL_CFG:-/boot/config/share.cfg}
UNRAID_CRON_ROOT=${UNRAID_CRON_ROOT:-/etc/cron.d/root}
UNRAID_VAR_INI=${UNRAID_VAR_INI:-}
UNRAID_VAR_INI_PRIMARY=${UNRAID_VAR_INI_PRIMARY:-/var/local/emhttp/var.ini}
UNRAID_VAR_INI_FALLBACK=${UNRAID_VAR_INI_FALLBACK:-/usr/local/emhttp/state/var.ini}
PHP_BIN=${PHP_BIN:-php}

unraid_disks_ini_path() {
  if [[ -n "$UNRAID_DISKS_INI" && -r "$UNRAID_DISKS_INI" ]]; then printf '%s\n' "$UNRAID_DISKS_INI"; return 0; fi
  if [[ -r "$UNRAID_DISKS_INI_PRIMARY" ]]; then printf '%s\n' "$UNRAID_DISKS_INI_PRIMARY"; return 0; fi
  if [[ -r "$UNRAID_DISKS_INI_FALLBACK" ]]; then printf '%s\n' "$UNRAID_DISKS_INI_FALLBACK"; return 0; fi
  return 1
}

unraid_pool_usage_percent() {
  local pool=${1:-} ini
  [[ -n "$pool" ]] || return 2
  ini=$(unraid_disks_ini_path) || return 1
  DISKS_INI="$ini" POOL="$pool" "$PHP_BIN" -r '
    $d=@parse_ini_file(getenv("DISKS_INI"),true,INI_SCANNER_RAW);
    $p=getenv("POOL");
    if(!is_array($d)) exit(2);
    // Exact pool name first, then a unique case-insensitive match (Unraid
    // names pools in lower case; "SSD" in the settings means "ssd").
    $r=null; $ci=[];
    foreach($d as $section=>$row){
      if(!is_array($row)) continue;
      $sectionName=trim((string)$section,"\"\x27 ");
      $name=trim((string)($row["name"]??""),"\"\x27 ");
      if($name==="") $name=$sectionName;
      if($name===$p){ $r=$row; break; }
      if(strcasecmp($name,$p)===0) $ci[]=$row;
    }
    if($r===null && count($ci)===1) $r=$ci[0];
    if(!is_array($r)) exit(2);
    $size=(float)trim((string)($r["fsSize"]??""),"\"\x27 ");
    if($size<=0) exit(3);
    $freeRaw=trim((string)($r["fsFree"]??""),"\"\x27 ");
    if($freeRaw!=="" && is_numeric($freeRaw)) {
      $free=(float)$freeRaw;
      $pct=(int)floor((($size-$free)*100)/$size);
    } else {
      $usedRaw=trim((string)($r["fsUsed"]??""),"\"\x27 ");
      if($usedRaw==="" || !is_numeric($usedRaw)) exit(4);
      $pct=(int)floor(((float)$usedRaw*100)/$size);
    }
    if($pct<0)$pct=0; if($pct>100)$pct=100;
    echo $pct,"\n";
  '
}

mover_is_running() {
  [[ -s "$MOVER_PID_FILE" ]] || return 1
  local pid cmdline
  read -r pid < "$MOVER_PID_FILE" || return 1
  [[ "$pid" =~ ^[0-9]+$ && "$pid" -gt 0 ]] || return 1
  [[ -r "/proc/$pid/cmdline" ]] || return 1
  cmdline=$(tr '\0' ' ' < "/proc/$pid/cmdline" 2>/dev/null) || return 1
  [[ "$cmdline" =~ (^|[[:space:]])([^[:space:]]*/)?mover([[:space:]]|$) ]]
}


# Value of shareMoverSchedule; fails when share.cfg or the key is missing (Unraid
# then uses its default daily schedule).
unraid_mover_schedule_value() {
  local cfg=${UNRAID_SHARE_GLOBAL_CFG:-/boot/config/share.cfg}
  [[ -r "$cfg" ]] || return 1
  SHARE_GLOBAL_CFG="$cfg" "$PHP_BIN" -r '
    $v=@parse_ini_file(getenv("SHARE_GLOBAL_CFG"),false,INI_SCANNER_RAW);
    if(!is_array($v)) exit(2);
    if(!array_key_exists("shareMoverSchedule",$v)) exit(3);
    echo trim((string)$v["shareMoverSchedule"],"\"\x27 "),"\n";
  '
}

# Active mover line in the effective root crontab (native mover or Mover Tuning).
unraid_mover_cron_line() {
  [[ -r "$UNRAID_CRON_ROOT" ]] || return 2
  grep -E '^[[:space:]]*[^#[:space:]].*(^|[[:space:]/])(mover|age_mover)([[:space:]]|$)' "$UNRAID_CRON_ROOT" | head -n1 | grep .
}

# Prints "disabled" or "enabled"; fails when the state cannot be determined. The
# effective crontab is authoritative; share.cfg is the fallback.
unraid_mover_schedule_state() {
  local schedule
  if [[ -r "$UNRAID_CRON_ROOT" ]]; then
    if unraid_mover_cron_line >/dev/null; then echo enabled; else echo disabled; fi
    return 0
  fi
  schedule=$(unraid_mover_schedule_value 2>/dev/null) || return 1
  if [[ -z "$schedule" ]]; then echo disabled; else echo enabled; fi
}

unraid_mover_schedule_disabled() {
  [[ "$(unraid_mover_schedule_state)" == disabled ]]
}

unraid_var_ini_path() {
  if [[ -n "$UNRAID_VAR_INI" && -r "$UNRAID_VAR_INI" ]]; then printf '%s\n' "$UNRAID_VAR_INI"; return 0; fi
  if [[ -r "$UNRAID_VAR_INI_PRIMARY" ]]; then printf '%s\n' "$UNRAID_VAR_INI_PRIMARY"; return 0; fi
  if [[ -r "$UNRAID_VAR_INI_FALLBACK" ]]; then printf '%s\n' "$UNRAID_VAR_INI_FALLBACK"; return 0; fi
  return 1
}

# Pools and array disks are mounted only while the array is started.
unraid_array_started() {
  local ini
  ini=$(unraid_var_ini_path) || return 1
  grep -Eq '^mdState="?STARTED"?[[:space:]]*$' "$ini"
}

mover_tuning_is_installed() {
  local oldifs=$IFS p
  IFS=':'
  for p in $MOVER_TUNING_PLUGIN_PATHS; do
    if [[ -e "$p" ]]; then IFS=$oldifs; return 0; fi
  done
  IFS=$oldifs
  return 1
}

unraid_find_mover() {
  if [[ -n "${MOVER_BIN:-}" && -x "$MOVER_BIN" ]]; then printf '%s\n' "$MOVER_BIN"; return 0; fi
  local oldifs=$IFS candidate
  IFS=':'
  for candidate in $MOVER_CANDIDATES; do
    if [[ -x "$candidate" ]]; then printf '%s\n' "$candidate"; IFS=$oldifs; return 0; fi
  done
  IFS=$oldifs
  return 1
}

# True when an assigned ARRAY disk (data or parity) is spinning according to
# Unraid's cached state. Empty slots (no device, status DISK_NP*: e.g. parity2 on
# a single-parity array) always report spundown="0" and are ignored.
array_is_active_cached() {
  local ini
  ini=$(unraid_disks_ini_path) || return 1
  DISKS_INI="$ini" "$PHP_BIN" -r '
    $d=@parse_ini_file(getenv("DISKS_INI"),true,INI_SCANNER_RAW);
    if(!is_array($d)) exit(1);
    $f=fn($row,$k,$def="")=>trim((string)($row[$k]??$def),"\"\x27 ");
    foreach($d as $row){
      if(!is_array($row)) continue;
      $type=$f($row,"type");
      if($type!=="Data" && $type!=="Parity") continue;
      if((array_key_exists("device",$row) && $f($row,"device")==="") || str_starts_with($f($row,"status"),"DISK_NP")) continue;
      if($f($row,"spundown","1")!=="1") exit(0);
    }
    exit(1);
  '
}

# True when the named disk slot (e.g. disk6) is spun down per Unraid's cached
# state. Fails when the state is unknown.
unraid_disk_spun_down() {
  local name=${1:-} ini
  [[ -n "$name" ]] || return 2
  ini=$(unraid_disks_ini_path) || return 2
  DISKS_INI="$ini" DISK_NAME="$name" "$PHP_BIN" -r '
    $d=@parse_ini_file(getenv("DISKS_INI"),true,INI_SCANNER_RAW);
    if(!is_array($d)) exit(2);
    $n=getenv("DISK_NAME");
    foreach($d as $section=>$row){
      if(!is_array($row)) continue;
      $name=trim((string)($row["name"]??""),"\"\x27 "); if($name==="") $name=trim((string)$section,"\"\x27 ");
      if($name===$n) exit(trim((string)($row["spundown"]??""),"\"\x27 ")==="1"?0:1);
    }
    exit(2);
  '
}

unraid_torrent_root_valid() {
  local root=${1:-} mnt_root=${2:-${UNRAID_MNT_ROOT:-/mnt}} pool=${3:-${TORRENT_POOL:-}}
  local real_root real_pool
  [[ -n "$root" && -n "$pool" && "$pool" =~ ^[A-Za-z0-9._-]+$ ]] || return 1
  mnt_root=${mnt_root%/}
  [[ -d "$root" ]] || return 1
  real_root=$(readlink -f -- "$root") || return 1
  real_pool=$(readlink -f -- "$mnt_root/$pool" 2>/dev/null) || return 1
  [[ "$real_root" == "$real_pool/"* && "$real_root" != "$real_pool" ]]
}

unraid_path_has_no_symlink_components() {
  local path=${1:-} mount=${2:-} rel cur comp real_mount real_cur
  local -a components=()
  mount=${mount%/}
  [[ -n "$path" && -n "$mount" && "$path" == "$mount/"* && -d "$mount" && ! -L "$mount" ]] || return 1
  real_mount=$(readlink -f -- "$mount") || return 1
  rel=${path#"$mount/"}
  IFS='/' read -r -a components <<< "$rel"
  cur=$mount
  for comp in "${components[@]}"; do
    [[ -n "$comp" && "$comp" != "." && "$comp" != ".." ]] || return 1
    cur="$cur/$comp"
    [[ ! -L "$cur" ]] || return 1
    if [[ -e "$cur" ]]; then
      real_cur=$(readlink -f -- "$cur") || return 1
      [[ "$real_cur" == "$real_mount/"* ]] || return 1
    fi
  done
  return 0
}

unraid_user_path_is_array_only() {
  local path=${1:-} user_mount share_cfg_dir rel share cfg mode
  user_mount=${UNRAID_USER_MOUNT:-/mnt/user}
  share_cfg_dir=${UNRAID_SHARE_CONFIG_DIR:-/boot/config/shares}
  user_mount=${user_mount%/}
  [[ -n "$path" && "$path" == "$user_mount/"* ]] || return 1
  unraid_path_has_no_symlink_components "$path" "$user_mount" || return 1
  rel=${path#"$user_mount/"}
  share=${rel%%/*}
  [[ -n "$share" && "$share" =~ ^[^/]+$ && "$share" != "." && "$share" != ".." ]] || return 1
  cfg="$share_cfg_dir/$share.cfg"
  [[ -r "$cfg" ]] || return 1
  mode=$(SHARE_CFG="$cfg" "$PHP_BIN" -r '
    $v=@parse_ini_file(getenv("SHARE_CFG"),false,INI_SCANNER_RAW);
    if(!is_array($v) || !array_key_exists("shareUseCache",$v)) exit(2);
    echo strtolower(trim((string)$v["shareUseCache"],"\"\x27 "));
  ' 2>/dev/null) || return 1
  [[ "$mode" == "no" ]]
}


unraid_array_data_disk_for_path() {
  local path=${1:-} mnt_root=${UNRAID_MNT_ROOT:-/mnt} rel disk ini
  mnt_root=${mnt_root%/}
  [[ -n "$path" && "$path" == "$mnt_root/"* ]] || return 1
  rel=${path#"$mnt_root/"}
  disk=${rel%%/*}
  [[ "$disk" =~ ^disk[1-9][0-9]*$ && "$rel" == */* ]] || return 1
  [[ "$path" != "$mnt_root/$disk" && "$path" == "$mnt_root/$disk/"* ]] || return 1
  ini=$(unraid_disks_ini_path) || return 1
  DISKS_INI="$ini" DISK_NAME="$disk" "$PHP_BIN" -r '
    $d=@parse_ini_file(getenv("DISKS_INI"),true,INI_SCANNER_RAW);
    $n=getenv("DISK_NAME");
    if(!is_array($d)) exit(1);
    foreach($d as $section=>$row){
      if(!is_array($row)) continue;
      $sectionName=trim((string)$section,"\"\x27 ");
      $name=trim((string)($row["name"]??""),"\"\x27 ");
      if($name==="") $name=$sectionName;
      $type=trim((string)($row["type"]??""),"\"\x27 ");
      if($name===$n) exit($type==="Data" ? 0 : 1);
    }
    exit(1);
  ' >/dev/null 2>&1 || return 1
  printf '%s\n' "$disk"
}
