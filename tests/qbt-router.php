<?php
// Minimal fake qBittorrent Web API for Storage Policy tests. State: $STATE (JSON).
$stateFile = getenv('QBT_STATE') ?: '/tmp/sp-test/qbt-state.json';
$log = getenv('QBT_LOG') ?: '/tmp/sp-test/qbt.log';
$s = json_decode((string)@file_get_contents($stateFile), true) ?: ['torrents' => []];
$path = parse_url($_SERVER['REQUEST_URI'], PHP_URL_PATH);
file_put_contents($log, $_SERVER['REQUEST_METHOD'].' '.$_SERVER['REQUEST_URI'].' '.json_encode($_POST)."\n", FILE_APPEND);
$save = function() use (&$s, $stateFile) { file_put_contents($stateFile, json_encode($s, JSON_PRETTY_PRINT|JSON_UNESCAPED_SLASHES)); };
$hashes = fn() => array_filter(explode('|', (string)($_POST['hashes'] ?? '')));
switch ($path) {
  case '/api/v2/auth/login':
    if (($_POST['username'] ?? '') === 'admin' && ($_POST['password'] ?? '') === 'secret') { setcookie('SID', 'x'); echo 'Ok.'; } else echo 'Fails.';
    break;
  case '/api/v2/torrents/info':
    $want = isset($_GET['hashes']) ? explode('|', $_GET['hashes']) : null;
    $out = [];
    foreach ($s['torrents'] as $t) if ($want === null || in_array($t['hash'], $want, true)) $out[] = $t;
    header('Content-Type: application/json'); echo json_encode($out, JSON_UNESCAPED_SLASHES);
    break;
  case '/api/v2/torrents/stop':
    foreach ($s['torrents'] as &$t) if (in_array($t['hash'], $hashes(), true)) $t['state'] = $t['amount_left'] === 0 ? 'stoppedUP' : 'stoppedDL';
    unset($t); $save(); break;
  case '/api/v2/torrents/start':
    foreach ($s['torrents'] as &$t) if (in_array($t['hash'], $hashes(), true)) $t['state'] = $t['amount_left'] === 0 ? 'uploading' : 'downloading';
    unset($t); $save(); break;
  case '/api/v2/torrents/delete':
    if (($_POST['deleteFiles'] ?? '') !== 'false') { http_response_code(400); echo 'deleteFiles must be false'; break; }
    $s['torrents'] = array_values(array_filter($s['torrents'], fn($t) => !in_array($t['hash'], $hashes(), true)));
    $save(); break;
  default: http_response_code(404);
}
