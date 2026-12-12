<?php
require_once dirname(__DIR__).'/include/action-status.php';

function sp_action_status_emit(array $payload, int $statusCode = 200): void {
    if (PHP_SAPI !== 'cli') {
        http_response_code($statusCode);
        header('Content-Type: application/json; charset=UTF-8');
        header('Cache-Control: no-store, no-cache, must-revalidate, max-age=0');
        header('Pragma: no-cache');
    }
    echo json_encode($payload, JSON_UNESCAPED_SLASHES), "\n";
}

$id = isset($_GET['id']) && is_string($_GET['id']) ? $_GET['id'] : '';
if (!sp_action_status_valid_id($id)) {
    sp_action_status_emit(['error' => 'invalid_request_id'], 400);
    exit(2);
}

sp_action_status_cleanup(3600);
$status = sp_action_status_read($id);
if ($status === null) {
    sp_action_status_emit(['error' => 'not_found'], 404);
    exit(1);
}
$output = sp_action_status_read_log($id);
if ($output === null) {
    sp_action_status_emit(['error' => 'status_unavailable'], 503);
    exit(1);
}
$status['output'] = $output;
sp_action_status_emit($status);
exit(0);
