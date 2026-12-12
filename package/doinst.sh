#!/bin/bash
set -e
CFGDIR=${CFGDIR:-/boot/config/plugins/storage.policy}
PLUGINDIR=${PLUGINDIR:-/usr/local/emhttp/plugins/storage.policy}
CRON="$CFGDIR/storage.policy.cron"
mkdir -p "$CFGDIR/state" /var/tmp/storage.policy /var/run/storage.policy
chmod 0700 "$CFGDIR" "$CFGDIR/state" /var/tmp/storage.policy /var/run/storage.policy 2>/dev/null || true
if [[ ! -f "$CFGDIR/storage.policy.cfg" ]]; then
  cp "$PLUGINDIR/default.cfg" "$CFGDIR/storage.policy.cfg"
elif ! grep -Eq '^[[:space:]]*BACKUP_BACKEND[[:space:]]*=' "$CFGDIR/storage.policy.cfg"; then
  # Pre-backend configurations used restic exclusively. Preserve that behavior on upgrade.
  printf '\nBACKUP_BACKEND="restic"\n' >> "$CFGDIR/storage.policy.cfg"
fi
# 2026.09.11.x shipped an impossible fresh Btrfs default: backup enabled with no receive target.
# Migrate only that exact state. Real configured backups are never changed.
STORAGE_POLICY_MIGRATE_CFG="$CFGDIR/storage.policy.cfg" php <<'PHP'
<?php
$path=getenv('STORAGE_POLICY_MIGRATE_CFG');
$cfg=@parse_ini_file($path,false,INI_SCANNER_RAW);
if(is_array($cfg)){
    $decode=static function($v){
        $v=(string)$v;
        if(strncmp($v,'b64:',4)===0){ $d=base64_decode(substr($v,4),true); return $d===false?'':$d; }
        return $v;
    };
    $enabled=$decode($cfg['BACKUP_ENABLED']??'');
    $backend=$decode($cfg['BACKUP_BACKEND']??'');
    $root=trim($decode($cfg['BTRFS_BACKUP_ROOT']??''));
    if($enabled==='yes' && $backend==='btrfs-send' && $root===''){
        $rawEnabled=(string)($cfg['BACKUP_ENABLED']??'');
        $replacement=strncmp($rawEnabled,'b64:',4)===0 ? 'b64:'.base64_encode('no') : 'no';
        $lines=@file($path,FILE_IGNORE_NEW_LINES);
        if(!is_array($lines)){ fwrite(STDERR, "Storage Policy: cannot read config for backup-default migration\n"); exit(1); }
        $changed=false;
        foreach($lines as &$line){
            if(preg_match('/^[[:space:]]*BACKUP_ENABLED[[:space:]]*=/', $line)){
                $line='BACKUP_ENABLED="'.$replacement.'"';
                $changed=true;
                break;
            }
        }
        unset($line);
        if(!$changed){ fwrite(STDERR, "Storage Policy: BACKUP_ENABLED key missing during backup-default migration\n"); exit(1); }
        $tmp=$path.'.migrate.'.getmypid();
        if(file_put_contents($tmp,implode("\n",$lines)."\n",LOCK_EX)===false){ fwrite(STDERR, "Storage Policy: cannot write migrated config\n"); exit(1); }
        @chmod($tmp,0600);
        if(!@rename($tmp,$path)){ @unlink($tmp); fwrite(STDERR, "Storage Policy: cannot install migrated config\n"); exit(1); }
    }
}
?>
PHP
chmod 0600 "$CFGDIR/storage.policy.cfg" 2>/dev/null || true
# Controller tick schedule follows CONTROLLER_INTERVAL_MINUTES; every minute if
# it cannot be derived (the cadence gate still applies the interval).
if ! STORAGE_POLICY_CONF="$CFGDIR/storage.policy.cfg" SP_DEFAULT_CONFIG="$PLUGINDIR/default.cfg" SP_CRON_FILE="$CRON" \
    "$PLUGINDIR/scripts/update-cron" --no-reload >/dev/null 2>&1; then
  cat > "$CRON" <<'EOF'
* * * * * /usr/local/emhttp/plugins/storage.policy/scripts/controller tick >/dev/null 2>&1
EOF
fi
chmod 0644 "$CRON"
if [[ -x /usr/local/sbin/update_cron ]]; then
  /usr/local/sbin/update_cron || true
fi
exit 0
