#!/usr/bin/php
<?php
$action = $argv[1] ?? '';
$requestId = $argv[2] ?? '';
$plugin = dirname(__DIR__);
require_once $plugin.'/include/action-status.php';
$controller = getenv('SP_CONTROLLER_BIN') ?: $plugin.'/scripts/controller';
$torrentClient = getenv('SP_TORRENT_CLIENT_BIN') ?: $plugin.'/torrent/client';
$backupPolicy = getenv('SP_BACKUP_POLICY_BIN') ?: $plugin.'/core/backup-policy.sh';
$config = getenv('STORAGE_POLICY_CONF') ?: '/boot/config/plugins/storage.policy/storage.policy.cfg';
$installRestic = getenv('SP_INSTALL_RESTIC_BIN') ?: $plugin.'/scripts/install-restic';
$jobRunner = getenv('SP_JOB_RUNNER_BIN') ?: $plugin.'/scripts/job-runner';
$checkLayout = getenv('SP_CHECK_LAYOUT_BIN') ?: $plugin.'/scripts/check-layout';
$runtimeDir = getenv('SP_RUNTIME_DIR') ?: '/var/tmp/storage.policy';
$lockDir = getenv('SP_LOCK_DIR') ?: '/var/run/storage.policy';

// True while another process holds the flock on FILE (same lock as flock(1)).
function web_lock_busy($file) {
    if (!is_file($file)) return false;
    $h = @fopen($file, 'r');
    if ($h === false) return false;
    $busy = !flock($h, LOCK_EX | LOCK_NB);
    if (!$busy) flock($h, LOCK_UN);
    fclose($h);
    return $busy;
}

// A job of the same kind already running (scheduled or manual): say so at once
// instead of starting a background job that can only refuse.
function web_refuse_if_busy($lockFile, $what, $runtimeDir, $action, $requestId) {
    if (!web_lock_busy($lockFile)) return false;
    $msg = "Storage Policy ERROR: $what is already running; try again when it has finished.";
    web_emit_line($runtimeDir, $action, $requestId, $msg);
    web_status_finish($requestId, 'error', 4, $msg, $runtimeDir, $action);
    return true;
}

function web_log($runtimeDir, $message) {
    if (!is_dir($runtimeDir)) @mkdir($runtimeDir, 0700, true);
    @chmod($runtimeDir, 0700);
    $line = date('Y-m-d H:i:s').' '.$message."\n";
    @file_put_contents(rtrim($runtimeDir, '/').'/storage-policy.log', $line, FILE_APPEND | LOCK_EX);
}

// Shows a line of an action's output on the page (stdout and the request
// transcript); with $log also in storage-policy.log.
function web_emit_line($runtimeDir, $action, $requestId, $message, $stderr = false, $log = true) {
    $line = rtrim((string)$message, "\r\n");
    $stream = $stderr ? STDERR : STDOUT;
    fwrite($stream, $line."\n");
    if ($requestId !== '') sp_action_status_append_log($requestId, $line."\n");
    if ($log) web_log($runtimeDir, "web action $action: $line");
    if (function_exists('ob_flush')) @ob_flush();
    @flush();
}

function web_status_begin($requestId, $action, $runtimeDir) {
    if ($requestId === '') {
        web_log($runtimeDir, "web action $action started");
        return true;
    }
    if (!sp_action_status_valid_id($requestId)) {
        web_log($runtimeDir, "web action $action failed: invalid request id");
        fwrite(STDERR, "Storage Policy ERROR: invalid action request id\n");
        return false;
    }
    sp_action_status_cleanup(3600);
    if (!sp_action_status_create($requestId, $action)) {
        web_log($runtimeDir, "web action $action failed: could not create request status id=$requestId");
        fwrite(STDERR, "Storage Policy ERROR: could not create action status\n");
        return false;
    }
    if (!sp_action_status_update($requestId, [
        'state' => 'running',
        'started_at' => time(),
        'message' => 'Running…',
    ])) {
        web_log($runtimeDir, "web action $action failed: could not mark request running id=$requestId");
        fwrite(STDERR, "Storage Policy ERROR: could not update action status\n");
        return false;
    }
    web_log($runtimeDir, "web action $action started");
    return true;
}

