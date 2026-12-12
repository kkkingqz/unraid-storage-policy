<?php
// Read-only view model shared by the settings page, the Dashboard tile and its
// status endpoint. Reads only cached Unraid state and the plugin's own files:
// nothing here touches a disk that could be spun down.
require_once __DIR__.'/config.php';

const SP_CFG_DIR = '/boot/config/plugins/storage.policy';
const SP_RUNTIME_DIR = '/var/tmp/storage.policy';

function sp_ui_config(string $docroot): array {
    $defaults = sp_web_read_config("$docroot/plugins/storage.policy/default.cfg");
    $current = sp_web_read_config(getenv('STORAGE_POLICY_CONF') ?: SP_CFG_DIR.'/storage.policy.cfg');
    return array_merge($defaults, $current);
}

function sp_ui_version(): string {
    foreach (['/var/log/plugins/storage.policy.plg', '/boot/config/plugins/storage.policy.plg'] as $plg) {
        $head = @file_get_contents($plg, false, null, 0, 600);
        if (is_string($head) && preg_match('/<!ENTITY version "([^"]+)">/', $head, $m)) return $m[1];
    }
    return '';
}

// Unraid's cached disk/pool table (written by emhttpd; reading it wakes nothing).
function sp_ui_disks(): array {
    static $rows = null;
    if ($rows !== null) return $rows;
    $rows = [];
    foreach (['/var/local/emhttp/disks.ini', '/usr/local/emhttp/state/disks.ini'] as $ini) {
        if (!is_readable($ini)) continue;
        $d = @parse_ini_file($ini, true, INI_SCANNER_RAW);
        if (!is_array($d)) continue;
        foreach ($d as $section => $row) {
            if (!is_array($row)) continue;
            $clean = [];
            foreach ($row as $k => $v) $clean[$k] = trim((string)$v, "\"' ");
            $name = $clean['name'] ?? '';
            if ($name === '') $name = trim((string)$section, "\"' ");
            $rows[$name] = $clean;
        }
        break;
    }
    return $rows;
}

function sp_ui_pool_percent(string $pool): ?int {
    $r = sp_ui_disks()[sp_ui_resolve_pool($pool)] ?? null;
    if (!$r) return null;
    $size = (float)($r['fsSize'] ?? 0);
    if ($size <= 0) return null;
    if (isset($r['fsFree']) && is_numeric($r['fsFree'])) $pct = (int)floor(($size - (float)$r['fsFree']) * 100 / $size);
    elseif (isset($r['fsUsed']) && is_numeric($r['fsUsed'])) $pct = (int)floor((float)$r['fsUsed'] * 100 / $size);
    else return null;
    return max(0, min(100, $pct));
}

function sp_ui_pools(): array {
    $out = [];
    foreach (sp_ui_disks() as $name => $r) {
        if (($r['type'] ?? '') === 'Cache' && ($r['fsSize'] ?? '') !== '' && $name !== '') $out[$name] = $r['fsType'] ?? '';
    }
    ksort($out, SORT_NATURAL);
    return $out;
}

// Array data disks formatted Btrfs: the only valid Btrfs backup destinations.
function sp_ui_btrfs_data_disks(): array {
    $out = [];
    foreach (sp_ui_disks() as $name => $r) {
        if (($r['type'] ?? '') === 'Data' && preg_match('/^disk[1-9][0-9]*$/', $name) && str_contains((string)($r['fsType'] ?? ''), 'btrfs')) $out[] = $name;
    }
    natsort($out);
    return array_values($out);
}

function sp_ui_disk_spun_down(string $disk): ?bool {
    $r = sp_ui_disks()[$disk] ?? null;
    if (!$r || !isset($r['spundown'])) return null;
    return $r['spundown'] === '1';
}

// Any assigned array disk spinning, per the cached table (empty slots ignored).
function sp_ui_array_active(): ?bool {
    $seen = false;
    foreach (sp_ui_disks() as $r) {
        $type = $r['type'] ?? '';
        if ($type !== 'Data' && $type !== 'Parity') continue;
        if ((array_key_exists('device', $r) && $r['device'] === '') || str_starts_with((string)($r['status'] ?? ''), 'DISK_NP')) continue;
        $seen = true;
        if (($r['spundown'] ?? '1') !== '1') return true;
    }
    return $seen ? false : null;
}

