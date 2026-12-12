<?php
// Minimal fake Deluge Web JSON-RPC for Storage Policy tests.
$stateFile = getenv('DELUGE_STATE') ?: '/tmp/sp-test/deluge-state.json';
$log = getenv('DELUGE_LOG') ?: '/tmp/sp-test/deluge.log';
$s = json_decode((string)@file_get_contents($stateFile), true) ?: ['torrents' => new stdClass, 'connected' => false];
$req = json_decode(file_get_contents('php://input'), true) ?: [];
$m = $req['method'] ?? ''; $p = $req['params'] ?? [];
file_put_contents($log, $m.' '.json_encode($p)."\n", FILE_APPEND);
$res = null; $err = null;
$save = function() use (&$s, $stateFile) { file_put_contents($stateFile, json_encode($s, JSON_PRETTY_PRINT|JSON_UNESCAPED_SLASHES)); };
switch ($m) {
  case 'auth.login': $res = ($p[0] ?? '') === 'secret'; break;
  case 'web.connected': $res = (bool)$s['connected']; break;
  case 'web.get_hosts': $res = [['h-offline', '10.0.0.9', 58846, 'x'], ['h-local', '127.0.0.1', 58846, 'localclient']]; break;
  case 'web.get_host_status': $res = [$p[0], ($p[0] === 'h-local') ? 'Online' : 'Offline', '2.1.1']; break;
  case 'web.connect': if (($p[0] ?? '') === 'h-local') { $s['connected'] = true; $save(); } $res = []; break;
  case 'core.get_torrents_status': $res = $s['torrents']; break;
  case 'core.get_torrent_status': $res = ['state' => $s['torrents'][$p[0]]['state'] ?? '']; break;
  case 'core.pause_torrent': if (isset($s['torrents'][$p[0]])) { $s['torrents'][$p[0]]['state'] = 'Paused'; $save(); } break;
  case 'core.resume_torrent': if (isset($s['torrents'][$p[0]])) { $s['torrents'][$p[0]]['state'] = ($s['torrents'][$p[0]]['is_finished'] ? 'Seeding' : 'Downloading'); $save(); } break;
  case 'core.remove_torrent':
    if (($p[1] ?? null) !== false) { $err = ['message' => 'remove_data must be false', 'code' => 1]; break; }
    unset($s['torrents'][$p[0]]); if (!$s['torrents']) $s['torrents'] = new stdClass; $save(); $res = true; break;
  default: $err = ['message' => "unknown method $m", 'code' => 2];
}
header('Content-Type: application/json');
echo json_encode(['result' => $res, 'error' => $err, 'id' => $req['id'] ?? 0], JSON_UNESCAPED_SLASHES);
