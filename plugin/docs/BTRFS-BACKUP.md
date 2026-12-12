# Btrfs send/receive backup backend

Storage Policy can back up either an explicit Btrfs subvolume or an entire Btrfs pool/filesystem to a Btrfs-formatted direct Unraid ARRAY data disk using `btrfs send` / `btrfs receive`.

The whole-filesystem mode is designed for normal Unraid pool layouts where shares are ordinary directories in the top-level Btrfs filesystem and where nested Btrfs subvolumes may appear dynamically, for example Docker layers below `system/docker/btrfs/subvolumes/`.

## Source syntax

`BACKUP_SOURCES` uses the existing `name|path` format.

Whole Btrfs filesystem/pool:

```text
name|/mnt/pool
```

Explicit Btrfs subvolume:

```text
name|/mnt/pool/subvolume
```

Example for the target server configuration:

```text
nvm|/mnt/nvm
nvmtwo|/mnt/nvmtwo
ssdintel|/mnt/ssdintel
ssd|/mnt/ssd
```

With `BACKUP_BACKEND=btrfs-send`, `/mnt/<pool>` means **whole-filesystem mode**. Storage Policy snapshots and transfers the Btrfs top-level subvolume plus every nested Btrfs subvolume as one logical generation.

An explicit `/mnt/<pool>/<subvolume>` entry keeps the legacy single-subvolume behavior. A single-subvolume source is still rejected if it contains nested Btrfs subvolumes or nested/bind mounts, because such content would otherwise be omitted silently.

Whole-filesystem sources are deliberately rejected by the `restic` backend in this release. Use `btrfs-send` for `/mnt/<pool>` sources.

## Requirements

For a whole-filesystem source Storage Policy requires:

- the path is exactly a direct `/mnt/<pool>` mount root;
- filesystem type is Btrfs;
- `findmnt` reports `FSROOT=/`;
- nested mounts are classified fail-closed: canonical mounts from the same Btrfs filesystem are allowed even when the mountpoint is a transparent ordinary directory rather than a subvolume; foreign filesystems, another Btrfs UUID and non-canonical alias/bind mounts are rejected;
- source and receive target do not overlap;
- the reserved `.snapshots/storage.policy` namespace is not part of the user inventory;
- every nested Btrfs subvolume has a valid canonical UUID and path;
- inventory parsing and runtime UUID revalidation both succeed.

For an explicit single-subvolume source Storage Policy additionally requires the selected path itself to be a real Btrfs subvolume and to contain no nested Btrfs subvolumes or nested/bind mounts.

## Backup destination

Select **Backup destination** in WebGUI or configure:

```ini
BACKUP_BACKEND="btrfs-send"
BTRFS_BACKUP_ROOT="/mnt/disk6/BACKUPS/storage-policy"
```

The receive root must be a dedicated strict child of a direct Unraid ARRAY data-disk mount `/mnt/diskN/...`.

Storage Policy resolves Unraid disk identity from the cached row `name=` field, so both quoted section headers such as `["disk6"]` and unquoted headers are supported.

The selected data disk must:

- be present in cached Unraid state as a Data disk;
- be mounted as Btrfs;
- be mounted at Btrfs top level (`FSROOT=/`);
- contain no nested mount crossing on the receive path.

Do not use `/mnt/user`, `/mnt/user0`, a pool path, the array disk root itself, or a raw `/dev/*` path as `BTRFS_BACKUP_ROOT`.

## Initialize the destination

From WebGUI use **Initialize backup target**, or:

```bash
/usr/local/emhttp/plugins/storage.policy/scripts/controller init-target
```

Initialization accepts an empty directory or an already initialized Storage Policy target. A non-empty uninitialized directory is refused.

The backend owns these private paths:

```text
<BTRFS_BACKUP_ROOT>/.storage-policy-btrfs-backup
<BTRFS_BACKUP_ROOT>/.storage-policy/
<BTRFS_BACKUP_ROOT>/.storage-policy/incoming/
<BTRFS_BACKUP_ROOT>/.storage-policy/sources/
```

## Whole-filesystem inventory

For `/mnt/<pool>` Storage Policy captures a strict inventory using Btrfs UUIDs.

Logical members are:

```text
root                         -> top-level Btrfs filesystem
sv-<subvolume-uuid>          -> each nested Btrfs subvolume
```

The root identity is the filesystem UUID. Nested member identity is the Btrfs subvolume UUID, so a path rename does not break the incremental chain for that member.

The inventory is captured twice around the snapshot phase:

```text
Inventory A
  -> create read-only snapshots for root and every nested member
Inventory B
  -> compare A and B
```