function web_status_finish($requestId, $state, $rc, $message, $runtimeDir, $action, $label = '') {
    if ($requestId !== '') {
        if (!sp_action_status_update($requestId, [
            'state' => $state,
            'finished_at' => time(),
            'exit_code' => (int)$rc,
            'message' => $message,
        ])) {
            web_log($runtimeDir, "web action $action warning: could not finalize request status id=$requestId");
        }
    }
    // A queued background job logs its own start and result (job-runner).
    if ($state === 'queued') return;
    elseif ($state === 'success') web_log($runtimeDir, "web action $action: ".($label !== '' ? "$label succeeded" : 'succeeded'));
    else web_log($runtimeDir, "web action $action: ".($label !== '' ? "$label failed" : 'failed')." (rc=$rc)");
}

function run_cmd_visible($bin, array $args, $runtimeDir, $action, $successLabel, $requestId) {
    if (!is_file($bin) || !is_executable($bin)) {
        $msg = "Storage Policy ERROR: executable not found: $bin";
        web_emit_line($runtimeDir, $action, $requestId, $msg, true);
        web_status_finish($requestId, 'error', 127, $msg, $runtimeDir, $action);
        return 127;
    }
    $cmd = escapeshellarg($bin);
    foreach ($args as $arg) $cmd .= ' '.escapeshellarg($arg);
    $spec = [
        0 => ['file', '/dev/null', 'r'],
        1 => ['pipe', 'w'],
        2 => ['redirect', 1],
    ];
    $proc = @proc_open($cmd, $spec, $pipes);
    if (!is_resource($proc)) {
        $msg = "Storage Policy ERROR: failed to start: $bin";
        web_emit_line($runtimeDir, $action, $requestId, $msg, true);
        web_status_finish($requestId, 'error', 1, $msg, $runtimeDir, $action);
        return 1;
    }
    // The full output is shown on the page; the log keeps the result, and on
    // failure the lines that say why.
    $lines = [];
    while (($line = fgets($pipes[1])) !== false) {
        web_emit_line($runtimeDir, $action, $requestId, $line, false, false);
        $line = rtrim($line, "\r\n");
        if (trim($line) !== '') $lines[] = $line;
    }
    fclose($pipes[1]);
    $rc = proc_close($proc);
    if ($rc === 0) {
        $msg = "Storage Policy: $successLabel succeeded.";
        web_emit_line($runtimeDir, $action, $requestId, $msg, false, false);
        web_status_finish($requestId, 'success', 0, $msg, $runtimeDir, $action, $successLabel);
        return 0;
    }
    $why = array_values(array_filter($lines, fn($l) => preg_match('/\b(ERROR|FAIL|failed|refus|cannot|not found|invalid|missing|unsafe)/i', $l)));
    foreach (array_slice($why ?: $lines, -5) as $l) web_log($runtimeDir, "web action $action: $l");
    $msg = "Storage Policy ERROR: $successLabel failed (rc=$rc).";
    web_emit_line($runtimeDir, $action, $requestId, $msg, false, false);
    web_status_finish($requestId, 'error', $rc, $msg, $runtimeDir, $action, $successLabel);
    return $rc;
}

