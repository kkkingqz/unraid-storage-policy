<?php
$raw = stream_get_contents(STDIN);
$data = json_decode($raw, true);
if (!is_array($data)) {
    fwrite(STDERR, "storage.policy: invalid Deluge torrent-list JSON\n");
    exit(2);
}
function sp_deluge_content_path(string $downloadLocation, $files): ?string {
    if (!is_array($files) || !$files) return null;
    $paths=[];
    foreach ($files as $file) {
        if (!is_array($file)) return null;
        $path=(string)($file['path'] ?? '');
        if ($path==='' || $path[0]==='/' || str_contains($path, '\\')) return null;
        $parts=explode('/', $path);
        foreach ($parts as $part) if ($part==='' || $part==='.' || $part==='..') return null;
        $paths[]=$parts;
    }
    if (!$paths) return null;
    if (count($paths)===1 && count($paths[0])===1) $relative=$paths[0][0];
    else {
        $relative=$paths[0][0];
        foreach ($paths as $parts) if (($parts[0] ?? '') !== $relative) return null;
    }
    if ($downloadLocation==='/') return '/'.$relative;
    $downloadLocation=rtrim($downloadLocation, '/');
    return $downloadLocation==='' ? $relative : $downloadLocation.'/'.$relative;
}
$out = [];
foreach ($data as $id => $t) {
    if (!is_array($t) || !isset($t['name'])) continue;
    $name = (string)$t['name'];
    $contentPath=sp_deluge_content_path((string)($t['download_location'] ?? ''), $t['files'] ?? null);
    if ($contentPath===null) {
        // Listed without a path: not archived, still paused by the emergency action.
        fwrite(STDERR, "storage.policy: Deluge torrent $id has no unambiguous content path; it is not archived\n");
        $contentPath='';
    }
    $pct = (float)($t['progress'] ?? 0);
    $progress = max(0.0, min(1.0, $pct / 100.0));
    $finished = array_key_exists('is_finished', $t) ? (bool)$t['is_finished'] : $progress >= 0.999999;
    $completedAt = (int)($t['completed_time'] ?? 0);
    if ($completedAt <= 0 && $finished) {
        $seedingTime = (int)($t['seeding_time'] ?? 0);
        if ($seedingTime > 0) $completedAt = max(0, time() - $seedingTime);
    }
    $out[] = [
        'id' => (string)$id,
        'name' => $name,
        'ratio' => (float)($t['ratio'] ?? 0),
        'progress' => $progress,
        'state' => (string)($t['state'] ?? ''),
        'category' => (string)($t['label'] ?? ''),
        'content_path' => $contentPath,
        'size' => (int)($t['total_size'] ?? 0),
        'completed_at' => $completedAt,
        'completed' => $finished,
        'paused' => strcasecmp((string)($t['state'] ?? ''), 'Paused') === 0,
    ];
}
echo json_encode($out, JSON_UNESCAPED_SLASHES | JSON_UNESCAPED_UNICODE);
