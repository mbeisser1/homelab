# Backup

Scheduled backups on NAS-DEV are driven by two cron scripts: `/usr/local/bin/cron_snapraid.sh` (daily SnapRAID) and `/usr/local/bin/cron_filen_weekly.sh` (weekly Filen jobs). Docker volume snapshots are produced separately by [Backrest](https://github.com/garethgeorge/backrest) on an hourly schedule.

## Table of contents

- [Overview](#overview)
- [Cron schedule](#cron-schedule)
- [Off-site sync](#off-site-sync)
- [Daily SnapRAID flow](#daily-snapraid-flow)
- [Weekly Filen flow](#weekly-filen-flow)
- [Upstream: Docker volume backups](#upstream-docker-volume-backups)
- [rclone settings](#rclone-settings)
- [Safety gates](#safety-gates)
- [Deploy on NAS](#deploy-on-nas)

## Overview

| Component | Role |
| --------- | ---- |
| `cron_snapraid.sh` | Daily (00:00): SnapRAID status + sync; email report |
| `cron_filen_weekly.sh` | Weekly (Sun 00:30): update the full copies of `/pool/docs` and `/pool/archive` on Filen and store that week's changed files in a dated folder; email report |
| Backrest / restic | Hourly Docker volume backups into `/pool/docker_archive/volumes` |
| SnapRAID | Parity sync before off-site copies; aborts backup if unhealthy |
| Koofr desktop app | 2-way sync of entire `/pool/` with Koofr cloud (not cron) |
| `/usr/bin/rclone` | Used by weekly Filen script only |
| `filen-remote` | Filen cloud storage (full copies + dated weekly changes) |

On completion (success or failure), each script emails an HTML log to `nas-dev@bitrealm.dev`.

## Cron schedule

NAS-DEV crontab entries for backup and SnapRAID maintenance:

```cron
#0 4 * * * /usr/local/bin/snapraid_sync.sh          # disabled - sync handled by cron_snapraid.sh
0 0 * * * /usr/local/bin/cron_snapraid.sh >/dev/null 2>&1
30 0 * * 0 /usr/local/bin/cron_filen_weekly.sh >/dev/null 2>&1
0 3 * * 0 /usr/local/bin/snapraid_scrub.sh >/dev/null 2>&1
```

| Schedule | Script | Role |
| -------- | ------ | ---- |
| Daily 00:00 | `cron_snapraid.sh` | SnapRAID status + sync |
| Sunday 00:30 | `cron_filen_weekly.sh` | Filen full copies + dated changed-files folders |
| Sunday 03:00 | `snapraid_scrub.sh` | SnapRAID status + 10% scrub; emails `snapraid@bitrealm.dev` |
| Hourly (`0 * * * *`) | Backrest / restic | Docker volume snapshots (see [Upstream](#upstream-docker-volume-backups)) |

`snapraid_sync.sh` is commented out because nightly sync is already performed inside `cron_snapraid.sh`. `snapraid_maint.sh` in `nas-dev/scripts/archive/` is not scheduled.

Repo copies: [`nas-dev/scripts/cron_snapraid.sh`](../nas-dev/scripts/cron_snapraid.sh), [`nas-dev/scripts/cron_filen_weekly.sh`](../nas-dev/scripts/cron_filen_weekly.sh), [`nas-dev/scripts/snapraid_scrub.sh`](../nas-dev/scripts/snapraid_scrub.sh). Storage layout and SMART checks: [disks.md](disks.md).

## Off-site sync

Koofr and Filen serve different roles. Koofr desktop handles day-to-day 2-way sync of `/pool/`; Filen receives a weekly one-way backup of `/pool/docs` and `/pool/archive`.

| `/pool` path | Koofr | Filen | Notes |
| ------------ | ----- | ----- | ----- |
| `/pool/` | **2-way** via Koofr desktop app | — | Not driven by cron |
| `/pool/docs/` | **2-way** via Koofr desktop app | **full copy + weekly changes** | `docs-full`, `docs-changes/<date>`, `docs-previous/<date>` |
| `/pool/archive/` | **2-way** via Koofr desktop app | **full copy + weekly changes** | `archive-full`, `archive-changes/<date>`, `archive-previous/<date>`; see excludes below |

Filen layout:

| Filen folder | Contents |
| ------------ | -------- |
| `/docs-full/`, `/archive-full/` | Complete, browsable copy of the current state |
| `/docs-changes/YYYY-MM-DD/`, `/archive-changes/YYYY-MM-DD/` | Only the files that were new or changed in that run |
| `/docs-previous/YYYY-MM-DD/`, `/archive-previous/YYYY-MM-DD/` | The old versions of files that run replaced or deleted |
| `/_old-2026-12-29/` | Uploads made before this layout existed |

Not backed up to Filen (paths under `/pool/archive/`):

| Excluded path | Reason |
| ------------- | ------ |
| `vm/win11/` | VM disk images |
| `cloud-backup/immich/` | Photo library |
| `cloud-backup/message-vault/` | Extracted copy of the iPhone backups in `cloud-backup/apple/iphone/`; only the archives are uploaded |
| `projects/message-vault/` | Project working tree |

```mermaid
flowchart LR
    subgraph koofr["Koofr desktop (not cron)"]
        KC["Koofr cloud"]
    end

    subgraph pool["/pool"]
        PD["/docs/"]
        PA["/archive/"]
    end

    subgraph filen["filen-remote (weekly cron)"]
        FC["/docs-changes/DATE/, /archive-changes/DATE/"]
        FF["/docs-full/, /archive-full/"]
        FP["/docs-previous/DATE/, /archive-previous/DATE/"]
    end

    KC <-->|"2-way sync"| pool
    PD -->|"2. copy changed files"| FC
    PA -->|"2. copy changed files"| FC
    PD -->|"1. sync"| FF
    PA -->|"1. sync"| FF
    FF -->|"replaced or deleted files"| FP
```

## Daily SnapRAID flow

```mermaid
flowchart TD
    START([cron_snapraid.sh starts]) --> STATUS[SnapRAID status]
    STATUS -->|error| ABORT_STATUS[Email failure, exit 1]
    STATUS -->|ok| SYNC[SnapRAID sync]
    SYNC -->|error| ABORT_SYNC[Email failure, exit 1]
    SYNC -->|ok| MAIL[Email HTML log]
    MAIL --> END([exit with status code])
```

No rclone operations run in the daily job. Koofr desktop keeps `/pool` in sync independently.

## Weekly Filen flow

The script runs the same two steps for `/pool/docs/` and then `/pool/archive/`:

```mermaid
flowchart TD
    START([cron_filen_weekly.sh starts]) --> LOCK{flock available?}
    LOCK -->|no| END_BUSY([exit 0 — already running])
    LOCK -->|yes| EMPTY{"local source missing or empty?"}
    EMPTY -->|yes| SKIP[Log error, skip this source]
    EMPTY -->|no| SYNC["1. rclone sync --backup-dir NAME-previous/DATE → NAME-full (writes the list of new and changed files)"]
    SYNC --> CHANGED{"first run, or list empty?"}
    CHANGED -->|yes| MAIL
    CHANGED -->|no| COPY["2. rclone copy --files-from list → NAME-changes/DATE"]
    COPY --> MAIL[Email HTML log]
    SKIP --> MAIL
    MAIL --> END([exit with status code])
```

**Step 1, full copy** — `rclone sync` uploads new and changed files into `NAME-full/` so it is again a complete copy. Files that the sync replaces or deletes are moved to `NAME-previous/DATE/`, not erased. The `--missing-on-dst` and `--differ` options make rclone write the paths it found new or changed to two list files.

**Step 2, changed files** — `rclone copy --files-from-raw` uploads exactly the files on those lists to the dated `NAME-changes/` folder, in their normal folder structure. Filen cannot copy files between folders on its own side, so changed files are uploaded twice. If nothing changed, or on the first run when `NAME-full/` is empty, no folder is created.

`--compare-dest` is not used for step 2: a run with it over `/pool/archive/` was still comparing after 1 hour 45 minutes with nothing to upload.

Example: the full copy is made on December 1 and five files change before December 7. The December 7 run puts those five files in `docs-changes/2026-12-07/`, moves their December 1 versions to `docs-previous/2026-12-07/`, and updates `docs-full/`.

`cron_filen_weekly.sh --dry-run` reports what a run would do without modifying Filen or sending email.

Concurrency uses `flock` on `/var/lock/cron_filen_weekly.lock`.

## Upstream: Docker volume backups

Backrest runs restic hourly (`0 * * * *`) and writes repository data under `/pool/docker_archive/volumes`. Koofr desktop 2-way syncs `/pool/docker_archive/` off-site; no cron rclone push is needed.

```mermaid
flowchart LR
    subgraph sources["Docker volumes"]
        dockge[dockge]
        immich[immich-db]
        npm[nginx-proxy-manager]
        xwiki[xwiki]
    end

    subgraph backrest["Backrest (hourly)"]
        restic[restic backup]
    end

    subgraph pool["/pool"]
        da["/pool/docker_archive/volumes"]
    end

    subgraph offsite["Koofr desktop"]
        koofr[Koofr cloud]
    end

    sources --> restic
    restic --> da
    da -->|"2-way sync"| koofr
```

Backed-up paths (from Backrest config):

- `/mnt/dockge_dockge_data`
- `/mnt/immich_immich-db`
- `/mnt/nginx-proxy-manager_data`
- `/mnt/nginx-proxy-manager_letsencrypt`
- `/mnt/xwiki_mariadb-data`
- `/mnt/xwiki_xwiki-data`

## rclone settings

The weekly Filen script sets these defaults:

- `RCLONE_DISABLE_HTTP2=true`
- `RCLONE_TRANSFERS=16`
- Log level: `INFO`
- `--skip-links` (symlinks are not uploaded)
- Binary: `/usr/bin/rclone`

## Safety gates

| Check | Script | On failure |
| ----- | ------ | ---------- |
| SnapRAID `status` | `cron_snapraid.sh` | Exit 1, email failure |
| SnapRAID `sync` | `cron_snapraid.sh` | Exit 1, email failure |
| `flock` on `/var/lock/cron_filen_weekly.lock` | `cron_filen_weekly.sh` | Exit 0 (another instance running) |
| Local source missing or empty | `cron_filen_weekly.sh` | Source skipped so the full copy is not emptied; exit 1, email failure |
| rclone copy or sync errors | `cron_filen_weekly.sh` | Exit 1, email failure |

Weekly SnapRAID scrub runs via `snapraid_scrub.sh` (not in `cron_snapraid.sh`).

## Deploy on NAS

After merging changes, on `nas-dev`:

```bash
sudo cp ~/repo/homelab/nas-dev/scripts/cron_snapraid.sh /usr/local/bin/
sudo cp ~/repo/homelab/nas-dev/scripts/cron_filen_weekly.sh /usr/local/bin/
sudo chmod +x /usr/local/bin/cron_snapraid.sh /usr/local/bin/cron_filen_weekly.sh
crontab -e   # add Sunday line if not present; daily line unchanged
```

Target crontab (repo documents intent; actual `crontab -e` is on the NAS, not in git):

```cron
0 0 * * * /usr/local/bin/cron_snapraid.sh >/dev/null 2>&1
30 0 * * 0 /usr/local/bin/cron_filen_weekly.sh >/dev/null 2>&1
```
