<?php
// The restic backend is disabled for now; SP_RESTIC_AVAILABLE=yes re-enables it (tests).
function sp_restic_available() {
    return getenv('SP_RESTIC_AVAILABLE') === 'yes';
}

function sp_web_decode_value($value) {
    if (is_string($value) && strncmp($value, 'b64:', 4) === 0) {
        $decoded = base64_decode(substr($value, 4), true);
        return $decoded === false ? '' : $decoded;
    }
    return is_scalar($value) ? (string)$value : '';
}

function sp_web_read_config($path) {
    $raw = @parse_ini_file($path, false, INI_SCANNER_RAW);
    if (!is_array($raw)) return [];
    $out = [];
    foreach ($raw as $key => $value) {
        $out[(string)$key] = sp_web_decode_value($value);
    }
    return $out;
}
