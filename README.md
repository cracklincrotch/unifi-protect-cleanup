# unifi-protect-cleanup

Safe, reversible cleanup tools for two problems UniFi Protect's **incomplete
expiry** leaves behind when recordings recycle off disk:

1. **Imageless "ghost" detections** — detections that linger in the UI (in a
   person's face history and in the events timeline) with no thumbnail, long
   after the video is gone.
2. **Orphaned face-recognition references** — face crops whose source
   recording is gone but that Protect keeps using as match references,
   which can pile up and degrade recognition.

Consoles whose database has ever been corrupted are especially prone to this —
Protect may **never** clear these rows on its own.

Both tools **default to a dry run**, **back up everything they touch**, and
ship a **one-command revert**. They use Protect's *own* mechanisms — nothing
here is a hack around the platform.

> ⚠️ **Unofficial.** Not affiliated with or endorsed by Ubiquiti. You are
> operating directly on Protect's database. Read the script, run the dry run,
> keep the backup. Use at your own risk.

---

## The scripts

| Script | Fixes | Method | Reversible |
|---|---|---|---|
| [`clean-orphaned-detections.sh`](clean-orphaned-detections.sh) | Imageless ghost detections | Unlinks old face-view detections + soft-deletes old timeline events | ✅ fully |
| [`clean-orphaned-faces.sh`](clean-orphaned-faces.sh) | Orphaned face references / a "catch-all" identity | Deletes face samples older than your oldest recording | ✅ via `pg_dump` restore |

**Run them on the Protect console (UDM / UDM‑SE / UNVR / bare-metal host) as
`root`.** Backups land in `/root/protect-cleanup-backups/` by default.

---

## Quick start

```bash
# 1. Overview — what types of detections exist (nothing changes):
bash clean-orphaned-detections.sh

# 2. Set your retention floor: in the Protect UI note your OLDEST recording's
#    age (e.g. "21d 4h"), subtract from today, and see the per-type orphan
#    breakdown so you can decide what to tidy:
bash clean-orphaned-detections.sh --cutoff=2026-06-19

# 3. Dry-run the tidy (still nothing changes):
bash clean-orphaned-detections.sh --cutoff=2026-06-19 --tidy-all

# 4. Apply it (backup + change + revert script written to /root/...):
bash clean-orphaned-detections.sh --cutoff=2026-06-19 --tidy-all --apply
```

### Choosing what to tidy

- `--tidy-all` — every detection type (`motion`, `smartDetectZone`,
  `smartDetectLine`, `smartDetectLoiterZone`, `smartAudioDetect`,
  `ptzAlarmTriggered`) plus the face/person view. There's no point clearing
  face ghosts while leaving orphaned audio or motion detections behind.
- `--types=motion,smartAudioDetect` — only the types you name. Selecting
  `smartDetectZone` also cleans the face/person-history view.

### Choosing `CUTOFF`

`--cutoff=` is the date of your **oldest on-disk recording**. Anything older has
no video/thumbnail left, so it's an orphan. When unsure, pick a **slightly
older** date — the tools then change *less*, never more.

### What's always preserved

Never touches anything **locked, favorited, saved, or archived**. (License-plate
reads and audio alarms *are* swept by `--tidy-all`; keep them with
`PRESERVE_SUBTYPES=licensePlate,alrmSiren` if you want the audit history.)

---

## Why this is needed (how Protect actually behaves)

Reverse-engineered from the Protect backend and verified live on 5.x/7.x
consoles:

- **The timeline** hides events where `events.deletedAt` is set. Protect's own
  expiry soft-deletes with `deletionType='automatic'` — but it misses batches,
  leaving old events visible with dead thumbnails. This tool finishes that job
  with the identical soft-delete.
- **A person's face history** is served **directly from `smartDetectObjects`**,
  with *no* soft-delete filter and no join back to events. So hiding the event
  does **not** clear the face view — you must act on the detection object. This
  tool unlinks it from its face group (reversibly).
- Detections are aged by **`detectedAt`** (the real sighting time), not
  `createdAt` — after a DB recovery, rows are re-created with a recent
  `createdAt` while `detectedAt` still holds the original (old) time.
- Protect's real expiry **couples** object-purge with event soft-delete; this
  tool does both, so no ghost is left in either view.

Foreign keys were checked: unlinking/soft-deleting fires no destructive
cascade, and favorites/saved clips are never collateral.

**Full internals** — the query-anchor table, which detection types actually
ghost, the `/root` revert trap, `detectedAt`-vs-`createdAt`, and the FK
analysis — are in **[docs/how-it-works.md](docs/how-it-works.md)**.

## When `clean-orphaned-faces.sh` will *not* help

It removes **orphans** (samples older than your oldest recording). It will
**not** fix mis-identifications caused by **camera geometry** — faces at
distance/angle/backs-of-heads make weak embeddings the matcher confuses no
matter how clean the corpus is. If your corpus is already recent, it reports
"nothing to do."

---

## Reverting

Every `--apply` run writes backups and (for detections) a revert script into
`/root/protect-cleanup-backups/`:

```bash
# detections: re-links objects and un-hides events exactly as they were
bash /root/protect-cleanup-backups/revert-YYYYmmdd-HHMMSS.sh

# faces: full restore of the face DB (then restart your AI/face service)
BK=/root/protect-cleanup-backups/smart_detect_face-pre-clean-YYYYmmdd-HHMMSS.dump
cat "$BK" | su postgres -s /bin/sh -c "pg_restore -c -p 5433 -d smart_detect_face"
```

## Configuration (environment variables)

| Var | Default | Meaning |
|---|---|---|
| `CUTOFF` | — | Oldest-recording date (`--cutoff=` equivalent) |
| `TYPES` | — | Comma list of event types (`--types=` equivalent) |
| `APPLY` | `0` | `1` to actually change data (`--apply`) |
| `BKDIR` | `/root/protect-cleanup-backups` | Backups + revert land here |
| `PORT` | `5433` | Protect's postgres port |
| `PRESERVE_SUBTYPES` | *(empty)* | `smartDetectTypes` to keep, e.g. `licensePlate` |

## License

[MIT](LICENSE).
