<?php
declare(strict_types=1);

function fail(string $message): never {
    fwrite(STDERR, "btrfs-structure: {$message}\n");
    exit(1);
}

function canonical_uuid(string $value): string {
    if (!preg_match('/^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$/D', $value)) {
        fail('invalid UUID');
    }
    return strtolower($value);
}

function safe_relative_path(string $path): void {
    if ($path === '' || $path[0] === '/' || preg_match('/[\x00-\x1f\x7f]/', $path)) {
        fail('unsafe subvolume path');
    }
    foreach (explode('/', $path) as $part) {
        if ($part === '' || $part === '.' || $part === '..') fail('unsafe subvolume path component');
    }
}

function safe_absolute_root(string $path): string {
    if ($path === '' || $path[0] !== '/' || preg_match('/[\x00-\x1f\x7f]/', $path)) fail('unsafe source root');
    return rtrim($path, '/') ?: '/';
}

function parse_inventory_stream(string $sourceRoot, string $fsUuid, string $reserved, array $excluded = []): array {
    $sourceRoot = safe_absolute_root($sourceRoot);
    $fsUuid = canonical_uuid($fsUuid);
    $reserved = trim($reserved, '/');
    safe_relative_path($reserved);
    // Excluded subtrees (e.g. Docker's btrfs storage-driver layers) are left out
    // of the inventory like the reserved snapshot namespace: their subvolumes are
    // neither snapshotted nor sent, and appear as empty directories in the root.
    $skip = [$reserved];
    foreach ($excluded as $rel) {
        $rel = trim((string)$rel, '/');
        safe_relative_path($rel);
        $skip[] = $rel;
    }
    $members = [];
    $seenUuid = [];
    $seenPath = [];
    $lineNo = 0;
    while (($line = fgets(STDIN)) !== false) {
        $lineNo++;
        $line = rtrim($line, "\r\n");
        if ($line === '') fail("empty inventory line {$lineNo}");
        if (preg_match('/[\x00-\x08\x0b\x0c\x0e-\x1f\x7f]/', $line)) fail("control character in inventory line {$lineNo}");
        if (!preg_match('/^ID ([0-9]+) gen ([0-9]+) parent ([0-9]+) top level ([0-9]+) uuid ([0-9A-Fa-f-]{36}) path (.+)$/D', $line, $m)) {
            fail("malformed btrfs subvolume list line {$lineNo}");
        }
        $id = $m[1];
        $uuid = canonical_uuid($m[5]);
        $path = $m[6];
        safe_relative_path($path);
        foreach ($skip as $prefix) {
            if ($path === $prefix || str_starts_with($path, $prefix . '/')) continue 2;
        }
        if (isset($seenUuid[$uuid])) fail('duplicate subvolume UUID');
        if (isset($seenPath[$path])) fail('duplicate subvolume path');
        $seenUuid[$uuid] = true;
        $seenPath[$path] = true;
        $members[] = [
            'key' => 'sv-' . $uuid,
            'kind' => 'nested',
            'uuid' => $uuid,
            'id' => $id,
            'path' => $path,
            'live' => $sourceRoot . '/' . $path,
        ];
    }
    usort($members, static fn(array $a, array $b): int => strcmp($a['path'], $b['path']));
    array_unshift($members, [
        'key' => 'root', 'kind' => 'root', 'uuid' => $fsUuid,
        'id' => '5', 'path' => '.', 'live' => $sourceRoot,
    ]);
    return $members;
}

function read_inventory_tsv(string $file): array {
    if (!is_file($file) || is_link($file) || !is_readable($file)) fail('inventory file unavailable');
    $fh = fopen($file, 'rb');
    if ($fh === false) fail('cannot open inventory file');
    $pairs = [];
    $keys = [];
    $uuids = [];
    $paths = [];
    $rootCount = 0;
    while (($line = fgets($fh)) !== false) {
        $line = rtrim($line, "\r\n");
        $f = explode("\t", $line);
        if (count($f) !== 6) fail('invalid inventory TSV row');
        [$key,$kind,$uuid,$id,$rel,$live] = $f;
        $uuid = canonical_uuid($uuid);
        if ($kind === 'root') {
            if ($key !== 'root' || $id !== '5' || $rel !== '.') fail('invalid root inventory row');
            $rootCount++;
        } elseif ($kind === 'nested') {
            safe_relative_path($rel);
            if ($key !== 'sv-' . $uuid || !ctype_digit($id)) fail('invalid nested inventory row');
        } else fail('unknown inventory member kind');
        if (isset($keys[$key]) || isset($uuids[$uuid]) || isset($paths[$rel])) fail('duplicate inventory identity');
        $keys[$key] = true; $uuids[$uuid] = true; $paths[$rel] = true;
        $pairs[] = $uuid . "\0" . $rel;
    }
    fclose($fh);
    if ($rootCount !== 1) fail('inventory must contain exactly one root');
    sort($pairs, SORT_STRING);
    return $pairs;
}