function run_background($runner, $action, $runtimeDir, $requestId, array $extra = []) {
    if (!is_file($runner) || !is_executable($runner)) {
        $msg = "Storage Policy ERROR: job runner not found: $runner";
        web_emit_line($runtimeDir, $action, $requestId, $msg);
        web_status_finish($requestId, 'error', 127, $msg, $runtimeDir, $action);
        return 127;
    }
    if (!is_dir($runtimeDir) && !@mkdir($runtimeDir, 0700, true) && !is_dir($runtimeDir)) {
        $msg = "Storage Policy ERROR: cannot create runtime directory: $runtimeDir";
        web_emit_line($runtimeDir, $action, $requestId, $msg);
        web_status_finish($requestId, 'error', 1, $msg, $runtimeDir, $action);
        return 1;
    }
    @chmod($runtimeDir, 0700);
    $nohup = trim((string)@shell_exec('command -v nohup 2>/dev/null'));
    if ($nohup === '') {
        $msg = 'Storage Policy ERROR: nohup is not available';
        web_emit_line($runtimeDir, $action, $requestId, $msg);
        web_status_finish($requestId, 'error', 127, $msg, $runtimeDir, $action);
        return 127;
    }
    try {
        $ack = rtrim($runtimeDir, '/').'/.job-ack-'.bin2hex(random_bytes(12));
    } catch (Throwable $e) {
        $msg = 'Storage Policy ERROR: cannot allocate job acknowledgement token';
        web_emit_line($runtimeDir, $action, $requestId, $msg);
        web_status_finish($requestId, 'error', 1, $msg, $runtimeDir, $action);
        return 1;
    }
    if (@file_put_contents($ack, "waiting\n", LOCK_EX) === false) {
        $msg = 'Storage Policy ERROR: cannot create job acknowledgement token';
        web_emit_line($runtimeDir, $action, $requestId, $msg);
        web_status_finish($requestId, 'error', 1, $msg, $runtimeDir, $action);
        return 1;
    }
    @chmod($ack, 0600);
    $log = rtrim($runtimeDir, '/').'/storage-policy.log';
    $cmd = escapeshellarg($nohup).' '.escapeshellarg($runner).' '.escapeshellarg($action).' '.escapeshellarg($ack);
    foreach ($extra as $arg) $cmd .= ' '.escapeshellarg($arg);
    $cmd .= ' >>'.escapeshellarg($log).' 2>&1 </dev/null & echo $!';
    $out=[]; $rc=0;
    exec($cmd, $out, $rc);
    $pid = trim((string)end($out));
    if ($rc !== 0 || !ctype_digit($pid) || (int)$pid <= 0) {
        @unlink($ack);
        $rc = $rc !== 0 ? $rc : 1;
        $msg = "Storage Policy ERROR: failed to start background job $action";
        web_emit_line($runtimeDir, $action, $requestId, $msg);
        web_status_finish($requestId, 'error', $rc, $msg, $runtimeDir, $action);
        return $rc;
    }
    $state='';
    for ($i=0; $i<200; $i++) {
        clearstatcache(true, $ack);
        if (is_file($ack)) {
            $state=trim((string)@file_get_contents($ack));
            if ($state!=='' && $state!=='waiting') break;
        }
        usleep(25000);
    }
    @unlink($ack);
    if ($state==='busy') {
        $msg = 'Storage Policy ERROR: another manual job is already running';
        web_emit_line($runtimeDir, $action, $requestId, $msg);
        web_status_finish($requestId, 'error', 4, $msg, $runtimeDir, $action);
        return 4;
    }
    if ($state==='started') {
        $msg = "Storage Policy job $action started (PID $pid). Check Status/Log for progress.";
        web_emit_line($runtimeDir, $action, $requestId, $msg, false, false);
        web_status_finish($requestId, 'queued', 0, $msg, $runtimeDir, $action);
        return 0;
    }
    if (is_dir('/proc/'.$pid)) {
        $msg = "Storage Policy job $action started (PID $pid; startup acknowledgement pending). Check Status/Log for progress.";
        web_emit_line($runtimeDir, $action, $requestId, $msg, false, false);
        web_status_finish($requestId, 'queued', 0, $msg, $runtimeDir, $action);
        return 0;
    }
    $msg = "Storage Policy ERROR: background job $action did not acknowledge startup";
    web_emit_line($runtimeDir, $action, $requestId, $msg);
    web_status_finish($requestId, 'error', 1, $msg, $runtimeDir, $action);
    return 1;
}

if (!web_status_begin($requestId, $action, $runtimeDir)) exit(2);