If a nested subvolume is added, removed, recreated, or otherwise changes identity while snapshots are being captured, the logical generation is aborted and its transaction-owned snapshots are cleaned safely.

### Docker nested subvolumes

A whole source such as:

```text
ssdintel|/mnt/ssdintel
```

automatically includes nested Docker Btrfs subvolumes such as:

```text
/mnt/ssdintel/system/docker/btrfs/subvolumes/<docker-id>
```

They do not need to be entered manually in `BACKUP_SOURCES`.

A pool with no nested subvolumes still creates a valid one-member whole generation containing only `root`.

## Snapshot and hook timing

For each logical source:

1. PRE hook runs;
2. inventory is captured;
3. read-only source snapshots are created;
4. inventory is captured again and must match;
5. POST hook runs;
6. long `btrfs send` / `btrfs receive` begins.

Therefore services only need to remain quiesced during inventory/snapshot capture, not for the entire transfer.

If Docker or another service creates/removes subvolumes frequently, use the PRE/POST hooks to quiesce that service during the short snapshot phase.

## First whole-filesystem generation

Each member is sent independently into plugin-owned staging:

```text
<BTRFS_BACKUP_ROOT>/.storage-policy/incoming/<source>-<stamp>/
├── root
└── members/
    ├── sv-<uuid>
    └── ...
```

For the first generation each member uses a full stream:

```text
btrfs send CURRENT | btrfs receive STAGING_PARENT
```

After each receive Storage Policy verifies the source snapshot UUID against the received subvolume `Received UUID`.

The logical generation is not published until **every member** has been received and verified.

## Atomic generation and manifest

A successful whole-filesystem generation is:

```text
<BTRFS_BACKUP_ROOT>/<source>/<stamp>/
├── manifest.json
├── root
└── members/
    ├── sv-<uuid>
    └── ...
```

`manifest.json` records the logical source, filesystem UUID, timestamp, and the mapping between each member identity and its original relative path.

Storage Policy validates the complete staging tree and `manifest.json`, then performs one staging-directory rename into the final `<source>/<stamp>` path. A partial receive is therefore never exposed as a successful whole generation.

Unknown files, unknown subvolumes, malformed manifests, unsafe paths, UUID mismatches, or staging/final collisions fail closed.

## Incremental whole-filesystem generations

Storage Policy maintains one incremental parent pair **per physical member**.

For an unchanged member:

```text
btrfs send -p OLD CURRENT | btrfs receive STAGING_PARENT
```

Member lifecycle rules:

- unchanged UUID, unchanged path -> incremental;
- unchanged UUID, renamed path -> incremental and new path is recorded in the next manifest;
- new UUID -> full send;
- old path reused by a different UUID -> old member is retired, new member gets full send;
- removed UUID -> omitted from the new generation and its old source parent is retired only after the new generation commits.

In stable idle state there is at most one retained source-side incremental parent snapshot per member. During a transfer old and current snapshots may briefly coexist. Recovery converges before another snapshot is allowed for an unresolved member, preventing unbounded source snapshot accumulation.

For a pool containing root + 105 Docker subvolumes, a stable whole-source chain may therefore retain 106 source parent snapshots: one per member, not 106 per backup generation.

## Swap files and large xattrs

Btrfs refuses to snapshot a subvolume that holds an active swap file (`Could not create subvolume: Text file busy`). Whole-filesystem sources therefore leave out every subvolume that holds a swap file listed in `/proc/swaps`; diagnostics lists them. A swap file in the top-level subvolume cannot be left out and fails that source with a clear message: move it into its own subvolume.