function valid_member_key(string $key, string $kind, string $identityUuid): void {
    if ($kind === 'root') {
        if ($key !== 'root') fail('invalid root member key');
        return;
    }
    if ($kind !== 'nested' || $key !== 'sv-' . canonical_uuid($identityUuid)) fail('invalid nested member key');
}

function read_manifest_members_tsv(string $file): array {
    if (!is_file($file) || is_link($file) || !is_readable($file)) fail('manifest member TSV unavailable');
    $fh=fopen($file,'rb'); if($fh===false) fail('cannot open manifest member TSV');
    $out=[]; $keys=[]; $identity=[]; $paths=[]; $received=[]; $rootCount=0;
    while(($line=fgets($fh))!==false){
        $line=rtrim($line,"\r\n");
        $f=explode("\t",$line);
        if(count($f)!==6) fail('invalid manifest member TSV row');
        [$key,$kind,$identityUuid,$sourceUuid,$rel,$receivedPath]=$f;
        $identityUuid=canonical_uuid($identityUuid); $sourceUuid=canonical_uuid($sourceUuid);
        valid_member_key($key,$kind,$identityUuid);
        if($kind==='root'){
            if($rel!=='.' || $receivedPath!=='root') fail('invalid root manifest member');
            $rootCount++; $manifestRel='';
        }else{
            safe_relative_path($rel); safe_relative_path($receivedPath);
            if($receivedPath!=='members/'.$key) fail('invalid nested received path');
            $manifestRel=$rel;
        }
        if(isset($keys[$key])||isset($identity[$identityUuid])||isset($paths[$manifestRel])||isset($received[$receivedPath])) fail('duplicate manifest member identity');
        $keys[$key]=1; $identity[$identityUuid]=1; $paths[$manifestRel]=1; $received[$receivedPath]=1;
        $out[]=[
            'key'=>$key,'kind'=>$kind,'identity_uuid'=>$identityUuid,'source_uuid'=>$sourceUuid,
            'relative_path'=>$manifestRel,'received_path'=>$receivedPath,
        ];
    }
    fclose($fh);
    if($rootCount!==1) fail('manifest requires exactly one root member');
    return $out;
}

function manifest_write(string $sourceName,string $sourcePath,string $fsUuid,string $stamp,string $epoch,string $membersFile,string $outFile): void {
    if(!preg_match('/^[A-Za-z0-9][A-Za-z0-9._-]*$/D',$sourceName)) fail('invalid source name');
    $sourcePath=safe_absolute_root($sourcePath); $fsUuid=canonical_uuid($fsUuid);
    if(!preg_match('/^[0-9]{8}-[0-9]{6}$/D',$stamp)) fail('invalid generation stamp');
    if(!ctype_digit($epoch)) fail('invalid generation epoch');
    $members=read_manifest_members_tsv($membersFile);
    $rootMembers=array_values(array_filter($members,static fn($m)=>($m['kind']??'')==='root'));
    if(count($rootMembers)!==1 || ($rootMembers[0]['identity_uuid']??'')!==$fsUuid) fail('root identity UUID does not match filesystem UUID');
    $doc=[
        'schema'=>1,'source_name'=>$sourceName,'source_path'=>$sourcePath,'source_mode'=>'whole-filesystem',
        'filesystem_uuid'=>$fsUuid,'stamp'=>$stamp,'epoch'=>(int)$epoch,'members'=>$members,
    ];
    $json=json_encode($doc,JSON_UNESCAPED_SLASHES|JSON_PRETTY_PRINT);
    if($json===false) fail('cannot encode manifest');
    $tmp=$outFile.'.tmp.'.getmypid();
    if(file_put_contents($tmp,$json."\n",LOCK_EX)===false) fail('cannot write manifest temp file');
    @chmod($tmp,0600);
    if(!rename($tmp,$outFile)){ @unlink($tmp); fail('cannot publish manifest'); }
}

