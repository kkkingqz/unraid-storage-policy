<?php
$raw = stream_get_contents(STDIN);
$data = json_decode($raw, true);
if (!is_array($data)) {
    fwrite(STDERR, "storage.policy: invalid qBittorrent torrent-list JSON\n");
    exit(2);
}
$out = [];
foreach ($data as $t) {
    if (!is_array($t) || !isset($t['hash'], $t['name'], $t['content_path'])) continue;
    // A multi-file torrent without a root folder reports its save path as
    // content_path: that directory is shared with other downloads and is never
    // treated as this torrent's payload (listed without a path: not archived,
    // still paused by the emergency action).
    $contentPath = (string)$t['content_path'];
    $content = rtrim($contentPath, '/');
    foreach (['save_path', 'download_path'] as $k) {
        $dir = rtrim((string)($t[$k] ?? ''), '/');
        if ($dir !== '' && $content === $dir) {
            fwrite(STDERR, "storage.policy: qBittorrent torrent {$t['hash']} has no root folder (content path is its save directory); it is not archived\n");
            $contentPath = '';
            break;
        }
    }
    $progress = (float)($t['progress'] ?? 0);
    $hasAmountLeft = array_key_exists('amount_left', $t);
    $amountLeft = $hasAmountLeft ? (int)$t['amount_left'] : null;
    $completed = $hasAmountLeft ? ($amountLeft === 0) : ($progress >= 1.0);
    $out[] = [
        'id' => (string)$t['hash'],
        'name' => (string)$t['name'],
        'ratio' => (float)($t['ratio'] ?? 0),
        'progress' => $progress,
        'state' => (string)($t['state'] ?? ''),
        'category' => (string)($t['category'] ?? ''),
        'content_path' => $contentPath,
        'size' => (int)($t['size'] ?? 0),
        'completed_at' => (int)($t['completion_on'] ?? 0),
        'completed' => $completed,
        'paused' => (bool)preg_match('/^(paused|stopped)/i', (string)($t['state'] ?? '')),
    ];
}
echo json_encode($out, JSON_UNESCAPED_SLASHES | JSON_UNESCAPED_UNICODE);