// Unraid names pools in lower case; a setting written as "SSD" means "ssd".
// Exact match first, then a unique case-insensitive one.
function sp_ui_resolve_pool(string $pool): string {
    $disks = sp_ui_disks();
    if ($pool === '' || isset($disks[$pool])) return $pool;
    $hits = array_values(array_filter(array_keys($disks), fn($n) => strcasecmp((string)$n, $pool) === 0));
    return count($hits) === 1 ? (string)$hits[0] : $pool;
}
function sp_ui_pool_exists(string $pool): bool { return isset(sp_ui_disks()[sp_ui_resolve_pool($pool)]); }

// Used/size in bytes of a disk or pool from the cached table (values are KiB).
function sp_ui_space(string $name): ?array {
    $r = sp_ui_disks()[sp_ui_resolve_pool($name)] ?? null;
    if (!$r || !is_numeric($r['fsSize'] ?? null) || (float)$r['fsSize'] <= 0) return null;
    $size = (float)$r['fsSize'] * 1024;
    $free = is_numeric($r['fsFree'] ?? null) ? (float)$r['fsFree'] * 1024 : null;
    $used = is_numeric($r['fsUsed'] ?? null) ? (float)$r['fsUsed'] * 1024 : ($free !== null ? $size - $free : null);
    if ($used === null) return null;
    return ['used' => $used, 'size' => $size, 'free' => $free ?? max(0, $size - $used), 'fs' => preg_replace('/^luks:/', '', (string)($r['fsType'] ?? ''))];
}

function sp_ui_bytes(?float $b): string {
    if ($b === null) return '—';
    foreach (['B', 'KB', 'MB', 'GB', 'TB', 'PB'] as $i => $u) {
        if ($b < 1000 || $u === 'PB') return ($i === 0 ? (string)(int)$b : number_format($b, $b < 10 ? 2 : ($b < 100 ? 1 : 0))).' '.$u;
        $b /= 1000;
    }
    return '';
}

// Btrfs pools that can be backed up whole.
function sp_ui_btrfs_pools(): array {
    $out = [];
    foreach (sp_ui_pools() as $name => $fs) if (str_contains((string)$fs, 'btrfs')) $out[$name] = sp_ui_space($name);
    return $out;
}

// Mounted array disks and pools a backup can be restored to.
function sp_ui_restore_targets(): array {
    $out = [];
    foreach (sp_ui_disks() as $name => $r) {
        $type = $r['type'] ?? '';
        if (!in_array($type, ['Data', 'Cache'], true) || ($r['fsStatus'] ?? 'Mounted') !== 'Mounted') continue;
        if ($type === 'Data' && !preg_match('/^disk[1-9][0-9]*$/', $name)) continue;
        $sp = sp_ui_space($name);
        if (!$sp) continue;
        $out[$name] = $sp + ['kind' => $type === 'Data' ? 'array disk' : 'pool'];
    }
    uksort($out, fn($a, $b) => [str_starts_with($a, 'disk') ? 1 : 0, $a] <=> [str_starts_with($b, 'disk') ? 1 : 0, $b]);
    return $out;
}

// Last listing of stored backups (state/backups.json), written by the backend
// after each backup, clean-up and deletion: reading it wakes no disk.
function sp_ui_backups(): ?array {
    $j = json_decode((string)@file_get_contents(SP_CFG_DIR.'/state/backups.json'), true);
    return is_array($j) ? $j : null;
}

// "epoch<TAB>ok|fail<TAB>text" written by the policies when they act.
function sp_ui_last_action(string $area): ?array {
    $raw = @file_get_contents(SP_CFG_DIR."/state/last-action-$area");
    if (!is_string($raw) || !preg_match('/^(\d+)\t(ok|fail)\t(.*)$/', rtrim($raw, "\n"), $m)) return null;
    return ['at' => (int)$m[1], 'ok' => $m[2] === 'ok', 'text' => $m[3]];
}

function sp_ui_ago(?int $epoch, ?int $now = null): string {
    if (!$epoch) return 'never';
    $s = ($now ?? time()) - $epoch;
    if ($s < 0) return 'just now';
    if ($s < 90) return 'just now';
    if ($s < 3600) return floor($s / 60).' min ago';
    if ($s < 86400) return round($s / 3600, $s < 36000 ? 1 : 0).' h ago';
    $d = $s / 86400;
    return ($d < 10 ? round($d, 1) : round($d)).' days ago';
}

