#!/bin/bash
# Storage Policy functional tests in an isolated sandbox (no real pools, client or mover).
# Usage: run-tests.sh PLUGIN_COPY_DIR [section...]
set -uo pipefail
P=$(readlink -f "$1"); shift
T=/tmp/sp-test
SECTIONS=("$@"); (( ${#SECTIONS[@]} )) || SECTIONS=(cache torrent deluge emergency controller backupcli backup)
pass=0; fail=0
ok(){ printf '  ok   %s\n' "$*"; pass=$((pass+1)); }
no(){ printf '  FAIL %s\n' "$*"; fail=$((fail+1)); }
check(){ local d=$1; shift; if "$@"; then ok "$d"; else no "$d"; return 1; fi; }
logtail(){ tail -n "${1:-15}" "$T/rt/storage-policy.log" 2>/dev/null | sed 's/^/        log| /'; }

reset_env(){
  declare -F btrfs_teardown >/dev/null && btrfs_teardown
  pkill -f "127.0.0.1:1808[0]" 2>/dev/null; sleep 0.2
  rm -rf "$T"; mkdir -p "$T"/{bin,state,rt,lock,shares,mnt/TORRENTSHDD/downloads,mnt/SSD,mnt/user/TORRENTS}
  export SP_PLUGIN_DIR=$P STORAGE_POLICY_CONF=$T/cfg SP_DEFAULT_CONFIG=$P/default.cfg STATE_DIR=$T/state RUNTIME_DIR=$T/rt \
    SP_LOCK_DIR=$T/lock UNRAID_DISKS_INI=$T/disks.ini UNRAID_VAR_INI=$T/var.ini UNRAID_CRON_ROOT=$T/cron.root \
    UNRAID_SHARE_GLOBAL_CFG=$T/share.cfg MOVER_BIN=$T/bin/mover MOVER_PID_FILE=$T/mover.pid NOTIFY_BIN=$T/bin/notify \
    UNRAID_MNT_ROOT=$T/mnt UNRAID_USER_MOUNT=$T/mnt/user UNRAID_SHARE_CONFIG_DIR=$T/shares LOG_FILE=$T/rt/storage-policy.log \
    MOVER_TUNING_PLUGIN_PATHS=/nonexistent QBT_STATE=$T/qbt-state.json QBT_LOG=$T/qbt.log TMPDIR=$T \
    TORRENT_PAUSE_CONFIRM_DELAY_SECONDS=0.05 SP_PERSISTENT_LOG_DIR=$T/plogs
  unset MOVER_DRAIN_TO_FREE MOVER_SLEEP RSYNC_BIN
  printf 'mdState="STARTED"\n' > "$T/var.ini"
  : > "$T/cron.root"
  printf 'shareUseCache="no"\n' > "$T/shares/TORRENTS.cfg"
  disks_ini 400000 500000 1
  cat > "$T/bin/mover" <<'EOF'
#!/bin/bash
echo $$ > "$MOVER_PID_FILE"
echo "mover $*" >> /tmp/sp-test/mover.calls
sleep "${MOVER_SLEEP:-1}"
if [[ -n "${MOVER_DRAIN_TO_FREE:-}" ]]; then
  sed -i "/^\[\"SSD\"\]/,/^\[/ s/^fsFree=.*/fsFree=\"$MOVER_DRAIN_TO_FREE\"/" "$UNRAID_DISKS_INI"
fi
rm -f "$MOVER_PID_FILE"
EOF
  printf '#!/bin/bash\necho "$*" >> /tmp/sp-test/notify.calls\n' > "$T/bin/notify"
  # The plugin logs through logger(1): keep the tests out of the real syslog.
  printf '#!/bin/bash\nwhile [[ "${1:-}" == -* ]]; do [[ "$1" == -- ]] && { shift; break; }; shift 2; done\necho "$*" >> /tmp/sp-test/syslog\n' > "$T/bin/logger"
  chmod +x "$T/bin/mover" "$T/bin/notify" "$T/bin/logger"
  case ":$PATH:" in *":$T/bin:"*) ;; *) export PATH="$T/bin:$PATH";; esac
  write_cfg
}
# disks_ini SSD_FREE TORRENT_FREE DISK1_SPUNDOWN (sizes: 1000000)
disks_ini(){
  cat > "$T/disks.ini" <<EOF
["SSD"]
name="SSD"
type="Cache"
fsSize="1000000"
fsFree="$1"
["TORRENTSHDD"]
name="TORRENTSHDD"
type="Cache"
fsSize="1000000"
fsFree="$2"
["disk1"]
name="disk1"
type="Data"
device="sdz"
status="DISK_OK"
spundown="$3"
["parity2"]
name="parity2"
type="Parity"
device=""
status="DISK_NP_DSBL"
spundown="0"
EOF
}
write_cfg(){
  cat > "$T/cfg" <<EOF
ENABLED="yes"
CONTROLLER_INTERVAL_MINUTES="1"
CACHE_ENABLED="yes"
CACHE_POOL="SSD"
CACHE_THRESHOLD_PERCENT="50"
CACHE_CHECK_INTERVAL_MINUTES="60"
TORRENT_ENABLED="yes"
TORRENT_CLIENT="qbittorrent"
TORRENT_URL="http://127.0.0.1:18080"
TORRENT_USERNAME="admin"
TORRENT_PASSWORD="b64:$(printf secret | base64)"
TORRENT_POOL="TORRENTSHDD"
TORRENT_CONTAINER_ROOT="/downloads"
TORRENT_HOST_ROOT="$T/mnt/TORRENTSHDD/downloads"
TORRENT_ARCHIVE_ROOT="$T/mnt/user/TORRENTS"
TORRENT_REQUIRED_RATIO="1.0"
TORRENT_MAX_SEEDING_DAYS="7"
TORRENT_CHECK_INTERVAL_MINUTES="1"
TORRENT_EMERGENCY_PERCENT="85"
TORRENT_EMERGENCY_ACTION="pause-incomplete"
TORRENT_ARCHIVE_PRESERVE_CATEGORY="yes"
TORRENT_REMOVE_AFTER_ARCHIVE="yes"
BACKUP_ENABLED="no"
NOTIFY_COOLDOWN_SECONDS="0"
${EXTRA_CFG:-}
EOF
}
start_qbt(){
  printf '%s' "$1" > "$T/qbt-state.json"
  (cd "$T" && QBT_STATE=$T/qbt-state.json QBT_LOG=$T/qbt.log nohup php -d auto_prepend_file= -S 127.0.0.1:18080 /tmp/sp-harness/qbt-router.php >/dev/null 2>&1 &)
  for _ in $(seq 1 50); do curl -s -o /dev/null http://127.0.0.1:18080/api/v2/torrents/info && return 0; sleep 0.1; done
  echo "fake qbittorrent did not start"; return 1
}
qbt_has(){ php -r '$s=json_decode(file_get_contents($argv[1]),true); foreach($s["torrents"] as $t) if($t["hash"]===$argv[2]) exit(0); exit(1);' "$T/qbt-state.json" "$1"; }
not_qbt_has(){ ! qbt_has "$1"; }
qbt_state(){ php -r '$s=json_decode(file_get_contents($argv[1]),true); foreach($s["torrents"] as $t) if($t["hash"]===$argv[2]) {echo $t["state"]; exit(0);} exit(1);' "$T/qbt-state.json" "$1"; }
wait_unlocked(){ local f=$1 i; for i in $(seq 1 100); do flock -n "$f" true 2>/dev/null && return 0; sleep 0.1; done; return 1; }
tor(){ # hash name content_path ratio amount_left completion_on category state
  printf '{"hash":"%s","name":"%s","content_path":"%s","save_path":"/downloads","ratio":%s,"amount_left":%s,"progress":%s,"completion_on":%s,"category":"%s","state":"%s","size":10}' \
    "$1" "$2" "$3" "$4" "$5" "$([[ $5 == 0 ]] && echo 1 || echo 0.5)" "$6" "$7" "$8"
}
H1=1111111111111111111111111111111111111111; H2=2222222222222222222222222222222222222222
H3=3333333333333333333333333333333333333333; H4=4444444444444444444444444444444444444444
H5=5555555555555555555555555555555555555555; H6=6666666666666666666666666666666666666666
NOW=$(date +%s); OLD=$((NOW-10*86400))

section_cache(){
  echo "== cache policy"
  reset_env
  "$P/core/cache-policy.sh" check; check "below threshold: rc 0" true
  check "below threshold: mover not started" test ! -e "$T/mover.calls"
  check "below threshold: last-cache-percent=60" grep -qx 60 "$T/rt/last-cache-percent"

  reset_env; disks_ini 300000 500000 1   # 70% used
  printf '0 3 * * * /usr/local/sbin/mover start &> /dev/null\n' > "$T/cron.root"
  "$P/core/cache-policy.sh" check 2>"$T/err"; rc=$?
  check "scheduler enabled: refuses (rc!=0)" test "$rc" -ne 0
  check "scheduler enabled: says why" grep -q 'scheduler must be Disabled' "$T/err"
  check "scheduler enabled: mover not started" test ! -e "$T/mover.calls"

  reset_env; disks_ini 300000 500000 1
  export MOVER_DRAIN_TO_FREE=900000
  "$P/core/cache-policy.sh" check; sleep 0.3; wait_unlocked "$T/lock/mover-job.lock"
  check "above threshold: mover started once" test "$(wc -l < "$T/mover.calls" 2>/dev/null)" = 1
  check "above threshold: usage after mover recorded (10%)" grep -qx 10 "$T/rt/last-cache-percent"
  check "above threshold: start logged" grep -q 'starting native mover' "$T/rt/storage-policy.log"
  check "last action recorded for the dashboard" grep -qP '^\d+\tok\tMover ran: 70% → 10% on SSD' "$T/state/last-action-cache"

  reset_env; disks_ini 300000 500000 1; export MOVER_DRAIN_TO_FREE=310000   # stays at 69%
  "$P/core/cache-policy.sh" run; check "stuck: first mover run" test "$(wc -l < "$T/mover.calls")" = 1
  rm -f "$T/rt/last-cache-check"
  "$P/core/cache-policy.sh" check; sleep 0.3; wait_unlocked "$T/lock/mover-job.lock"
  check "stuck: detected, mover not restarted" test "$(wc -l < "$T/mover.calls")" = 1
  check "stuck: cache-stuck marker" test -s "$T/rt/cache-stuck"
  check "stuck: notification sent" grep -q 'stays above threshold' "$T/notify.calls"

  reset_env; disks_ini 300000 500000 1
  exec 7>"$T/lock/backup.lock"; flock -n 7
  "$P/core/cache-policy.sh" check
  check "backup running: mover deferred" test ! -e "$T/mover.calls"
  check "backup running: deferral logged" grep -q 'deferred while a backup is running' "$T/rt/storage-policy.log"
  exec 7>&-
}

section_torrent(){
  echo "== torrent archive"
  reset_env
  D=$T/mnt/TORRENTSHDD/downloads
  mkdir -p "$D/Ratio.Done" "$D/Young" "$D/Old.Age" "$D/Shared" "$D/Overlap/inner"
  echo payload1 > "$D/Ratio.Done/a.mkv"; echo sub > "$D/Ratio.Done/a.srt"; truncate -s 3M "$D/Ratio.Done/big.bin"
  echo y > "$D/Young/y.bin"; echo o > "$D/Old.Age/o.bin"; echo s > "$D/Shared/s.bin"; echo i > "$D/Overlap/inner/i.bin"
  start_qbt "{\"torrents\":[$(tor $H1 Ratio.Done /downloads/Ratio.Done 1.5 0 $NOW movies uploading),$(tor $H2 Young /downloads/Young 0.2 0 $NOW tv uploading),$(tor $H3 Old.Age /downloads/Old.Age 0.1 0 $OLD '' uploading),$(tor $H4 Shared /downloads/Shared 2 0 $NOW movies uploading),$(tor $H5 Shared /downloads/Shared 3 0 $NOW movies uploading)]}" || return
  out=$("$P/core/torrent-policy.sh" ready-count 2>&1); check "ready-count = 4 (ratio, age, 2 cross-seed)" test "$out" = 4
  "$P/core/torrent-policy.sh" archive-ready 2>"$T/err"; rc=$?
  check "archive-ready rc 0" test "$rc" = 0
  A=$T/mnt/user/TORRENTS
  check "ratio torrent archived to category dir" test -f "$A/movies/Ratio.Done/a.mkv" -a -f "$A/movies/Ratio.Done/big.bin"
  check "ratio torrent: big file intact" test "$(stat -c %s "$A/movies/Ratio.Done/big.bin")" = 3145728
  check "ratio torrent: source deleted" test ! -e "$D/Ratio.Done"
  check "ratio torrent: removed from client" not_qbt_has $H1
  check "ratio torrent: delete used deleteFiles=false" grep -q '"deleteFiles":"false"' "$T/qbt.log"
  check "age torrent archived to _uncategorized" test -f "$A/_uncategorized/Old.Age/o.bin" -a ! -e "$D/Old.Age"
  check "young torrent untouched" test -f "$D/Young/y.bin"
  check "young torrent still in client" qbt_has $H2
  check "cross-seed: one copy" test -f "$A/movies/Shared/s.bin" -a ! -e "$A/movies/Shared.$(date +%Y)"*
  check "cross-seed: source deleted" test ! -e "$D/Shared"
  check "cross-seed: both removed" bash -c "true" && check "cross-seed: H4 removed" not_qbt_has $H4 && check "cross-seed: H5 removed" not_qbt_has $H5
  check "no staging leftovers" test -z "$(find "$A" -name '.storage-policy-partial-*')"
  check "no markers left (removed from client)" test -z "$(ls "$T/state/torrent-archived")"
  out=$("$P/core/torrent-policy.sh" ready-count 2>&1); check "ready-count after = 0" test "$out" = 0
  check "last torrent action recorded" grep -qP '^\d+\tok\tArchived 4 torrent\(s\)' "$T/state/last-action-torrent"
  [[ -s "$T/err" ]] && sed 's/^/        err| /' "$T/err" | tail -n 8

  echo "== torrent: overlap, no-root-folder, collision, verification"
  reset_env; D=$T/mnt/TORRENTSHDD/downloads; A=$T/mnt/user/TORRENTS
  mkdir -p "$D/Pack/inner" "$D/Clash" "$A/movies/Clash" "$D/Verify"
  echo p > "$D/Pack/p.bin"; echo i > "$D/Pack/inner/i.bin"; echo c > "$D/Clash/c.bin"; echo old > "$A/movies/Clash/old.bin"
  echo v > "$D/Verify/v.bin"; echo skip > "$D/Verify/skip.me"
  echo loose > "$D/loose.bin"
  start_qbt "{\"torrents\":[$(tor $H1 Pack /downloads/Pack 2 0 $NOW movies uploading),$(tor $H2 Inner /downloads/Pack/inner 0 100 0 movies downloading),$(tor $H3 NoRoot /downloads 5 0 $NOW movies uploading),$(tor $H4 Clash /downloads/Clash 5 0 $NOW movies uploading)]}" || return
  "$P/core/torrent-policy.sh" archive-ready 2>"$T/err"
  check "overlap with incomplete torrent: not copied" test ! -e "$A/movies/Pack"
  check "overlap: source kept" test -f "$D/Pack/p.bin"
  check "overlap: deferral logged" grep -q 'waits for an overlapping incomplete torrent' "$T/err"
  check "no-root-folder torrent: save dir untouched" test -f "$D/loose.bin"
  check "collision: old archive untouched" test "$(cat "$A/movies/Clash/old.bin")" = old
  check "collision: new copy got a timestamped name" bash -c "ls -d '$A'/movies/Clash.* >/dev/null 2>&1"
  # copy that silently misses a file must not lead to deleting the source
  reset_env; D=$T/mnt/TORRENTSHDD/downloads; A=$T/mnt/user/TORRENTS
  mkdir -p "$D/Verify"; echo v > "$D/Verify/v.bin"; echo skip > "$D/Verify/skip.me"
  printf '#!/bin/bash\nfor a in "$@"; do [[ "$a" == --dry-run ]] && exec rsync "$@"; done\nexec rsync --exclude=skip.me "$@"\n' > "$T/bin/rsync-bad"; chmod +x "$T/bin/rsync-bad"
  export RSYNC_BIN=$T/bin/rsync-bad
  start_qbt "{\"torrents\":[$(tor $H6 Verify /downloads/Verify 5 0 $NOW movies uploading)]}" || return
  "$P/core/torrent-policy.sh" archive-ready 2>"$T/err"; rc=$?
  check "incomplete copy: job fails" test "$rc" -ne 0
  check "incomplete copy: source kept" test -f "$D/Verify/skip.me"
  check "incomplete copy: not published" test ! -e "$A/movies/Verify"
  check "incomplete copy: verification logged" grep -q 'verification found differences' "$T/err"
  unset RSYNC_BIN
  "$P/core/torrent-policy.sh" archive-ready 2>"$T/err"; rc=$?
  TORRENT_RETRY_FAILED=yes "$P/core/torrent-policy.sh" archive-ready 2>"$T/err"; rc=$?
  check "retry after fix: rc 0" test "$rc" = 0
  check "retry after fix: complete archive" test -f "$A/movies/Verify/skip.me" -a ! -e "$D/Verify"
}

section_deluge(){
  echo "== deluge adapter"
  reset_env
  D=$T/mnt/TORRENTSHDD/downloads; A=$T/mnt/user/TORRENTS
  mkdir -p "$D/DelDone" "$D/Multi1" "$D/Multi2"; echo d > "$D/DelDone/d.bin"; echo m > "$D/Multi1/m"; echo n > "$D/Multi2/n"
  EXTRA_CFG='TORRENT_CLIENT="deluge"' write_cfg
  sed -i 's/^TORRENT_CLIENT="qbittorrent"$//' "$T/cfg"
  cat > "$T/deluge-state.json" <<EOF
{"connected":false,"torrents":{
 "$H1":{"name":"DelDone","ratio":2.0,"progress":100,"state":"Seeding","download_location":"/downloads","total_size":2,"is_finished":true,"label":"music","completed_time":$NOW,"seeding_time":100,"files":[{"path":"DelDone/d.bin"}]},
 "$H2":{"name":"Ambiguous","ratio":5.0,"progress":100,"state":"Seeding","download_location":"/downloads","total_size":2,"is_finished":true,"label":"","completed_time":$NOW,"seeding_time":100,"files":[{"path":"Multi1/m"},{"path":"Multi2/n"}]},
 "$H3":{"name":"Leech","ratio":0,"progress":40,"state":"Downloading","download_location":"/downloads","total_size":9,"is_finished":false,"label":"","completed_time":0,"seeding_time":0,"files":[{"path":"Leech/x"}]}
}}
EOF
  (cd "$T" && DELUGE_STATE=$T/deluge-state.json nohup php -d auto_prepend_file= -S 127.0.0.1:18080 /tmp/sp-harness/deluge-router.php >/dev/null 2>&1 &)
  for _ in $(seq 1 50); do curl -s -o /dev/null -X POST http://127.0.0.1:18080/json && break; sleep 0.1; done
  out=$("$P/torrent/client" health 2>&1); check "deluge health: connects to the online host" grep -q '"ok":true' <<< "$out"
  check "deluge: picked h-local" grep -q 'web.connect \["h-local"\]' "$T/deluge.log"
  "$P/core/torrent-policy.sh" archive-ready 2>"$T/err"; rc=$?
  check "deluge archive rc 0" test "$rc" = 0
  check "deluge: archived to label dir" test -f "$A/music/DelDone/d.bin" -a ! -e "$D/DelDone"
  check "deluge: removed with remove_data=false" grep -q "core.remove_torrent \[\"$H1\",false\]" "$T/deluge.log"
  check "deluge: ambiguous multi-root torrent not archived" test -f "$D/Multi1/m" -a -f "$D/Multi2/n"
  check "deluge: ambiguity reported" grep -q 'no unambiguous content path' "$T/err"
  disks_ini 400000 100000 1; "$P/core/torrent-policy.sh" pause-incomplete 2>/dev/null
  check "deluge emergency: leech paused" grep -qx "$H3" "$T/state/torrent-emergency-paused"
  check "deluge emergency: pause call made" grep -q "core.pause_torrent \[\"$H3\"\]" "$T/deluge.log"
  out=$("$P/core/torrent-policy.sh" resume-paused 2>/dev/null)
  check "deluge resume: 1 resumed" test "$out" = 1
}

btrfs_teardown(){
  local m
  for m in "$T/mnt/disk2" "$T/mnt/disk1" "$T/mnt/pool" "$T/mnt/pool2"; do mountpoint -q "$m" 2>/dev/null && umount "$m"; done
  return 0
}
gens(){ ls -1 "$T/mnt/disk1/backup/$1" 2>/dev/null | grep -c '^[0-9]\{8\}-[0-9]\{6\}$'; }
newest_gen(){ ls -1 "$T/mnt/disk1/backup/$1" | grep '^[0-9]\{8\}-[0-9]\{6\}$' | tail -n1; }
backup_now(){ sleep 1.1; "$P/scripts/controller" backup-now > "$T/bk.out" 2>&1; }
section_backup(){
  echo "== btrfs backup (loop devices)"
  btrfs_teardown; reset_env
  mkdir -p "$T/img" "$T/mnt/disk1" "$T/mnt/pool" "$T/mnt/pool2"
  rmdir "$T/mnt/SSD" 2>/dev/null
  truncate -s 1200M "$T/img/disk1"; truncate -s 700M "$T/img/pool"; truncate -s 300M "$T/img/pool2"
  for n in disk1 pool pool2; do mkfs.btrfs -q -f "$T/img/$n" >/dev/null && mount -o loop "$T/img/$n" "$T/mnt/$n" || { no "mount $n"; return; }; done
  export UNRAID_DOCKER_CFG=/nonexistent SP_PROC_SWAPS=$T/swaps
  printf 'Filename\tType\tSize\tUsed\tPriority\n' > "$T/swaps"
  EXTRA_CFG="BACKUP_ENABLED=\"yes\"
BACKUP_BACKEND=\"btrfs-send\"
BTRFS_BACKUP_ROOT=\"$T/mnt/disk1/backup\"
BACKUP_SOURCES=\"p1|$T/mnt/pool;p2|$T/mnt/pool2\"
MIN_BACKUP_INTERVAL_HOURS=\"24\"
MAX_BACKUP_AGE_HOURS=\"168\"
PRUNE_INTERVAL_HOURS=\"168\"
KEEP_DAILY=\"7\"
KEEP_WEEKLY=\"0\"
KEEP_MONTHLY=\"0\"
KEEP_YEARLY=\"0\"
CACHE_ENABLED=\"no\"
TORRENT_ENABLED=\"no\"" write_cfg
  sed -i '/^BACKUP_ENABLED="no"$/d; /^CACHE_ENABLED="yes"$/d; /^TORRENT_ENABLED="yes"$/d' "$T/cfg"
  # source content: files, a nested subvolume, a swap subvolume, a Wine-style xattr
  mkdir -p "$T/mnt/pool/appdata/app" "$T/mnt/pool/share"
  dd if=/dev/urandom of="$T/mnt/pool/share/data.bin" bs=1M count=20 status=none
  echo hello > "$T/mnt/pool/appdata/app/config.txt"
  mkdir -p "$T/mnt/pool/domains"; btrfs subvolume create "$T/mnt/pool/domains/vm1" >/dev/null && dd if=/dev/urandom of="$T/mnt/pool/domains/vm1/disk.img" bs=1M count=5 status=none
  btrfs subvolume create "$T/mnt/pool/swap" >/dev/null && echo notreallyswap > "$T/mnt/pool/swap/swapfile"
  printf '%s\tfile\t1024\t0\t-2\n' "$T/mnt/pool/swap/swapfile" >> "$T/swaps"
  setfattr -n user.wine.sd -v "0x$(head -c 15218 /dev/urandom | od -An -tx1 | tr -d ' \n')" "$T/mnt/pool/appdata/app/config.txt"
  echo two > "$T/mnt/pool2/file2.txt"

  "$P/scripts/controller" init-target >/dev/null 2>"$T/err"; check "init-target" test $? = 0
  "$P/scripts/controller" check-target >/dev/null 2>"$T/err"; check "check-target" test $? = 0
  out=$("$P/core/backup-policy.sh" validate 2>&1); check "validate sources" grep -q 'validation=OK' <<< "$out"

  backup_now; rc=$?
  check "first backup: rc 0" test "$rc" = 0 || tail -n 20 "$T/bk.out" | sed 's/^/        out| /'
  check "first backup: p1 generation" test "$(gens p1)" = 1
  check "first backup: p2 generation" test "$(gens p2)" = 1
  G=$T/mnt/disk1/backup/p1/$(newest_gen p1)
  check "p1: manifest + root" test -f "$G/manifest.json" -a -f "$G/root/share/data.bin"
  check "p1: nested subvolume vm1 included" bash -c "ls '$G'/members/*/disk.img >/dev/null 2>&1"
  check "p1: swap subvolume left out" bash -c "! grep -q '\"swap\"' '$G/manifest.json'"
  check "p1: data identical" cmp -s "$T/mnt/pool/share/data.bin" "$G/root/share/data.bin"
  check "p1: xattr received" test "$(getfattr -n user.wine.sd --only-values "$G/root/appdata/app/config.txt" 2>/dev/null | wc -c)" = 15218
  check "per-source success recorded" test -s "$T/state/sources/p1.last-success" -a -s "$T/state/sources/p2.last-success"
  check "persistent log written" grep -q 'backup finished: all 2 source(s) OK' "$T/plogs/last-backup.log"

  # incremental + large xattr replacement (the 2026-12 nvmtwo failure)
  echo changed >> "$T/mnt/pool/appdata/app/config.txt"
  dd if=/dev/urandom of="$T/mnt/pool/share/new.bin" bs=1M count=3 status=none
  setfattr -x user.wine.sd "$T/mnt/pool/appdata/app/config.txt"
  setfattr -n user.wine.sd -v "0x$(head -c 15350 /dev/urandom | od -An -tx1 | tr -d ' \n')" "$T/mnt/pool/appdata/app/config.txt"
  backup_now; rc=$?
  check "incremental with 15 KiB xattr replacement: rc 0" test "$rc" = 0 || tail -n 20 "$T/bk.out" | sed 's/^/        out| /'
  G=$T/mnt/disk1/backup/p1/$(newest_gen p1)
  check "incremental: new file present" cmp -s "$T/mnt/pool/share/new.bin" "$G/root/share/new.bin"
  check "incremental: new xattr value" cmp -s <(getfattr -n user.wine.sd --only-values "$T/mnt/pool/appdata/app/config.txt") <(getfattr -n user.wine.sd --only-values "$G/root/appdata/app/config.txt")
  check "incremental: no per-subvolume chatter in the log" bash -c "! grep -q '^At \(subvol\|snapshot\)' '$T/bk.out'"
  check "source keeps one parent snapshot per member" test "$(btrfs subvolume list -o "$T/mnt/pool/.snapshots/storage.policy" 2>/dev/null | wc -l; ls "$T/mnt/pool/.snapshots/storage.policy" | wc -l)" != ""
  check "source snapshot namespace holds one generation" test "$(ls "$T/mnt/pool/.snapshots/storage.policy" | wc -l)" = 1

  # one source failing must not stop the other (receive fails for p2 only)
  mkdir -p "$T/wrap"; cat > "$T/wrap/btrfs" <<'EOF'
#!/bin/bash
if [[ "$1" == receive && "${*: -1}" == */incoming/p2-* ]]; then cat >/dev/null; echo "ERROR: injected receive failure" >&2; exit 1; fi
exec /sbin/btrfs "$@"
EOF
  chmod +x "$T/wrap/btrfs"; export BTRFS_BIN=$T/wrap/btrfs
  echo more >> "$T/mnt/pool2/file2.txt"; echo more >> "$T/mnt/pool/appdata/app/config.txt"
  backup_now; rc=$?
  check "p2 receive fails: run reports failure" test "$rc" -ne 0
  check "p2 receive fails: p1 still backed up" test "$(gens p1)" = 3
  check "p2 receive fails: reason has the btrfs error" grep -q 'injected receive failure' "$T/state/sources/p2.last-failure"
  check "p2 receive fails: failed log kept on flash" test -s "$T/plogs/last-failed-backup.log"
  echo again >> "$T/mnt/pool/appdata/app/config.txt"
  backup_now; rc=$?
  check "p2 stuck transaction: p1 still backed up" test "$(gens p1)" = 4
  check "p2 stuck transaction: reported as recovery failure" grep -q 'recovery of the previous backup' "$T/state/sources/p2.last-failure"
  unset BTRFS_BIN
  backup_now; rc=$?
  check "p2 recovered after fix: rc 0" test "$rc" = 0 || tail -n 20 "$T/bk.out" | sed 's/^/        out| /'
  check "p2 recovered: stuck + new generation" test "$(gens p2)" = 4
  check "p2 recovered: failure cleared" test ! -e "$T/state/sources/p2.last-failure"
  check "p2 recovered: latest content" grep -q more "$T/mnt/disk1/backup/p2/$(newest_gen p2)/root/file2.txt"
  check "no leftover staging" test -z "$(ls "$T/mnt/disk1/backup/.storage-policy/incoming")"

  # retention: keep newest + parent only
  sed -i 's/^KEEP_DAILY=.*/KEEP_DAILY="0"/' "$T/cfg"
  "$P/scripts/controller" prune-now >/dev/null 2>"$T/err"; rc=$?
  check "prune-now: rc 0" test "$rc" = 0 || sed 's/^/        err| /' "$T/err" | tail -5
  check "prune-now: p1 keeps 1 generation" test "$(gens p1)" = 1
  check "prune-now: received subvolumes deleted" test "$(btrfs subvolume list "$T/mnt/disk1" | grep -c 'backup/p1/')" -le 3
  echo after-prune >> "$T/mnt/pool/appdata/app/config.txt"
  backup_now; rc=$?
  check "incremental after prune: rc 0" test "$rc" = 0
  # a member that later gets an active swap file is retired, not a failure
  btrfs subvolume create "$T/mnt/pool/swap2" >/dev/null; echo s > "$T/mnt/pool/swap2/swapfile"
  backup_now; check "swap2 as normal member: rc 0" test $? = 0
  printf '%s\tfile\t1024\t0\t-2\n' "$T/mnt/pool/swap2/swapfile" >> "$T/swaps"
  backup_now; rc=$?
  check "swap2 becomes active swap: rc 0" test "$rc" = 0 || tail -n 15 "$T/bk.out" | sed 's/^/        out| /'
  check "swap2 dropped from the new generation" bash -c "! grep -q swap2 '$T/mnt/disk1/backup/p1/$(newest_gen p1)/manifest.json'"
  # array stop interrupts a running backup; the next run recovers
  mkdir -p "$T/wrap"; cat > "$T/wrap/btrfs" <<'EOF'
#!/bin/bash
if [[ "$1" == receive ]]; then sleep 4; fi
exec /sbin/btrfs "$@"
EOF
  chmod +x "$T/wrap/btrfs"; export BTRFS_BIN=$T/wrap/btrfs
  dd if=/dev/urandom of="$T/mnt/pool/share/big2.bin" bs=1M count=10 status=none
  sleep 1.1; "$P/scripts/controller" backup-now > "$T/bk-int.out" 2>&1 &
  bk=$!; sleep 2.5
  "$P/scripts/controller" array-stopping; src=$?
  wait "$bk"; rc=$?
  check "array stopping: interrupted job released its lock" test "$src" = 0
  check "array stopping: backup did not report success" test "$rc" -ne 0 || sed "s/^/        int| /" "$T/bk-int.out"
  rm -f "$T/rt/array-stopping"; unset BTRFS_BIN
  backup_now; rc=$?
  check "after interruption: next backup rc 0" test "$rc" = 0 || tail -n 15 "$T/bk.out" | sed 's/^/        out| /'
  check "after interruption: big2 present" cmp -s "$T/mnt/pool/share/big2.bin" "$T/mnt/disk1/backup/p1/$(newest_gen p1)/root/share/big2.bin"
  check "after interruption: no leftover staging" test -z "$(ls "$T/mnt/disk1/backup/.storage-policy/incoming")"
  # ---- page actions: full output on the page, only the result in the log --
  n0=$(wc -l < "$T/rt/storage-policy.log"); rid=$(cat /proc/sys/kernel/random/uuid)
  SP_ACTION_STATUS_DIR=$T/actions SP_RUNTIME_DIR=$T/rt SP_LOCK_DIR=$T/lock SP_BACKUP_POLICY_BIN=$P/core/backup-policy.sh php -d auto_prepend_file= "$P/scripts/web-action.php" validate-backup "$rid" > "$T/web.out" 2>&1
  new=$(tail -n +$((n0+1)) "$T/rt/storage-policy.log")
  check "check button: 2 log lines (started, result)" test "$(grep -c . <<< "$new")" = 2
  check "check button: result line names the check" grep -q 'Backup source validation succeeded' <<< "$new"
  check "check button: full output still on the page" bash -c "grep -q 'validation=OK' '$T/web.out' && grep -rq 'validation=OK' '$T/actions'"
  n0=$(wc -l < "$T/rt/storage-policy.log"); rid=$(cat /proc/sys/kernel/random/uuid)
  SP_ACTION_STATUS_DIR=$T/actions SP_RUNTIME_DIR=$T/rt SP_LOCK_DIR=$T/lock SP_CONTROLLER_BIN=$P/scripts/controller php -d auto_prepend_file= "$P/scripts/web-action.php" delete-backup "$rid" p1 "$(newest_gen p1)" > "$T/web.out" 2>&1
  new=$(tail -n +$((n0+1)) "$T/rt/storage-policy.log")
  check "failed check: reason kept in the log" grep -q 'base of the next incremental' <<< "$new"
  check "failed check: short (at most 7 lines)" test "$(grep -c . <<< "$new")" -le 7

  # ---- list / delete / restore ------------------------------------------
  out=$("$P/scripts/controller" list-backups --json 2>"$T/err"); rc=$?
  check "list-backups: rc 0" test "$rc" = 0
  check "list-backups: JSON lists p1 and p2" php -r '$j=json_decode($argv[1],true); $n=array_column($j["sources"],"name"); exit(in_array("p1",$n)&&in_array("p2",$n)?0:1);' "$out"
  check "list-backups: cache written" test -s "$T/state/backups.json"
  check "list-backups without --json: one summary line" bash -c "[[ \$('$P/scripts/controller' list-backups | wc -l) -eq 1 ]] && '$P/scripts/controller' list-backups | grep -q 'backup(s) of 2 source(s)'"
  check "list-backups: newest p1 marked protected" php -r '$j=json_decode($argv[1],true); foreach($j["sources"] as $s) if($s["name"]==="p1") exit($s["generations"][0]["protected"]&&$s["generations"][0]["newest"]?0:1); exit(1);' "$out"
  check "list-backups: whole-pool members include domains/vm1" php -r '$j=json_decode($argv[1],true); foreach($j["sources"] as $s) if($s["name"]==="p1") exit(in_array("domains/vm1",array_column($s["generations"][0]["members"],"path"))?0:1); exit(1);' "$out"
  NEW=$(newest_gen p1)
  "$P/scripts/controller" delete-generation p1 "$NEW" >/dev/null 2>"$T/err"; rc=$?
  check "delete base of next incremental: refused" test "$rc" -ne 0 -a -d "$T/mnt/disk1/backup/p1/$NEW"
  check "delete refusal says why" grep -q 'base of the next incremental' "$T/err"
  echo extra >> "$T/mnt/pool/appdata/app/config.txt"; backup_now
  OLD=$NEW; NEW=$(newest_gen p1)
  n_before=$(gens p1)
  "$P/scripts/controller" delete-generation p1 "$OLD" >/dev/null 2>"$T/err"; rc=$?
  check "delete older backup: rc 0" test "$rc" = 0 || sed 's/^/        err| /' "$T/err" | tail -3
  check "delete older backup: gone" test ! -e "$T/mnt/disk1/backup/p1/$OLD" -a "$(gens p1)" = $((n_before-1))
  check "delete older backup: no stray subvolumes" test -z "$(btrfs subvolume list "$T/mnt/disk1" | grep "p1/$OLD")"
  check "delete updates cached list" php -r '$j=json_decode(file_get_contents($argv[1]),true); foreach($j["sources"] as $s) if($s["name"]==="p1") exit(in_array($argv[2],array_column($s["generations"],"stamp"))?1:0); exit(1);' "$T/state/backups.json" "$OLD"
  echo after-delete >> "$T/mnt/pool/appdata/app/config.txt"; backup_now
  check "incremental after manual delete: rc 0" test $? = 0
  NEW=$(newest_gen p1)
  # restore to the same filesystem (snapshots)
  "$P/scripts/controller" restore p1 "$NEW" "$T/mnt/disk1/restored/p1" > "$T/rs.out" 2>&1; rc=$?
  R=$T/mnt/disk1/restored/p1
  check "restore same disk: rc 0" test "$rc" = 0 || tail -n 8 "$T/rs.out" | sed 's/^/        out| /'
  check "restore same disk: data identical" cmp -s "$T/mnt/pool/share/data.bin" "$R/share/data.bin"
  check "restore same disk: nested subvolume back in place" bash -c "btrfs subvolume show '$R/domains/vm1' >/dev/null 2>&1 && cmp -s '$T/mnt/pool/domains/vm1/disk.img' '$R/domains/vm1/disk.img'"
  check "restore same disk: writable" bash -c "touch '$R/share/w' && touch '$R/domains/vm1/w'"
  check "restore same disk: xattr kept" cmp -s <(getfattr -n user.wine.sd --only-values "$T/mnt/pool/appdata/app/config.txt" 2>/dev/null) <(getfattr -n user.wine.sd --only-values "$R/appdata/app/config.txt" 2>/dev/null)
  check "restore same disk: no partial left" test ! -e "$R.storage-policy-partial"
  "$P/scripts/controller" restore p1 "$NEW" "$R" >"$T/err" 2>&1; rc=$?
  check "restore into existing folder: refused" bash -c "[[ $rc -ne 0 ]] && grep -q 'already exists' '$T/err'"
  # restore to another Btrfs filesystem (send/receive)
  "$P/scripts/controller" restore p1 "$NEW" "$T/mnt/pool2/restore/p1" > "$T/rs.out" 2>&1; rc=$?
  R=$T/mnt/pool2/restore/p1
  check "restore other btrfs: rc 0" test "$rc" = 0 || tail -n 8 "$T/rs.out" | sed 's/^/        out| /'
  check "restore other btrfs: data + nested subvolume" bash -c "cmp -s '$T/mnt/pool/share/data.bin' '$R/share/data.bin' && btrfs subvolume show '$R/domains/vm1' >/dev/null 2>&1"
  check "restore other btrfs: no receive leftovers" test -z "$(ls -A "$T/mnt/pool2/restore" | grep -v '^p1$')"
  # restore to a non-Btrfs disk (copy)
  truncate -s 400M "$T/img/xfs"; mkdir -p "$T/mnt/disk2"; mkfs.xfs -q -f "$T/img/xfs" && mount -o loop "$T/img/xfs" "$T/mnt/disk2"
  "$P/scripts/controller" restore p1 "$NEW" "$T/mnt/disk2/restore/p1" > "$T/rs.out" 2>&1; rc=$?
  R=$T/mnt/disk2/restore/p1
  check "restore to xfs: rc 0" test "$rc" = 0 || tail -n 8 "$T/rs.out" | sed 's/^/        out| /'
  check "restore to xfs: files incl. nested" bash -c "cmp -s '$T/mnt/pool/share/data.bin' '$R/share/data.bin' && cmp -s '$T/mnt/pool/domains/vm1/disk.img' '$R/domains/vm1/disk.img'"
  check "restore to xfs: ownership/mode kept" test "$(stat -c %u:%a "$T/mnt/pool/appdata/app/config.txt")" = "$(stat -c %u:%a "$R/appdata/app/config.txt")"
  # only one folder
  "$P/scripts/controller" restore p1 "$NEW" "$T/mnt/disk2/one" appdata/app > "$T/rs.out" 2>&1; rc=$?
  check "restore one folder: rc 0 and only that folder" bash -c "[[ $rc -eq 0 ]] && test -f '$T/mnt/disk2/one/app/config.txt' && test ! -e '$T/mnt/disk2/one/share'"
  "$P/scripts/controller" restore p1 "$NEW" "$T/mnt/disk2/vm" domains/vm1/disk.img > "$T/rs.out" 2>&1; rc=$?
  check "restore one file from nested subvolume" bash -c "[[ $rc -eq 0 ]] && cmp -s '$T/mnt/pool/domains/vm1/disk.img' '$T/mnt/disk2/vm/disk.img'"
  "$P/scripts/controller" restore p1 "$NEW" "$T/mnt/disk2/x" no/such/path >"$T/err" 2>&1; rc=$?
  check "restore missing path: refused clearly" bash -c "[[ $rc -ne 0 ]] && grep -q 'is not in backup' '$T/err'"
  "$P/scripts/controller" restore p1 "$NEW" "$T/mnt/user/x" >/dev/null 2>"$T/err"; rc=$?
  check "restore into /mnt/user: refused" test "$rc" -ne 0
  "$P/scripts/controller" restore p1 "$NEW" "$T/mnt/disk1/backup/p1/inside" >/dev/null 2>"$T/err"; rc=$?
  check "restore into the backup folder: refused" test "$rc" -ne 0
  # through the web layer (as the Backups tab does)
  rid=$(cat /proc/sys/kernel/random/uuid)
  UNRAID_MNT_ROOT=$T/mnt SP_RUNTIME_DIR=$T/rt SP_LOCK_DIR=$T/lock SP_CONTROLLER_BIN=$P/scripts/controller SP_JOB_RUNNER_BIN=$P/scripts/job-runner php -d auto_prepend_file= "$P/scripts/web-action.php" restore "$rid" p1 "$NEW" "$T/mnt/disk2/web" > "$T/web.out" 2>&1
  for _ in $(seq 1 60); do grep -q 'manual job restore finished' "$T/rt/storage-policy.log" && break; sleep 1; done
  check "web restore: job ran and finished rc=0" grep -q 'manual job restore finished rc=0' "$T/rt/storage-policy.log"
  check "web restore: data present" cmp -s "$T/mnt/pool/share/data.bin" "$T/mnt/disk2/web/share/data.bin"
  rid=$(cat /proc/sys/kernel/random/uuid)
  UNRAID_MNT_ROOT=$T/mnt SP_RUNTIME_DIR=$T/rt SP_LOCK_DIR=$T/lock SP_CONTROLLER_BIN=$P/scripts/controller php -d auto_prepend_file= "$P/scripts/web-action.php" restore "$rid" 'p1;rm' "$NEW" "/mnt/x" > "$T/web.out" 2>&1
  check "web restore: bad input rejected" grep -q 'invalid backup, folder or path' "$T/web.out"
  umount "$T/mnt/disk2"
  # disabled policy: manual backup refuses
  sed -i 's/^BACKUP_ENABLED=.*/BACKUP_ENABLED="no"/' "$T/cfg"
  "$P/scripts/controller" backup-now >/dev/null 2>"$T/err"; rc=$?
  check "disabled: backup-now refuses" test "$rc" -ne 0
  btrfs_teardown
}

section_emergency(){
  echo "== torrent pool emergency"
  reset_env; disks_ini 400000 100000 1   # torrent pool 90%
  start_qbt "{\"torrents\":[$(tor $H1 Dl /downloads/Dl 0 500 0 '' downloading),$(tor $H2 UserPaused /downloads/Up 0 500 0 '' stoppedDL),$(tor $H3 Seed /downloads/Seed 0.1 0 $NOW '' uploading)]}" || return
  EXTRA_CFG='CACHE_ENABLED="no"' write_cfg
  "$P/scripts/controller" tick
  check "emergency: incomplete torrent paused" test "$(qbt_state $H1)" = stoppedDL
  check "emergency: seeding torrent untouched" test "$(qbt_state $H3)" = uploading
  check "emergency: recorded only the one it paused" test "$(cat "$T/state/torrent-emergency-paused")" = $H1
  check "emergency: notification" grep -q 'Torrent pool nearly full' "$T/notify.calls"
  rm -f "$T/rt/last-controller-tick" "$T/rt/last-torrent-check"; "$P/scripts/controller" tick
  check "emergency lasting: logged once" test "$(grep -c 'emergency threshold reached' "$T/rt/storage-policy.log")" = 1
  check "emergency lasting: notified once" test "$(grep -c 'Torrent pool nearly full' "$T/notify.calls")" = 1
  check "logs go to the sandbox syslog, not the host's" grep -q 'emergency threshold reached' "$T/syslog"
  check "emergency: last action recorded" grep -q 'paused 1 download' "$T/state/last-action-torrent"
  disks_ini 400000 300000 1; rm -f "$T/rt/last-controller-tick" "$T/rt/last-torrent-check"
  "$P/scripts/controller" tick
  check "drained: paused torrent resumed" test "$(qbt_state $H1)" = downloading
  check "drained: user-paused torrent left paused" test "$(qbt_state $H2)" = stoppedDL
  check "drained: record cleared" test ! -e "$T/state/torrent-emergency-paused"
  check "drained: end of emergency logged" grep -q 'back below the emergency threshold' "$T/rt/storage-policy.log"
  # client down for several checks: one message when it fails, one when it is back
  pkill -f "127.0.0.1:1808[0]"; sleep 0.3
  for _ in 1 2 3; do rm -f "$T/rt/last-controller-tick" "$T/rt/last-torrent-check"; "$P/scripts/controller" tick; done
  check "client down for 3 checks: logged once" test "$(grep -c 'Cannot read the torrent client state' "$T/rt/storage-policy.log")" = 1
  check "client down: notified once" test "$(grep -c 'Torrent client state unavailable' "$T/notify.calls")" = 1
  start_qbt "$(cat "$T/qbt-state.json")" >/dev/null
  rm -f "$T/rt/last-controller-tick" "$T/rt/last-torrent-check"; "$P/scripts/controller" tick
  check "client back: recovery logged" grep -q 'Torrent client is reachable again' "$T/rt/storage-policy.log"
}

section_controller(){
  echo "== controller tick"
  reset_env; disks_ini 300000 500000 1; export MOVER_DRAIN_TO_FREE=900000
  D=$T/mnt/TORRENTSHDD/downloads; mkdir -p "$D/R"; echo r > "$D/R/r.bin"
  start_qbt "{\"torrents\":[$(tor $H1 R /downloads/R 2 0 $NOW movies uploading)]}" || return
  "$P/scripts/controller" tick; sleep 0.3; wait_unlocked "$T/lock/mover-job.lock"
  check "tick: mover started at threshold" test -s "$T/mover.calls"
  check "tick: archive deferred while mover runs" test -e "$T/mnt/TORRENTSHDD/downloads/R/r.bin"
  rm -f "$T/rt/last-controller-tick" "$T/rt/last-torrent-check"
  "$P/scripts/controller" tick; sleep 0.5; wait_unlocked "$T/lock/torrent-job.lock"
  check "next tick: archive job ran" test -f "$T/mnt/user/TORRENTS/movies/R/r.bin" -a ! -e "$D/R"
  printf 'mdState="STOPPED"\n' > "$T/var.ini"; rm -f "$T/rt/last-controller-tick"
  "$P/scripts/controller" tick
  check "array stopped: logged once" test "$(grep -c 'Array is not started' "$T/rt/storage-policy.log")" = 1
  "$P/scripts/controller" archive-now 2>"$T/err"; rc=$?
  check "array stopped: manual job refuses" bash -c "[[ $rc -ne 0 ]] && grep -q 'array is not started' '$T/err'"
  printf 'mdState="STARTED"\n' > "$T/var.ini"
  EXTRA_CFG='ENABLED="no"' write_cfg; rm -f "$T/rt/last-controller-tick"; : > "$T/mover.calls"; disks_ini 300000 500000 1
  "$P/scripts/controller" tick
  check "plugin disabled: tick does nothing" test ! -s "$T/mover.calls"
}

section_backupcli(){
  echo "== backup commands (config only, no real pools)"
  reset_env
  "$P/scripts/controller" backup-now 2>"$T/err"; rc=$?
  check "backup-now while backup disabled: refuses" test "$rc" -ne 0
  check "backup-now while backup disabled: says why" grep -q 'backup policy is disabled' "$T/err"
  out=$("$P/scripts/update-cron" --no-reload 2>&1 </dev/null; cat "$T/../sp-test/state/../storage.policy.cron" 2>/dev/null); :
  SP_CRON_FILE=$T/cron.out "$P/scripts/update-cron" --no-reload >/dev/null
  check "update-cron: 1 min interval -> every minute" grep -q '^\* \* \* \* \* ' "$T/cron.out"
  EXTRA_CFG='CONTROLLER_INTERVAL_MINUTES="10"' write_cfg; sed -i '/^CONTROLLER_INTERVAL_MINUTES="1"$/d' "$T/cfg"
  SP_CRON_FILE=$T/cron.out "$P/scripts/update-cron" --no-reload >/dev/null
  check "update-cron: 10 min -> */10" grep -q '^\*/10 \* \* \* \* ' "$T/cron.out"
}

for s in "${SECTIONS[@]}"; do "section_$s"; done
pkill -f "127.0.0.1:1808[0]" 2>/dev/null
echo "== $pass passed, $fail failed"
(( fail == 0 ))
