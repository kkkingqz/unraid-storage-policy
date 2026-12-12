<?php
$controller = getenv('SP_CONTROLLER_BIN') ?: dirname(__DIR__).'/scripts/controller';

function sp_dashboard_emit(array $payload, int $statusCode = 200): void {
    if (PHP_SAPI !== 'cli') {
        http_response_code($statusCode);
        header('Content-Type: application/json; charset=UTF-8');
        header('Cache-Control: no-store, no-cache, must-revalidate, max-age=0');
        header('Pragma: no-cache');
    }
    echo json_encode($payload, JSON_UNESCAPED_SLASHES), "\n";
}

function sp_dashboard_fail(): void {
    sp_dashboard_emit(['error' => 'status_unavailable'], 503);
    exit(1);
}

if (!is_file($controller) || !is_executable($controller)) {
    sp_dashboard_fail();
}

$out = [];
$rc = 0;
exec(escapeshellarg($controller).' status 2>/dev/null', $out, $rc);
if ($rc !== 0) {
    sp_dashboard_fail();
}

$decoded = json_decode(implode("\n", $out), true);
if (!is_array($decoded)) {
    sp_dashboard_fail();
}

$nullableInt = static function ($value) {
    if ($value === null) return null;
    if (is_int($value)) return $value;
    if (is_string($value) && preg_match('/^[0-9]+$/', $value)) return (int)$value;
    return null;
};
$nullableBool = static function ($value) {
    return is_bool($value) ? $value : null;
};

$manualJob = null;
if (isset($decoded['manual_job']) && is_array($decoded['manual_job'])) {
    $action = isset($decoded['manual_job']['action']) && is_scalar($decoded['manual_job']['action'])
        ? (string)$decoded['manual_job']['action'] : 'unknown';
    $state = isset($decoded['manual_job']['state']) && is_scalar($decoded['manual_job']['state'])
        ? (string)$decoded['manual_job']['state'] : 'unknown';
    $manualJob = ['action' => $action, 'state' => $state];
    foreach (['pid', 'updated_at', 'rc'] as $key) {
        $value = $nullableInt($decoded['manual_job'][$key] ?? null);
        if ($value !== null) $manualJob[$key] = $value;
    }
}

$docroot = dirname(__DIR__, 3);
require_once dirname(__DIR__).'/include/ui.php';
$payload = [
    'snapshot' => sp_ui_snapshot($docroot, null, $decoded),
    'controller' => isset($decoded['controller']) && is_scalar($decoded['controller']) ? (string)$decoded['controller'] : 'unknown',
    'plugin_enabled' => $nullableBool($decoded['plugin_enabled'] ?? null) ?? false,
    'backup_configured' => $nullableBool($decoded['backup_configured'] ?? null) ?? false,
    'array_state_relevant' => $nullableBool($decoded['array_state_relevant'] ?? null) ?? false,
    'mover_running' => $nullableBool($decoded['mover_running'] ?? null) ?? false,
    'mover_schedule_disabled' => $nullableBool($decoded['mover_schedule_disabled'] ?? null),
    'array_active_cached' => $nullableBool($decoded['array_active_cached'] ?? null),
    'cache_percent' => $nullableInt($decoded['cache_percent'] ?? null),
    'torrent_pool_percent' => $nullableInt($decoded['torrent_pool_percent'] ?? null),
    'torrent_emergency' => $nullableBool($decoded['torrent_emergency'] ?? null) ?? false,
    'backup_age_seconds' => $nullableInt($decoded['backup_age_seconds'] ?? null),
    'torrent_ready_count' => $nullableInt($decoded['torrent_ready_count'] ?? null),
    'backup_running' => $nullableBool($decoded['backup_running'] ?? null) ?? false,
    'torrent_archive_running' => $nullableBool($decoded['torrent_archive_running'] ?? null) ?? false,
    'manual_job' => $manualJob,
];

sp_dashboard_emit($payload);
