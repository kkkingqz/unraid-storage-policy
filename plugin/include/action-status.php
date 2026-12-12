<?php

function sp_action_status_dir(): string {
    $override = getenv('SP_ACTION_STATUS_DIR');
    if (is_string($override) && $override !== '') return rtrim($override, '/');
    return '/var/tmp/storage.policy/web-actions';
}

function sp_action_status_valid_id(string $id): bool {
    return preg_match('/^[0-9a-f]{8}-[0-9a-f]{4}-4[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$/D', $id) === 1;
}

function sp_action_status_new_id(): string {
    $bytes = random_bytes(16);
    $bytes[6] = chr((ord($bytes[6]) & 0x0f) | 0x40);
    $bytes[8] = chr((ord($bytes[8]) & 0x3f) | 0x80);
    $hex = bin2hex($bytes);
    return substr($hex, 0, 8).'-'.substr($hex, 8, 4).'-'.substr($hex, 12, 4).'-'.substr($hex, 16, 4).'-'.substr($hex, 20, 12);
}

function sp_action_status_valid_action(string $action): bool {
    return preg_match('/^[a-z0-9][a-z0-9-]{0,63}$/D', $action) === 1;
}

function sp_action_status_valid_state(string $state): bool {
    return in_array($state, ['submitted', 'running', 'success', 'error', 'queued'], true);
}

function sp_action_status_ensure_dir(): bool {
    $dir = sp_action_status_dir();
    if (!is_dir($dir) && !@mkdir($dir, 0700, true) && !is_dir($dir)) return false;
    @chmod($dir, 0700);
    return is_dir($dir);
}

function sp_action_status_json_path(string $id): ?string {
    if (!sp_action_status_valid_id($id)) return null;
    return sp_action_status_dir().'/'.$id.'.json';
}

function sp_action_status_log_path(string $id): ?string {
    if (!sp_action_status_valid_id($id)) return null;
    return sp_action_status_dir().'/'.$id.'.log';
}

function sp_action_status_atomic_write(string $path, string $contents): bool {
    $dir = dirname($path);
    try {
        $suffix = bin2hex(random_bytes(8));
    } catch (Throwable $e) {
        return false;
    }
    $tmp = $dir.'/.tmp-'.basename($path).'-'.$suffix;
    if (@file_put_contents($tmp, $contents, LOCK_EX) === false) {
        @unlink($tmp);
        return false;
    }
    @chmod($tmp, 0600);
    if (!@rename($tmp, $path)) {
        @unlink($tmp);
        return false;
    }
    @chmod($path, 0600);
    return true;
}

function sp_action_status_atomic_create(string $path, string $contents): bool {
    $dir = dirname($path);
    try {
        $suffix = bin2hex(random_bytes(8));
    } catch (Throwable $e) {
        return false;
    }
    $tmp = $dir.'/.tmp-create-'.basename($path).'-'.$suffix;
    if (@file_put_contents($tmp, $contents, LOCK_EX) === false) {
        @unlink($tmp);
        return false;
    }
    @chmod($tmp, 0600);
    if (!@link($tmp, $path)) {
        @unlink($tmp);
        return false;
    }
    @unlink($tmp);
    @chmod($path, 0600);
    return true;
}

function sp_action_status_create(string $id, string $action): bool {
    if (!sp_action_status_valid_id($id) || !sp_action_status_valid_action($action)) return false;
    if (!sp_action_status_ensure_dir()) return false;
    $now = time();
    $payload = [
        'id' => $id,
        'action' => $action,
        'state' => 'submitted',
        'created_at' => $now,
        'started_at' => null,
        'finished_at' => null,
        'exit_code' => null,
        'message' => null,
        'field' => null,
    ];
    $json = json_encode($payload, JSON_UNESCAPED_SLASHES | JSON_PRETTY_PRINT);
    if (!is_string($json)) return false;
    return sp_action_status_atomic_create(sp_action_status_dir().'/'.$id.'.json', $json."\n");
}

function sp_action_status_read(string $id): ?array {
    $path = sp_action_status_json_path($id);
    if ($path === null || !is_file($path)) return null;
    $raw = @file_get_contents($path);
    if (!is_string($raw)) return null;
    $decoded = json_decode($raw, true);
    if (!is_array($decoded)) return null;
    if (($decoded['id'] ?? null) !== $id) return null;
    if (!isset($decoded['action']) || !is_string($decoded['action']) || !sp_action_status_valid_action($decoded['action'])) return null;
    if (!isset($decoded['state']) || !is_string($decoded['state']) || !sp_action_status_valid_state($decoded['state'])) return null;
    return $decoded;
}

function sp_action_status_update(string $id, array $patch): bool {
    if (!sp_action_status_valid_id($id) || $patch === []) return false;
    $allowed = ['state', 'started_at', 'finished_at', 'exit_code', 'message', 'field'];
    foreach ($patch as $key => $value) {
        if (!in_array($key, $allowed, true)) return false;
        if ($key === 'state' && (!is_string($value) || !sp_action_status_valid_state($value))) return false;
        if (($key === 'started_at' || $key === 'finished_at') && !($value === null || is_int($value))) return false;
        if ($key === 'exit_code' && !($value === null || is_int($value))) return false;
        if (($key === 'message' || $key === 'field') && !($value === null || is_string($value))) return false;
    }
    $current = sp_action_status_read($id);
    if ($current === null) return false;
    foreach ($patch as $key => $value) $current[$key] = $value;
    $json = json_encode($current, JSON_UNESCAPED_SLASHES | JSON_PRETTY_PRINT);
    if (!is_string($json) || !sp_action_status_ensure_dir()) return false;
    $path = sp_action_status_json_path($id);
    return $path !== null && sp_action_status_atomic_write($path, $json."\n");
}

function sp_action_status_append_log(string $id, string $text): bool {
    $path = sp_action_status_log_path($id);
    if ($path === null || sp_action_status_read($id) === null || !sp_action_status_ensure_dir()) return false;
    if (@file_put_contents($path, $text, FILE_APPEND | LOCK_EX) === false) return false;
    @chmod($path, 0600);
    return true;
}

function sp_action_status_read_log(string $id): ?string {
    $path = sp_action_status_log_path($id);
    if ($path === null) return null;
    if (!is_file($path)) return '';
    $raw = @file_get_contents($path);
    return is_string($raw) ? $raw : null;
}

function sp_action_status_cleanup(int $ttlSeconds = 3600, ?int $now = null): int {
    if ($ttlSeconds < 1) return 0;
    $dir = sp_action_status_dir();
    if (!is_dir($dir)) return 0;
    $now = $now ?? time();
    $cutoff = $now - $ttlSeconds;
    $requests = [];
    foreach (glob($dir.'/*') ?: [] as $path) {
        $name = basename($path);
        if (!preg_match('/^([0-9a-f]{8}-[0-9a-f]{4}-4[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12})\.(json|log)$/D', $name, $m)) continue;
        $id = $m[1];
        $mtime = @filemtime($path);
        if (!is_int($mtime)) continue;
        if (!isset($requests[$id]) || $mtime > $requests[$id]) $requests[$id] = $mtime;
    }
    $removed = 0;
    foreach ($requests as $id => $latestMtime) {
        if ($latestMtime > $cutoff) continue;
        foreach (['json', 'log'] as $ext) {
            $path = $dir.'/'.$id.'.'.$ext;
            if (is_file($path) && @unlink($path)) $removed++;
        }
    }
    return $removed;
}
