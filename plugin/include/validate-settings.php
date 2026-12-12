<?php
$GLOBALS['sp_existing_keys'] = (isset($keys) && is_array($keys)) ? $keys : [];
if (!function_exists('sp_settings_fail')) {
    // Messages name the field as the settings page labels it, not by config key.
    function sp_settings_human($message) {
        static $labels = [
            'CONTROLLER_INTERVAL_MINUTES' => 'General → Check every', 'NOTIFY_COOLDOWN_SECONDS' => 'General → Repeat notifications after',
            'ENABLED' => 'General → Automation', 'CACHE_ENABLED' => 'Write cache → Cache policy', 'CACHE_POOL' => 'Write cache → Cache pool',
            'CACHE_THRESHOLD_PERCENT' => 'Write cache → Start the mover at', 'CACHE_CHECK_INTERVAL_MINUTES' => 'Write cache → Check every',
            'TORRENT_ENABLED' => 'Torrents → Torrent policy', 'TORRENT_CLIENT' => 'Torrents → Client', 'TORRENT_URL' => 'Torrents → Web UI address',
            'TORRENT_POOL' => 'Torrents → Torrent pool', 'TORRENT_CONTAINER_ROOT' => 'Torrents → Download folder in the client',
            'TORRENT_HOST_ROOT' => 'Torrents → Same folder on Unraid', 'TORRENT_ARCHIVE_ROOT' => 'Torrents → Archive folder',
            'TORRENT_REQUIRED_RATIO' => 'Torrents → Ratio reached', 'TORRENT_MAX_SEEDING_DAYS' => 'Torrents → Or seeded for',
            'TORRENT_CHECK_INTERVAL_MINUTES' => 'Torrents → Check every', 'TORRENT_EMERGENCY_PERCENT' => 'Torrents → Emergency at',
            'TORRENT_EMERGENCY_ACTION' => 'Torrents → Then', 'TORRENT_ARCHIVE_PRESERVE_CATEGORY' => 'Torrents → Folder per category',
            'TORRENT_REMOVE_AFTER_ARCHIVE' => 'Torrents → After archiving', 'TORRENT_PASSWORD' => 'Torrents → Password',
            'BACKUP_ENABLED' => 'Backup → Backup policy', 'BACKUP_SOURCES' => 'Backup → Sources', 'BACKUP_EXCLUDE_DOCKER' => 'Backup → Docker layers',
            'BTRFS_BACKUP_ROOT' => 'Backup → Destination folder', 'MIN_BACKUP_INTERVAL_HOURS' => 'Backup → Back up while the disk spins',
            'MAX_BACKUP_AGE_HOURS' => 'Backup → Wake the disk after', 'PRUNE_INTERVAL_HOURS' => 'Backup → Clean up every',
            'KEEP_DAILY' => 'Backup → Keep days', 'KEEP_WEEKLY' => 'Backup → Keep weeks', 'KEEP_MONTHLY' => 'Backup → Keep months', 'KEEP_YEARLY' => 'Backup → Keep years',
            'PRE_BACKUP_HOOK' => 'Backup → Before snapshots', 'POST_BACKUP_HOOK' => 'Backup → After snapshots', 'BACKUP_BACKEND' => 'Backup → Backend',
        ];
        static $phrases = [
            'must be an integer' => 'must be a whole number',
            'must be a clean direct /mnt/diskN/... path' => 'must be a folder on one array disk, such as /mnt/disk5/backups',
            'must be a strict child of /mnt/diskN' => 'must be a folder on one array disk, such as /mnt/disk5/backups (not the disk itself, not /mnt/user)',
            'must not contain userinfo, query, or fragment components' => 'must not contain a user name, password, "?" or "#"',
            'must be a clean http:// or https:// base URL' => 'must be an http:// or https:// address without spaces',
            'must be an http:// or https:// URL with a host' => 'must start with http:// or https:// followed by a host name',
            'must be a strict child of the selected TORRENT_POOL' => 'must be a folder inside the torrent pool, such as /mnt/<pool>/downloads',
            'must be a clean absolute path without empty segments' => 'must be a full path starting with /',
            'must not exceed MAX_BACKUP_AGE_HOURS' => 'must not be longer than "Wake the disk after"',
            'must point to an existing executable file' => 'must be an existing, executable script',
            'entries must use name|/mnt/path' => ': write each line as name|/mnt/pool',
            'must contain at least one name|/mnt/path entry' => ': tick at least one pool to back up',
            'must not include a source inside a configured whole-filesystem source' => ': a path inside a pool that is already backed up whole is redundant; remove one of them',
            ' is invalid' => ' must be a pool name (letters, digits, . _ -)',
        ];
        $m = strtr((string)$message, $phrases);
        $m = preg_replace_callback('/\b[A-Z][A-Z_]{3,}\b/', static fn($x) => isset($labels[$x[0]]) ? '"'.$labels[$x[0]].'"' : $x[0], $m);
        return str_replace('" :', '":', $m);
    }
    function sp_settings_fail($message, $field=null) {
        $message = sp_settings_human($message);
        $GLOBALS['sp_validation_error'] = $message;
        $GLOBALS['sp_validation_field'] = is_string($field) && $field !== '' ? $field : null;
        echo "Storage Policy validation error: ".htmlspecialchars($message, ENT_QUOTES | ENT_SUBSTITUTE, 'UTF-8')."\n";
        return false;
    }
    function sp_settings_int($key,$min,$max){
        if(!isset($_POST[$key])||!preg_match('/^[0-9]+$/',(string)$_POST[$key])) return sp_settings_fail("$key must be an integer",$key);
        $v=(int)$_POST[$key];
        if($v<$min||$v>$max) return sp_settings_fail("$key must be between $min and $max",$key);
        $_POST[$key]=(string)$v; return true;
    }
    function sp_settings_enum($key,array $allowed){ return (!isset($_POST[$key])||!in_array((string)$_POST[$key],$allowed,true))?sp_settings_fail($key.' must be one of: '.implode(', ',$allowed),$key):true; }
    function sp_settings_http_base_url($key){
        $u=trim((string)($_POST[$key]??''));
        if($u===''||preg_match('/[\x00-\x20\x7f]/',$u)||str_contains($u,'\\')) return sp_settings_fail("$key must be a clean http:// or https:// base URL",$key);
        $p=@parse_url($u); if(!is_array($p)) return sp_settings_fail("$key must be a valid URL",$key);
        $scheme=strtolower((string)($p['scheme']??''));
        if(!in_array($scheme,['http','https'],true)||empty($p['host'])) return sp_settings_fail("$key must be an http:// or https:// URL with a host",$key);
        foreach(['user','pass','query','fragment'] as $part) if(array_key_exists($part,$p)) return sp_settings_fail("$key must not contain userinfo, query, or fragment components",$key);
        if(isset($p['port'])&&((int)$p['port']<1||(int)$p['port']>65535)) return sp_settings_fail("$key contains an invalid port",$key);
        foreach(explode('/',(string)($p['path']??'')) as $seg){ $d=rawurldecode($seg); if($d==='.'||$d==='..'||preg_match('/[\x00-\x1f\x7f]/',$d)||str_contains($d,'\\')) return sp_settings_fail("$key path must not contain traversal or control characters",$key); }
        $_POST[$key]=rtrim($u,'/'); return true;
    }
    function sp_settings_abs_path($key,$prefix=null,$allowEmpty=false){
        $v=isset($_POST[$key])?trim((string)$_POST[$key]):'';
        if($allowEmpty&&$v===''){ $_POST[$key]=''; return true; }
        if($v===''||$v[0]!=='/'||preg_match('/[\x00-\x1f\x7f]/',$v)||str_contains($v,'\\')||str_contains($v,'//')) return sp_settings_fail("$key must be a clean absolute path without empty segments",$key);
        $parts=explode('/',$v); foreach($parts as $part){ if($part==='.'||$part==='..') return sp_settings_fail("$key must not contain . or .. path segments",$key); }
        $v=$v==='/'?'/':rtrim($v,'/');
        if($prefix!==null&&strncmp($v,$prefix,strlen($prefix))!==0) return sp_settings_fail("$key must start with $prefix",$key);
        $_POST[$key]=$v; return true;
    }
    function sp_settings_btrfs_backup_root($key){
        $v=isset($_POST[$key])?trim((string)$_POST[$key]):'';
        if($v===''||preg_match('/[\x00-\x1f\x7f]/',$v)||str_contains($v,'//')) return sp_settings_fail("$key must be a clean direct /mnt/diskN/... path",$key);
        $v=rtrim($v,'/');
        if(!preg_match('#^/mnt/disk[1-9][0-9]*/.+$#',$v)) return sp_settings_fail("$key must be a strict child of /mnt/diskN",$key);
        foreach(explode('/',$v) as $part){ if($part==='.'||$part==='..') return sp_settings_fail("$key must not contain . or .. path segments",$key); }
        $_POST[$key]=$v; return true;
    }
    function sp_settings_validate_sources($raw,&$hasWholeFilesystem=false){
        $hasWholeFilesystem=false;
        $raw=str_replace(["\r\n","\r","\n"],';',trim((string)$raw));
        $entries=array_values(array_filter(array_map('trim',explode(';',$raw)),static fn($v)=>$v!==''));
        if(!$entries) return sp_settings_fail('BACKUP_SOURCES must contain at least one name|/mnt/path entry','BACKUP_SOURCES');
        $normalized=[]; $seenNames=[]; $seenPaths=[]; $sourceRows=[];
        foreach($entries as $entry){
            $parts=explode('|',$entry); if(count($parts)!==2) return sp_settings_fail('BACKUP_SOURCES entries must use name|/mnt/path','BACKUP_SOURCES');
            [$name,$path]=array_map('trim',$parts);
            if(!preg_match('/^[A-Za-z0-9][A-Za-z0-9._-]*$/',$name)||$name==='.'||$name==='..') return sp_settings_fail('BACKUP_SOURCES contains an invalid source name','BACKUP_SOURCES');
            if($path===''||preg_match('/[\x00-\x1f\x7f]/',$path)||str_contains($path,'\\')||str_contains($path,'//')) return sp_settings_fail('BACKUP_SOURCES contains an unsafe source path','BACKUP_SOURCES');
            $p=rtrim($path,'/');
            if(!preg_match('#^/mnt/([^/]+)(?:/(.+))?$#',$p,$m)) return sp_settings_fail('BACKUP_SOURCES must use /mnt/POOL or /mnt/POOL/subvolume','BACKUP_SOURCES');
            foreach(explode('/',$p) as $part){ if($part==='.'||$part==='..') return sp_settings_fail('BACKUP_SOURCES paths must not contain . or .. segments','BACKUP_SOURCES'); }
            $pool=$m[1];
            if($pool===''||$pool==='.'||$pool==='..') return sp_settings_fail('BACKUP_SOURCES contains an invalid pool name','BACKUP_SOURCES');
            $poolRoot='/mnt/'.$pool; $reserved=$poolRoot.'/.snapshots/storage.policy';
            $isWhole=($p===$poolRoot);
            if($isWhole){
                $hasWholeFilesystem=true;
            } elseif($p===$reserved||str_starts_with($p,$reserved.'/')||str_starts_with($reserved,$p.'/')) {
                return sp_settings_fail('BACKUP_SOURCES must not overlap .snapshots/storage.policy','BACKUP_SOURCES');
            }
            if(isset($seenNames[$name])) return sp_settings_fail("BACKUP_SOURCES contains duplicate source name: $name",'BACKUP_SOURCES');
            if(isset($seenPaths[$p])) return sp_settings_fail("BACKUP_SOURCES contains duplicate source path: $p",'BACKUP_SOURCES');
            $seenNames[$name]=true; $seenPaths[$p]=true;
            $normalized[]=$name.'|'.$p;
            $sourceRows[]=['path'=>$p,'whole'=>$isWhole];
        }
        foreach($sourceRows as $whole){
            if(!$whole['whole']) continue;
            $prefix=$whole['path'].'/';
            foreach($sourceRows as $candidate){
                if($candidate['path']===$whole['path']) continue;
                if(str_starts_with($candidate['path'],$prefix)) return sp_settings_fail('BACKUP_SOURCES must not include a source inside a configured whole-filesystem source','BACKUP_SOURCES');
            }
        }
        $_POST['BACKUP_SOURCES']=implode(';',$normalized); return true;
    }
    function sp_settings_existing_value($key){
        $v=(string)(($GLOBALS['sp_existing_keys'][$key]??''));
        if(strncmp($v,'b64:',4)===0){ $d=base64_decode(substr($v,4),true); return $d===false?'':$d; }
        return $v;
    }
    function sp_settings_executable_file($key){
        $v=trim((string)($_POST[$key]??''));
        if($v===''){ $_POST[$key]=''; return true; }
        if(!is_file($v)||!is_executable($v)) return sp_settings_fail("$key must point to an existing executable file",$key);
        $_POST[$key]=$v; return true;
    }
    function sp_validate_storage_policy_settings(){
        unset($_POST['csrf_token']);
        $allowed=[
          'ENABLED','CONTROLLER_INTERVAL_MINUTES','CACHE_ENABLED','CACHE_POOL','CACHE_THRESHOLD_PERCENT','CACHE_CHECK_INTERVAL_MINUTES',
          'TORRENT_ENABLED','TORRENT_CLIENT','TORRENT_URL','TORRENT_USERNAME','TORRENT_PASSWORD','DELUGE_HOST_ID','TORRENT_POOL','TORRENT_CONTAINER_ROOT','TORRENT_HOST_ROOT','TORRENT_ARCHIVE_ROOT','TORRENT_REQUIRED_RATIO','TORRENT_MAX_SEEDING_DAYS','TORRENT_CHECK_INTERVAL_MINUTES','TORRENT_EMERGENCY_PERCENT','TORRENT_EMERGENCY_ACTION','TORRENT_ARCHIVE_PRESERVE_CATEGORY','TORRENT_REMOVE_AFTER_ARCHIVE',
          'BACKUP_ENABLED','BACKUP_BACKEND','BTRFS_BACKUP_ROOT','BACKUP_EXCLUDE_DOCKER','MIN_BACKUP_INTERVAL_HOURS','MAX_BACKUP_AGE_HOURS','PRUNE_INTERVAL_HOURS','BACKUP_SOURCES','RESTIC_BIN','RESTIC_REPOSITORY','RESTIC_PASSWORD','RESTIC_PASSWORD_FILE','PRE_BACKUP_HOOK','POST_BACKUP_HOOK','KEEP_DAILY','KEEP_WEEKLY','KEEP_MONTHLY','KEEP_YEARLY','NOTIFY_COOLDOWN_SECONDS'
        ];
        $controls=['CLEAR_TORRENT_PASSWORD','CLEAR_RESTIC_PASSWORD'];
        foreach($controls as $control) if(isset($_POST[$control]) && $_POST[$control]!=='yes') return sp_settings_fail("$control must be yes when supplied",$control);
        foreach(array_keys($_POST) as $key){ if($key!==''&&$key[0]==='#') continue; if(!in_array($key,$allowed,true)&&!in_array($key,$controls,true)) return sp_settings_fail("Unknown settings key: $key",$key); }
        foreach(['ENABLED','CACHE_ENABLED','TORRENT_ENABLED','TORRENT_ARCHIVE_PRESERVE_CATEGORY','BACKUP_ENABLED'] as $k) if(!sp_settings_enum($k,['yes','no'])) return false;
        if(!sp_settings_int('CONTROLLER_INTERVAL_MINUTES',1,60)) return false;
        if($_POST['CACHE_ENABLED']==='yes'){
            if(!preg_match('/^[A-Za-z0-9._-]+$/',(string)($_POST['CACHE_POOL']??''))) return sp_settings_fail('CACHE_POOL is invalid','CACHE_POOL');
            if(!sp_settings_int('CACHE_THRESHOLD_PERCENT',1,99)||!sp_settings_int('CACHE_CHECK_INTERVAL_MINUTES',1,1440)) return false;
        }
        if($_POST['TORRENT_ENABLED']==='yes'){
            if(!sp_settings_enum('TORRENT_CLIENT',['qbittorrent','deluge'])) return false;
            $pool=(string)($_POST['TORRENT_POOL']??''); if(!preg_match('/^[A-Za-z0-9._-]+$/',$pool)) return sp_settings_fail('TORRENT_POOL is invalid','TORRENT_POOL');
            if(!sp_settings_abs_path('TORRENT_CONTAINER_ROOT')||!sp_settings_abs_path('TORRENT_HOST_ROOT','/mnt/')||!sp_settings_abs_path('TORRENT_ARCHIVE_ROOT','/mnt/user/')) return false;
            $host=rtrim((string)$_POST['TORRENT_HOST_ROOT'],'/'); $poolRoot='/mnt/'.$pool;
            if($host===$poolRoot||!str_starts_with($host,$poolRoot.'/')) return sp_settings_fail('TORRENT_HOST_ROOT must be a strict child of the selected TORRENT_POOL','TORRENT_HOST_ROOT');
            if(strncmp((string)$_POST['TORRENT_ARCHIVE_ROOT'],'/mnt/user0/',11)===0) return sp_settings_fail('TORRENT_ARCHIVE_ROOT must not use deprecated /mnt/user0','TORRENT_ARCHIVE_ROOT');
            if(!sp_settings_http_base_url('TORRENT_URL')) return false;
            $ratio=filter_var($_POST['TORRENT_REQUIRED_RATIO']??null,FILTER_VALIDATE_FLOAT); if($ratio===false||$ratio<0||$ratio>1000) return sp_settings_fail('TORRENT_REQUIRED_RATIO must be between 0 and 1000','TORRENT_REQUIRED_RATIO');
            if(!sp_settings_int('TORRENT_MAX_SEEDING_DAYS',1,3650)||!sp_settings_int('TORRENT_CHECK_INTERVAL_MINUTES',1,1440)||!sp_settings_int('TORRENT_EMERGENCY_PERCENT',1,99)||!sp_settings_enum('TORRENT_EMERGENCY_ACTION',['pause-incomplete','notify'])) return false;
            if(!isset($_POST['TORRENT_REMOVE_AFTER_ARCHIVE'])) $_POST['TORRENT_REMOVE_AFTER_ARCHIVE']='yes';
            if(!sp_settings_enum('TORRENT_REMOVE_AFTER_ARCHIVE',['yes','no'])) return false;
        }
        if($_POST['BACKUP_ENABLED']==='yes'){
            // restic is disabled for now (see sp_restic_available() in config.php).
            if(!sp_settings_enum('BACKUP_BACKEND',getenv('SP_RESTIC_AVAILABLE')==='yes'?['btrfs-send','restic']:['btrfs-send'])) return false;
            if(!isset($_POST['BACKUP_EXCLUDE_DOCKER'])) $_POST['BACKUP_EXCLUDE_DOCKER']='yes';
            if(!sp_settings_enum('BACKUP_EXCLUDE_DOCKER',['yes','no'])) return false;
            if(!sp_settings_int('MIN_BACKUP_INTERVAL_HOURS',1,8760)||!sp_settings_int('MAX_BACKUP_AGE_HOURS',1,8760)||!sp_settings_int('PRUNE_INTERVAL_HOURS',1,8760)) return false;
            if((int)$_POST['MIN_BACKUP_INTERVAL_HOURS']>(int)$_POST['MAX_BACKUP_AGE_HOURS']) return sp_settings_fail('MIN_BACKUP_INTERVAL_HOURS must not exceed MAX_BACKUP_AGE_HOURS','MIN_BACKUP_INTERVAL_HOURS');
            $hasWholeFilesystem=false;
            if(!sp_settings_validate_sources($_POST['BACKUP_SOURCES']??'',$hasWholeFilesystem)) return false;
            if($_POST['BACKUP_BACKEND']==='restic'&&$hasWholeFilesystem) return sp_settings_fail('whole-filesystem BACKUP_SOURCES require btrfs-send','BACKUP_BACKEND');
            if(!sp_settings_abs_path('PRE_BACKUP_HOOK',null,true)||!sp_settings_abs_path('POST_BACKUP_HOOK',null,true)) return false;
            if(!sp_settings_executable_file('PRE_BACKUP_HOOK')||!sp_settings_executable_file('POST_BACKUP_HOOK')) return false;
            foreach(['KEEP_DAILY','KEEP_WEEKLY','KEEP_MONTHLY','KEEP_YEARLY'] as $k) if(!sp_settings_int($k,0,10000)) return false;
            if($_POST['BACKUP_BACKEND']==='restic'){
                if(!sp_settings_abs_path('RESTIC_BIN')||!sp_settings_abs_path('RESTIC_REPOSITORY','/mnt/user/')||!sp_settings_abs_path('RESTIC_PASSWORD_FILE',null,true)) return false;
            } else {
                if(!sp_settings_btrfs_backup_root('BTRFS_BACKUP_ROOT')) return false;
            }
        } elseif(isset($_POST['BACKUP_SOURCES'])) {
            $_POST['BACKUP_SOURCES']=str_replace(["\r\n","\r","\n"],';',trim((string)$_POST['BACKUP_SOURCES']));
        }
        if(!sp_settings_int('NOTIFY_COOLDOWN_SECONDS',0,86400)) return false;

        $clearTorrent=($_POST['CLEAR_TORRENT_PASSWORD']??'')==='yes';
        $torrentInput=(string)($_POST['TORRENT_PASSWORD']??'');
        if($clearTorrent&&$torrentInput!=='') return sp_settings_fail('Do not enter a new torrent password while Clear stored password is selected.','TORRENT_PASSWORD');
        if($clearTorrent) $_POST['TORRENT_PASSWORD']=''; elseif($torrentInput==='') unset($_POST['TORRENT_PASSWORD']);
        unset($_POST['CLEAR_TORRENT_PASSWORD']);

        $clearRestic=($_POST['CLEAR_RESTIC_PASSWORD']??'')==='yes';
        $resticInput=(string)($_POST['RESTIC_PASSWORD']??'');
        if($clearRestic&&$resticInput!=='') return sp_settings_fail('Do not enter a new restic password while Clear stored inline password is selected.','RESTIC_PASSWORD');
        $effectiveRestic=$clearRestic?'':($resticInput!==''?$resticInput:sp_settings_existing_value('RESTIC_PASSWORD'));
        $resticFile=trim((string)($_POST['RESTIC_PASSWORD_FILE']??''));
        if($_POST['BACKUP_ENABLED']==='yes'&&($_POST['BACKUP_BACKEND']??'')==='restic'&&$effectiveRestic!==''&&$resticFile!=='') return sp_settings_fail('Use either RESTIC_PASSWORD or RESTIC_PASSWORD_FILE, not both. Clear the stored inline password before selecting a password file.','RESTIC_PASSWORD_FILE');
        if($clearRestic) $_POST['RESTIC_PASSWORD']=''; elseif($resticInput==='') unset($_POST['RESTIC_PASSWORD']);
        unset($_POST['CLEAR_RESTIC_PASSWORD']);

        foreach(array_keys($GLOBALS['sp_existing_keys']) as $key) if(!in_array($key,$allowed,true)) unset($GLOBALS['sp_existing_keys'][$key]);
        foreach($allowed as $key) if(array_key_exists($key,$_POST)) $_POST[$key]='b64:'.base64_encode((string)$_POST[$key]);
        return true;
    }
}
$GLOBALS['sp_validation_error']=''; $GLOBALS['sp_validation_field']=null;
$sp_action_request_id=(isset($_POST['#arg']) && is_array($_POST['#arg'])) ? trim((string)($_POST['#arg']['2']??'')) : '';
$save=sp_validate_storage_policy_settings(); $sp_validation_error=$GLOBALS['sp_validation_error']; $sp_validation_field=$GLOBALS['sp_validation_field'];
if(isset($keys) && is_array($keys)) $keys=$GLOBALS['sp_existing_keys'];
unset($GLOBALS['sp_existing_keys']);
if(!$save){
    if($sp_action_request_id!==''){
        require_once __DIR__.'/action-status.php';
        if(sp_action_status_valid_id($sp_action_request_id) && sp_action_status_create($sp_action_request_id,'apply')){
            $message=(string)$sp_validation_error;
            sp_action_status_update($sp_action_request_id,[
                'state'=>'error',
                'finished_at'=>time(),
                'exit_code'=>1,
                'message'=>$message,
                'field'=>is_string($sp_validation_field)?$sp_validation_field:null,
            ]);
            sp_action_status_append_log($sp_action_request_id,'Storage Policy validation error: '.$message."\n");
        }
    }
    unset($_POST['#command'],$_POST['#arg'],$_POST['#env']);
}
unset($GLOBALS['sp_validation_field']);