function manifest_validate(string $manifestFile,string $generation,string $expectedName,string $expectedSource,string $expectedStamp): void {
    if(!is_file($manifestFile)||is_link($manifestFile)) fail('manifest unavailable');
    $raw=file_get_contents($manifestFile); $m=json_decode((string)$raw,true);
    if(!is_array($m) || array_keys($m)!==['schema','source_name','source_path','source_mode','filesystem_uuid','stamp','epoch','members']) fail('invalid manifest object');
    if($m['schema']!==1 || $m['source_mode']!=='whole-filesystem') fail('wrong manifest schema/mode');
    if(!is_string($m['source_name'])||$m['source_name']!==$expectedName) fail('wrong manifest source name');
    if(!is_string($m['source_path'])||safe_absolute_root($m['source_path'])!==safe_absolute_root($expectedSource)) fail('wrong manifest source path');
    $filesystemUuid=canonical_uuid((string)$m['filesystem_uuid']);
    if(!is_string($m['stamp'])||$m['stamp']!==$expectedStamp||!preg_match('/^[0-9]{8}-[0-9]{6}$/D',$m['stamp'])) fail('wrong manifest stamp');
    if(!is_int($m['epoch'])||$m['epoch']<0||!is_array($m['members'])) fail('invalid manifest epoch/members');
    $generation=rtrim(safe_absolute_root($generation),'/');
    $keys=[]; $identity=[]; $sourceUuids=[]; $rels=[]; $received=[]; $rootCount=0; $expectedNested=[];
    foreach($m['members'] as $member){
        if(!is_array($member) || array_keys($member)!==['key','kind','identity_uuid','source_uuid','relative_path','received_path']) fail('invalid manifest member object');
        foreach($member as $v) if(!is_string($v)) fail('manifest member values must be strings');
        $key=$member['key']; $kind=$member['kind']; $id=canonical_uuid($member['identity_uuid']); $sourceUuid=canonical_uuid($member['source_uuid']);
        valid_member_key($key,$kind,$id);
        $rel=$member['relative_path']; $rp=$member['received_path'];
        if($kind==='root'){
            if($rel!==''||$rp!=='root') fail('invalid root manifest mapping');
            if($id!==$filesystemUuid) fail('root identity UUID does not match filesystem UUID');
            $rootCount++;
        } else {
            safe_relative_path($rel); safe_relative_path($rp);
            if($rp!=='members/'.$key) fail('invalid nested manifest mapping');
            $expectedNested[$key]=true;
        }
        if(isset($keys[$key])||isset($identity[$id])||isset($sourceUuids[$sourceUuid])||isset($rels[$rel])||isset($received[$rp])) fail('duplicate manifest member');
        $keys[$key]=1; $identity[$id]=1; $sourceUuids[$sourceUuid]=1; $rels[$rel]=1; $received[$rp]=1;
        $full=$generation.'/'.$rp;
        if(!is_dir($full)||is_link($full)) fail('manifest received member missing');
    }
    if($rootCount!==1) fail('manifest must contain one root');
    $top=array_values(array_diff(scandir($generation)?:[],['.','..'])); sort($top);
    if($top!==['manifest.json','members','root']) fail('unknown top-level generation content');
    if(!is_dir($generation.'/members')||is_link($generation.'/members')) fail('members directory unavailable');
    $actual=array_values(array_diff(scandir($generation.'/members')?:[],['.','..'])); sort($actual);
    $want=array_keys($expectedNested); sort($want);
    if($actual!==$want) fail('unknown or missing nested generation member');
}

$mode = $argv[1] ?? '';
if ($mode === 'parse-inventory') {
    if ($argc < 5) fail('usage: parse-inventory SOURCE_ROOT FS_UUID RESERVED_REL [EXCLUDED_REL...]');
    foreach (parse_inventory_stream($argv[2], $argv[3], $argv[4], array_slice($argv, 5)) as $m) {
        echo implode("\t", [$m['key'],$m['kind'],$m['uuid'],$m['id'],$m['path'],$m['live']]), "\n";
    }
    exit(0);
}
if ($mode === 'compare-inventory') {
    if ($argc !== 4) fail('usage: compare-inventory FILE_A FILE_B');
    exit(read_inventory_tsv($argv[2]) === read_inventory_tsv($argv[3]) ? 0 : 1);
}
if ($mode === 'manifest-write') {
    if ($argc !== 9) fail('usage: manifest-write SOURCE_NAME SOURCE_PATH FS_UUID STAMP EPOCH MEMBERS_TSV OUT');
    manifest_write($argv[2],$argv[3],$argv[4],$argv[5],$argv[6],$argv[7],$argv[8]);
    exit(0);
}
if ($mode === 'manifest-validate') {
    if ($argc !== 7) fail('usage: manifest-validate MANIFEST GENERATION SOURCE_NAME SOURCE_PATH STAMP');
    manifest_validate($argv[2],$argv[3],$argv[4],$argv[5],$argv[6]);
    exit(0);
}
fail('unknown mode');
