<?php
$rawRoot = trim((string)(getenv('SP_TORRENT_CONTAINER_ROOT') ?: ''));
$root = $rawRoot === '/' ? '/' : rtrim($rawRoot, '/');
$host = rtrim(trim((string)(getenv('SP_TORRENT_HOST_ROOT') ?: '')), '/');
if ($root === '' || $host === '') { fwrite(STDERR, "storage.policy: torrent path roots are not configured\n"); exit(2); }
$data = json_decode(stream_get_contents(STDIN), true);
if (!is_array($data)) { fwrite(STDERR, "storage.policy: adapter returned invalid JSON\n"); exit(2); }
$out=[];
// Torrents whose content is not below the mapped root (or that have no usable
// content path) stay in the list with an empty host_content_path: they are never
// archived, but the torrent-pool emergency still pauses them.
$hostPath=static function(string $p) use ($root, $host): string {
    if ($root === '/') {
        // Exact filesystem root is intentionally out of scope: deleting it would delete the whole mapped tree.
        if ($p === '/' || !str_starts_with($p, '/')) return '';
        $rel=ltrim($p, '/');
    } else {
        if ($p === $root || !str_starts_with($p, $root.'/')) return '';
        $rel=substr($p, strlen($root)+1);
    }
    if ($rel==='' || str_contains("/$rel/", '/../') || str_contains("/$rel/", '/./')) return '';
    return $host.'/'.$rel;
};
foreach ($data as $t) {
    if (!is_array($t)) continue;
    $t['host_content_path']=$hostPath((string)($t['content_path']??''));
    $out[]=$t;
}
echo json_encode($out, JSON_UNESCAPED_SLASHES|JSON_UNESCAPED_UNICODE);