function sp_ui_duration(int $s): string {
    if ($s < 3600) return max(1, (int)round($s / 60)).' min';
    if ($s < 172800) return round($s / 3600).' h';
    return round($s / 86400).' days';
}

function sp_ui_read_epoch(string $file): int {
    $v = @file_get_contents($file);
    return ($v !== false && preg_match('/^\s*([0-9]+)/', $v, $m)) ? (int)$m[1] : 0;
}

// Configured backup sources with their last result (state/sources/<name>.*).
function sp_ui_sources(array $cfg): array {
    $out = [];
    foreach (explode(';', (string)($cfg['BACKUP_SOURCES'] ?? '')) as $entry) {
        $entry = trim($entry);
        if ($entry === '' || !str_contains($entry, '|')) continue;
        [$name, $path] = array_map('trim', explode('|', $entry, 2));
        $base = SP_CFG_DIR."/state/sources/$name";
        $ok = sp_ui_read_epoch("$base.last-success");
        $fail = null;
        $raw = @file_get_contents("$base.last-failure");
        if (is_string($raw) && $raw !== '') {
            [$at, $reason] = array_pad(explode("\t", rtrim($raw, "\n"), 2), 2, '');
            if ((int)$at >= $ok) $fail = ['at' => (int)$at, 'reason' => $reason];
        }
        $out[] = [
            'name' => $name,
            'path' => $path,
            'mode' => preg_match('#^/mnt/[^/]+/?$#', $path) ? 'whole pool' : 'subvolume',
            'last_success' => $ok ?: null,
            'failure' => $fail,
        ];
    }
    return $out;
}

function sp_ui_controller_status(): array {
    $raw = @shell_exec('/usr/local/emhttp/plugins/storage.policy/scripts/controller status 2>/dev/null');
    $s = json_decode((string)$raw, true);
    return is_array($s) ? $s : [];
}

function sp_ui_yes(array $cfg, string $key): bool { return ($cfg[$key] ?? '') === 'yes'; }