The kernel cannot replace an xattr in place when the old and the new value do not fit in one 16 KiB leaf together (for example Wine's ~15 KiB `user.wine.sd`), so an incremental receive of such a change used to fail with `lsetxattr ... No space left on device`. Every stream now passes through `backup/send-stream-filter.php`, which puts an empty-value `set_xattr` before each `user.*`/`trusted.*` xattr of 1 KiB or more. The received snapshot is identical to the source; all other commands are copied byte for byte.

## Crash recovery

Whole-filesystem transactions are persisted below:

```text
/boot/config/plugins/storage.policy/state/btrfs-send/whole/<source>/
├── parents/
└── transaction/
```

Recovery runs before new snapshots are created, separately for each source: a source whose recovery fails is reported (`recovery of the previous backup: ...`) and skipped, and the other sources are still backed up. Each source records its last success and last failure in `state/sources/<name>.last-success` / `<name>.last-failure`.

It can converge these cases without publishing an incomplete generation:

- failure after only some members were received;
- failure after all receives but before `manifest.json`;
- failure after manifest creation but before atomic final rename;
- failure after final rename but during parent reconciliation;
- partial source-parent retirement during a mode/path/root transition.

Already verified received members can be reused. Unknown or ambiguous staging content is preserved and causes a fail-closed stop rather than recursive deletion.

The recovery guarantee here is **process-crash/kill recovery from states that reached the filesystem**. Storage Policy uses atomic rename for transaction publication and state-file replacement, but it does not issue a complete file+directory `fsync` protocol for every state transition. Therefore strict durability of the most recent state write across sudden power loss is not claimed. After an unclean power-loss event, run diagnostics/manual backup first and preserve any unknown state/staging content for review.

## Retention

`KEEP_DAILY`, `KEEP_WEEKLY`, `KEEP_MONTHLY`, and `KEEP_YEARLY` select whole logical generations using the same calendar-union rules as legacy single-subvolume backup.

A whole generation is deleted only after its manifest and exact tree are revalidated. Nested received subvolumes are deleted before the root received subvolume. Unknown content blocks prune before destructive deletion begins.

Deletion is restartable: before the first destructive step, Storage Policy writes a private deletion plan tied to the source name, exact generation and backup root. If deletion is interrupted after only some members were removed, the next run validates the remaining tree against that plan and resumes. A pending deletion plan also blocks switching to another `BTRFS_BACKUP_ROOT` until the delete converges on its original root, preventing the old generation from being mistaken for an already-finished delete.

Every generation referenced by an active incremental parent is protected even if normal retention would otherwise expire it.

Mixed history is supported: old legacy single-subvolume generations and new whole-filesystem generations can coexist under the same logical source history during migration.

## Source mode/path/destination transitions

With no active transaction, changing:

```text
single-subvolume -> whole-filesystem
whole-filesystem -> single-subvolume
whole source path or BTRFS_BACKUP_ROOT
```

retires the previous source-side parent chain safely. The next generation starts with full sends appropriate to the new binding.

If an active transaction exists, Storage Policy fails closed and requires recovery before accepting the topology change.

## Inspect and diagnose sources

The runtime source inspector reports mode and member count:

```bash
/usr/local/emhttp/plugins/storage.policy/core/backup-policy.sh inspect-sources
```

Diagnostics may show, for example:

```text
nvm: whole-filesystem, 1 member
nvmtwo: whole-filesystem, 1 member
ssdintel: whole-filesystem, 106 members
ssd: whole-filesystem, 1 member
```

The count is dynamic because nested Docker subvolumes may change over time.

## Restore individual files

A whole generation is directly readable. For a file that belongs to the top-level/root member:

```bash
cp -a \
  /mnt/disk6/BACKUPS/storage-policy/nvm/20260914-030000/root/path/to/file \
  /mnt/user/RESTORE/
```

A file living inside a nested subvolume is under the corresponding `members/sv-<uuid>` received subvolume. Use `manifest.json` to map that member back to its original relative path.

## Restore an explicit single subvolume

Legacy single-subvolume generations remain normal read-only received subvolumes and can be sent back to a Btrfs filesystem in the usual way:

```bash
btrfs send /mnt/disk6/BACKUPS/storage-policy/appdata/20260914-030000 \
  | btrfs receive /mnt/nvm/restore-staging
```

Validate the received data before replacing a live path.

## Restore a complete whole-filesystem generation

A whole-filesystem generation represents **filesystem content and subvolume topology**, not a physical disk image.

Use this deterministic procedure:

1. stop/quiesce services that own the destination data;
2. validate `manifest.json` against the selected generation before restoring;
3. restore/copy the `root` member into a new or otherwise prepared Btrfs filesystem root;
4. sort nested members by ascending recorded `relative_path` depth;
5. create required ordinary parent directories for each nested member;
6. for each member, use the received subvolume identified by its member key and restore/snapshot/send it into the relative path recorded in `manifest.json`;
7. validate that every manifest member exists at the intended restored path and that application ownership/permissions are correct;
8. only after validation, switch services to the restored data.

Do not restore directly over live Docker/application data without a rollback copy and service shutdown.

### What whole-filesystem backup does not restore

Whole-filesystem Btrfs backup is **not block-level disk imaging**. It does not recreate:

- the partition table;
- the original filesystem UUID;
- physical device topology;
- the original Btrfs allocation/profile layout;
- qgroup configuration;
- Unraid mount configuration.

Create/format/mount the replacement storage first, then restore the backed-up content/subvolume topology into it.

## Restic backend

Restic remains available for explicit subvolume sources. Existing installations upgraded from versions that predate backend selection keep restic explicitly so an upgrade never changes backup format silently.

Whole `/mnt/<pool>` sources are rejected with restic in this release because restic would not preserve nested Btrfs subvolume topology with the same semantics as the whole-filesystem Btrfs backend.