switch ($action) {
    case 'apply':
        if (is_file($config)) @chmod($config, 0600);
        foreach (['last-controller-tick','last-cache-check','last-torrent-check'] as $marker) {
            @unlink(rtrim($runtimeDir, '/').'/'.$marker);
        }
        // The controller cron step follows CONTROLLER_INTERVAL_MINUTES.
        $updateCron = getenv('SP_UPDATE_CRON_BIN') ?: $plugin.'/scripts/update-cron';
        if (is_file($updateCron) && is_executable($updateCron)) {
            $cronOut = []; $cronRc = 0;
            exec(escapeshellarg($updateCron).' 2>&1', $cronOut, $cronRc);
            foreach ($cronOut as $cronLine) web_emit_line($runtimeDir, $action, $requestId, $cronLine);
            if ($cronRc !== 0) web_emit_line($runtimeDir, $action, $requestId, 'Storage Policy WARNING: controller cron schedule was not updated.');
        }
        $msg = 'Storage Policy settings saved. New settings will be evaluated on the next cron tick.';
        web_emit_line($runtimeDir, $action, $requestId, $msg, false, false);
        web_status_finish($requestId, 'success', 0, $msg, $runtimeDir, $action, 'Saving settings');
        exit(0);
    case 'maintenance': exit(run_background($jobRunner, 'maintenance', $runtimeDir, $requestId));
    case 'archive-now':
        if (web_refuse_if_busy("$lockDir/torrent-job.lock", 'a torrent archive job', $runtimeDir, $action, $requestId)) exit(4);
        exit(run_background($jobRunner, 'archive-now', $runtimeDir, $requestId));
    case 'backup-now':
        if (web_refuse_if_busy("$lockDir/backup.lock", 'a backup job', $runtimeDir, $action, $requestId)) exit(4);
        exit(run_background($jobRunner, 'backup-now', $runtimeDir, $requestId));
    case 'test-torrent': exit(run_cmd_visible($torrentClient, ['health'], $runtimeDir, $action, 'Torrent client test', $requestId));
    case 'validate-backup': exit(run_cmd_visible($backupPolicy, ['validate'], $runtimeDir, $action, 'Backup source validation', $requestId));
    case 'init-target': exit(run_cmd_visible($controller, ['init-target'], $runtimeDir, $action, 'Backup target initialization', $requestId));
    case 'test-target': exit(run_cmd_visible($controller, ['check-target'], $runtimeDir, $action, 'Backup target test', $requestId));
    case 'init-repository': exit(run_cmd_visible($controller, ['init-repository'], $runtimeDir, $action, 'Backup repository initialization', $requestId));
    case 'test-repository': exit(run_cmd_visible($controller, ['check-repository'], $runtimeDir, $action, 'Backup repository test', $requestId));
    case 'diagnostics': exit(run_cmd_visible($checkLayout, [], $runtimeDir, $action, 'Diagnostics', $requestId));
    case 'prune-now':
        if (web_refuse_if_busy("$lockDir/backup.lock", 'a backup job', $runtimeDir, $action, $requestId)) exit(4);
        exit(run_background($jobRunner, 'prune-now', $runtimeDir, $requestId));
    case 'list-backups': exit(run_cmd_visible($controller, ['list-backups'], $runtimeDir, $action, 'Reading the backup list', $requestId));
    case 'delete-backup':
    case 'restore':
        // Parameters arrive as #arg[3..6]; checked here and again by the backend.
        $name = (string)($argv[3] ?? ''); $stamp = (string)($argv[4] ?? '');
        $bad = !preg_match('/^[A-Za-z0-9][A-Za-z0-9._-]*$/', $name) || !preg_match('/^[0-9]{8}-[0-9]{6}$/', $stamp);
        if ($action === 'restore') {
            $target = rtrim((string)($argv[5] ?? ''), '/'); $sub = trim((string)($argv[6] ?? ''));
            $mroot = rtrim(getenv('UNRAID_MNT_ROOT') ?: '/mnt', '/');
            $bad = $bad || !str_starts_with($target, $mroot.'/') || !preg_match('#^[A-Za-z0-9._-]+/[^\x00-\x1f]+$#', substr($target, strlen($mroot) + 1)) || str_contains("/$target/", '/../') || preg_match('/[\x00-\x1f]/', $sub) || str_contains("/$sub/", '/../');
        }
        if ($bad) {
            $msg = 'Storage Policy ERROR: invalid backup, folder or path';
            web_emit_line($runtimeDir, $action, $requestId, $msg);
            web_status_finish($requestId, 'error', 2, $msg, $runtimeDir, $action);
            exit(2);
        }
        if (web_refuse_if_busy("$lockDir/backup.lock", 'a backup, clean-up or restore', $runtimeDir, $action, $requestId)) exit(4);
        if ($action === 'delete-backup') exit(run_cmd_visible($controller, ['delete-generation', $name, $stamp], $runtimeDir, $action, "Deleting backup $name/$stamp", $requestId));
        exit(run_background($jobRunner, 'restore', $runtimeDir, $requestId, $sub === '' ? [$name, $stamp, $target] : [$name, $stamp, $target, $sub]));
    case 'install-restic':
        require_once $plugin.'/include/config.php';
        if (!sp_restic_available()) { fwrite(STDERR, "storage.policy: the restic backend is disabled in this version\n"); exit(2); }
        exit(run_background($jobRunner, 'install-restic', $runtimeDir, $requestId));
    default:
        $msg = 'Storage Policy ERROR: unsupported web action';
        web_emit_line($runtimeDir, $action, $requestId, $msg, true);
        web_status_finish($requestId, 'error', 2, $msg, $runtimeDir, $action);
        exit(2);
}