// Everything a status view needs, in one array (also served as JSON to the tile).
function sp_ui_snapshot(string $docroot, ?array $cfg = null, ?array $status = null): array {
    $cfg ??= sp_ui_config($docroot);
    $status ??= sp_ui_controller_status();
    $now = time();
    $cachePool = sp_ui_resolve_pool((string)($cfg['CACHE_POOL'] ?? ''));
    $torrentPool = sp_ui_resolve_pool((string)($cfg['TORRENT_POOL'] ?? ''));
    $sources = sp_ui_sources($cfg);
    $lastBackup = sp_ui_read_epoch(SP_CFG_DIR.'/state/last-backup-epoch');
    $maxAge = (int)($cfg['MAX_BACKUP_AGE_HOURS'] ?? 168) * 3600;
    $destDisk = preg_match('#^/mnt/(disk[1-9][0-9]*)/#', (string)($cfg['BTRFS_BACKUP_ROOT'] ?? ''), $m) ? $m[1] : '';
    $job = is_array($status['manual_job'] ?? null) ? $status['manual_job'] : null;

    $snap = [
        'version' => sp_ui_version(),
        'enabled' => sp_ui_yes($cfg, 'ENABLED'),
        'cache' => [
            'enabled' => sp_ui_yes($cfg, 'CACHE_ENABLED'),
            'pool' => $cachePool,
            'percent' => $cachePool !== '' ? sp_ui_pool_percent($cachePool) : null,
            'pool_found' => $cachePool !== '' && sp_ui_pool_exists($cachePool),
            'threshold' => (int)($cfg['CACHE_THRESHOLD_PERCENT'] ?? 50),
            'mover_running' => ($status['mover_running'] ?? false) === true,
            'scheduler_disabled' => $status['mover_schedule_disabled'] ?? null,
            'space' => $cachePool !== '' ? sp_ui_space($cachePool) : null,
            'last_action' => sp_ui_last_action('cache'),
        ],
        'torrent' => [
            'enabled' => sp_ui_yes($cfg, 'TORRENT_ENABLED'),
            'client' => (string)($cfg['TORRENT_CLIENT'] ?? 'qbittorrent'),
            'pool' => $torrentPool,
            'percent' => $torrentPool !== '' ? sp_ui_pool_percent($torrentPool) : null,
            'pool_found' => $torrentPool !== '' && sp_ui_pool_exists($torrentPool),
            'emergency_percent' => (int)($cfg['TORRENT_EMERGENCY_PERCENT'] ?? 85),
            'emergency' => ($status['torrent_emergency'] ?? false) === true,
            'ready' => $status['torrent_ready_count'] ?? null,
            'archive_running' => ($status['torrent_archive_running'] ?? false) === true,
            'space' => $torrentPool !== '' ? sp_ui_space($torrentPool) : null,
            'last_action' => sp_ui_last_action('torrent'),
        ],
        'backup' => [
            'enabled' => sp_ui_yes($cfg, 'BACKUP_ENABLED'),
            'running' => ($status['backup_running'] ?? false) === true,
            'last_complete' => $lastBackup ?: null,
            'max_age_hours' => (int)($cfg['MAX_BACKUP_AGE_HOURS'] ?? 168),
            'next_forced' => $lastBackup ? $lastBackup + $maxAge : null,
            'dest_disk' => $destDisk,
            'dest_spun_down' => $destDisk !== '' ? sp_ui_disk_spun_down($destDisk) : null,
            'dest_space' => $destDisk !== '' ? sp_ui_space($destDisk) : null,
            'dest_root' => (string)($cfg['BTRFS_BACKUP_ROOT'] ?? ''),
            'sources' => $sources,
        ],
        'array_active' => sp_ui_array_active(),
        'manual_job' => $job,
        'alerts' => [],
    ];

    $alerts = [];
    if (!$snap['enabled']) $alerts[] = ['warn', 'Automation is off', 'Nothing runs on its own. Turn on Storage Policy under General when the policies are set up.', 'general'];
    if ($snap['backup']['enabled']) {
        foreach ($sources as $src) {
            if ($src['failure']) {
                $alerts[] = ['bad', "Backup of {$src['name']} is failing", 'Last success: '.sp_ui_ago($src['last_success'], $now).'. '.$src['failure']['reason'], 'backup'];
            }
        }
        if ($lastBackup && $now - $lastBackup > $maxAge + 3600 && !$snap['backup']['running']) {
            $alerts[] = ['warn', 'Backups are overdue', 'The last run with every source successful was '.sp_ui_ago($lastBackup, $now).', longer than the maximum age of '.$snap['backup']['max_age_hours'].' h.', 'backup'];
        }
    }
    if ($snap['cache']['enabled'] && !$snap['cache']['pool_found']) {
        $alerts[] = ['bad', 'Cache pool not found', "There is no pool named \"{$cachePool}\". Pick an existing pool on the Write cache tab.", 'cache'];
    }
    if ($snap['torrent']['enabled'] && !$snap['torrent']['pool_found']) {
        $alerts[] = ['bad', 'Torrent pool not found', "There is no pool named \"{$torrentPool}\". Pick an existing pool on the Torrents tab.", 'torrents'];
    }
    if ($snap['cache']['enabled'] && $snap['cache']['scheduler_disabled'] === false) {
        $alerts[] = ['bad', 'Unraid mover schedule is still on', 'Storage Policy starts the mover itself and refuses to while Unraid also schedules it. Set Settings → Scheduler → Mover schedule to Disabled.', 'cache'];
    }
    if ($snap['torrent']['enabled'] && $snap['torrent']['emergency']) {
        $alerts[] = ['bad', "Torrent pool {$torrentPool} is nearly full", "Usage reached {$snap['torrent']['emergency_percent']}%. ".(($cfg['TORRENT_EMERGENCY_ACTION'] ?? '') === 'pause-incomplete' ? 'Unfinished downloads are paused until it drops.' : 'Downloads keep running (notify only).'), 'torrents'];
    }
    if ($job && ($job['state'] ?? '') === 'stale') {
        $alerts[] = ['warn', 'A manual job stopped unexpectedly', 'The last '.($job['action'] ?? 'manual').' job did not finish cleanly. Check the log.', 'log'];
    }
    $snap['alerts'] = array_map(fn($a) => ['level' => $a[0], 'title' => $a[1], 'text' => $a[2], 'tab' => $a[3]], $alerts);
    return $snap;
}
