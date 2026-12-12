<?php
// Filters a `btrfs send` stream (stdin -> stdout) for `btrfs receive`.
//
// Btrfs cannot replace a large xattr in place: the kernel needs room for the
// old and the new value in one leaf at the same time, so replacing e.g. a
// 15 KiB `user.wine.sd` (Wine security descriptor) with another 15 KiB value
// fails with ENOSPC on a 16 KiB-nodesize filesystem, although either value
// fits on its own. An incremental stream carries such a change as a plain
// SET_XATTR, so `btrfs receive` aborts with
//   ERROR: lsetxattr ... user.wine.sd=... failed: No space left on device
//
// Before every large SET_XATTR this filter inserts a SET_XATTR of the same
// name with an empty value. Shrinking (or creating) the xattr always fits,
// and the following real SET_XATTR then replaces a tiny value. The received
// result is identical. Every other command is copied byte for byte.
//
// Only user.* and trusted.* names are touched: an empty value is not valid
// for system.* (ACLs) or security.* (capabilities, SELinux) xattrs.

const SP_SEND_MAGIC = "btrfs-stream\0";
const SP_CMD_SET_XATTR = 13;
const SP_A_XATTR_NAME = 13;
const SP_A_XATTR_DATA = 14;
const SP_A_PATH = 15;
// Values below this size cannot fill a leaf together with the old value.
const SP_LARGE_XATTR = 1024;

function sp_fail(string $msg): never {
    fwrite(STDERR, "send-stream-filter: $msg\n");
    exit(1);
}

function sp_read(int $len, bool $eof_ok = false): ?string {
    $buf = '';
    while (strlen($buf) < $len) {
        $chunk = fread(STDIN, $len - strlen($buf));
        if ($chunk === false || $chunk === '') {
            if (feof(STDIN) && $buf === '' && $eof_ok) return null;
            sp_fail('truncated send stream');
        }
        $buf .= $chunk;
    }
    return $buf;
}

function sp_write(string $buf): void {
    $off = 0;
    $len = strlen($buf);
    while ($off < $len) {
        $n = fwrite(STDOUT, $off === 0 ? $buf : substr($buf, $off));
        if ($n === false || $n === 0) sp_fail('write failed (receiver exited?)');
        $off += $n;
    }
}

// Btrfs uses raw CRC32C with seed 0 and no final inversion. PHP's crc32c is
// the standard one (seed ~0, final ~); by linearity
// raw(0, d) = std(d) XOR std(zeros(len(d))).
function sp_btrfs_crc(string $buf): int {
    $a = hexdec(hash('crc32c', $buf));
    $b = hexdec(hash('crc32c', str_repeat("\0", strlen($buf))));
    return ($a ^ $b) & 0xffffffff;
}

function sp_attr(int $type, string $value): string {
    return pack('vv', $type, strlen($value)) . $value;
}

if (!in_array('crc32c', hash_algos(), true)) sp_fail('php hash crc32c is not available');
// Read a fixed-size header, then copy payloads in large blocks.
stream_set_read_buffer(STDIN, 0);
stream_set_write_buffer(STDOUT, 0);

$header = sp_read(17);
if (substr($header, 0, 13) !== SP_SEND_MAGIC) sp_fail('not a btrfs send stream');
$version = unpack('V', substr($header, 13, 4))[1];
if ($version < 1 || $version > 3) sp_fail("unsupported send stream version $version");
sp_write($header);

while (true) {
    $cmd_hdr = sp_read(10, true);
    if ($cmd_hdr === null) break;
    ['len' => $len, 'cmd' => $cmd] = unpack('Vlen/vcmd', $cmd_hdr);

    if ($cmd !== SP_CMD_SET_XATTR) {
        sp_write($cmd_hdr);
        if ($len > 0) {
            $copied = stream_copy_to_stream(STDIN, STDOUT, $len);
            if ($copied !== $len) sp_fail('truncated send stream or write failed');
        }
        continue;
    }

    $payload = $len > 0 ? sp_read($len) : '';
    $attrs = [];
    for ($off = 0; $off + 4 <= $len;) {
        ['t' => $t, 'l' => $l] = unpack('vt/vl', substr($payload, $off, 4));
        $off += 4;
        if ($off + $l > $len) sp_fail('malformed SET_XATTR attribute');
        $attrs[$t] = substr($payload, $off, $l);
        $off += $l;
    }
    $name = $attrs[SP_A_XATTR_NAME] ?? null;
    $data = $attrs[SP_A_XATTR_DATA] ?? null;
    $path = $attrs[SP_A_PATH] ?? null;
    if ($name !== null && $data !== null && $path !== null
        && strlen($data) >= SP_LARGE_XATTR
        && (str_starts_with($name, 'user.') || str_starts_with($name, 'trusted.'))) {
        $body = sp_attr(SP_A_PATH, $path) . sp_attr(SP_A_XATTR_NAME, $name) . sp_attr(SP_A_XATTR_DATA, '');
        $crc = sp_btrfs_crc(pack('VvV', strlen($body), SP_CMD_SET_XATTR, 0) . $body);
        sp_write(pack('VvV', strlen($body), SP_CMD_SET_XATTR, $crc) . $body);
    }
    sp_write($cmd_hdr . $payload);
}
exit(0);
