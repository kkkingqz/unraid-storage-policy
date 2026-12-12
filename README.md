# Storage Policy for Unraid

An Unraid 7.2.1+ plugin that runs three storage chores while waking the array as rarely as possible:

- **Write cache** — starts Unraid's own mover when a cache pool fills up to a threshold (instead of on a fixed schedule).
- **Torrents** — when a seeding torrent reaches a ratio or a seeding-time limit, pauses it, copies it to an array-only share, verifies the copy, deletes it from the torrent pool and removes it from qBittorrent or Deluge (files are never deleted through the client).
- **Backup** — read-only Btrfs snapshots of whole pools (with every nested subvolume) or single subvolumes, sent incrementally with `btrfs send/receive` to a Btrfs array disk; retention by days/weeks/months/years; restore of a whole backup or one folder to any pool or disk.

The settings page (Settings → Storage Policy) has tabs Overview, Write cache, Torrents, Backup, Restore, General and Log; a Dashboard tile shows pool usage, the last action of each policy, the last backup of every source and the space on the backup disk. Reading status never spins up a disk: it uses Unraid's cached disk state.

Full documentation (Russian): [plugin/docs/Documentation-RU.md](plugin/docs/Documentation-RU.md). Btrfs backend details (English): [plugin/docs/BTRFS-BACKUP.md](plugin/docs/BTRFS-BACKUP.md). Changes: [CHANGELOG.md](CHANGELOG.md).

## Repository layout

| Path | What |
|---|---|
| `plugin/` | Everything installed to `/usr/local/emhttp/plugins/storage.policy/` (scripts, PHP pages, docs) |
| `package/doinst.sh` | Slackware package install script (config migration, cron) |
| `package/storage.policy.plg.in` | Plugin manifest template; the build fills in version, checksum, changelog and the package |
| `tools/build.sh` | Builds `dist/storage.policy-VERSION-x86_64-1.txz` and `dist/storage.policy.plg` (on an Unraid host: needs `makepkg`) |
| `tools/remote-build.sh` | Builds on an Unraid server over SSH, copies `dist/` back, optionally installs |
| `tools/run-tests.sh` | Runs the functional test suite on an Unraid server |
| `tests/` | Test suite: fake mover, fake qBittorrent/Deluge APIs, Btrfs backups and restores on loop devices |

## Build and install

Add an entry `### VERSION` at the top of `CHANGELOG.md`, then:

```bash
UNRAID_HOST=root@tower tools/remote-build.sh 2026.12.12.4            # build only
UNRAID_HOST=root@tower tools/remote-build.sh 2026.12.12.4 --install  # build and install
```

`SSH_OPTS="-i ~/.ssh/key"` selects an SSH key. On the server itself: `tools/build.sh VERSION`, then `plugin install dist/storage.policy.plg`. The manifest must be installed under the name `storage.policy.plg` (Unraid's cron loader relies on it).

Settings and backup state live in `/boot/config/plugins/storage.policy/` and survive upgrades and uninstall.

## Tests

```bash
UNRAID_HOST=root@tower tools/run-tests.sh            # all sections
UNRAID_HOST=root@tower tools/run-tests.sh backup     # one section
```

The suite works in `/tmp/sp-test` only. It covers the cache policy (threshold, stuck pool, deferral during backups), torrent archiving (ratio/age, categories, cross-seed, overlapping downloads, name collisions, copy verification), the qBittorrent and Deluge adapters, the emergency pause/resume, the controller tick, and Btrfs backups on loop devices: full and incremental runs, large xattr changes, nested and swap subvolumes, one failing source not blocking others, recovery after an interrupted run and an array stop, retention, deletion and restore to the same disk, another Btrfs filesystem and XFS.

## License

[MIT](LICENSE).

## Safety

The plugin moves and deletes real data. Before turning on automation (General → Automation), run each part by hand once: `Back up now`, `Archive ready torrents` on a test torrent, and a restore into a new folder. Restore never overwrites existing data, and the backup that the next incremental run depends on cannot be deleted.
