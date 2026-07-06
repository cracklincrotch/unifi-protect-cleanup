# How it works — Protect's detection storage, and why these tools exist

Reverse-engineered from the Protect backend and verified against live 5.x/7.x
consoles. This is the reasoning behind the two scripts, so you can trust,
audit, or extend them.

## The core problem: incomplete expiry

When a recording recycles off disk, Protect is supposed to expire the detections
tied to it. It doesn't fully — it misses batches, and on consoles whose database
has ever been corrupted or recovered it may **never** clear them. The result is
*ghost* detections: rows that still render in the UI with no thumbnail, long
after the video is gone. These tools finish that job using Protect's own
mechanisms.

## Where detections live (two Postgres databases, port 5433)

**`unifi-protect`** — the application DB:
- `events` — one row per event (`motion`, `smartDetectZone`, `smartAudioDetect`,
  `doorAccess`, `adminActivity`, …). Columns of interest: `start`/`end`
  (**bigint epoch-ms**), `type`, `smartDetectTypes` (json array —
  person/vehicle/animal/face/licensePlate), `deletedAt` (timestamptz, nullable),
  `deletionType` (`automatic`|`manual`), `locked`. **`id` is `character varying`,
  NOT uuid.**
- `smartDetectObjects` — one row per detected object inside an event.
  `eventId`, `type` (person/vehicle/animal/face), `smartDetectObjectGroupId`
  (nullable — links a face to a "person"), `detectedAt` (**bigint epoch-ms**),
  `thumbnailId`, plus json columns.
- `smartDetectObjectGroups` — the "People" list. **Face-only in practice**;
  vehicles/animals/persons are never grouped.
- Child tables with FKs to the above: `favoriteEvents`, `savedRecordings`,
  `savedRecordingEvents`, `continuousArchives`, `smartDetectObjectAreas`, …

**`smart_detect_face`** — the AI face corpus:
- `ui_face_db` — face reference *samples* (512-dim embeddings, `subject_id`,
  `subject_name`, `is_verified`, `created_at`, `blurness`, pose angles). This is
  what the matcher compares live detections against.

## The crux: three UI surfaces, three different reads

Different views read different tables, and **only some filter `deletedAt`.**

| UI surface | Backed by | Filters `deletedAt`? | Cleared by |
|---|---|---|---|
| Timeline / events | `events` (by `type` + `smartDetectTypes`) | **yes** | soft-delete the event |
| Detections browse (person/vehicle/animal) | an `events`-anchored query | **yes** | same soft-delete |
| A person's face history (People → person) | `smartDetectObjects` grouped, **directly** | **no** | unlink/delete the object |
| AI / vector search | on-demand vector search over objects | n/a (you must search) | — |

Two consequences drive the whole design:

1. **Timeline and the Detections browse are events-anchored and honor
   `deletedAt`.** Protect's own expiry soft-deletes events
   (`deletedAt = now, deletionType = 'automatic'`) and the UI hides them.
   Finishing the job = the *identical* soft-delete on the events Protect missed.
   This covers **every** detection type — motion, person, vehicle, animal, LPR,
   audio.
2. **A person's face history reads `smartDetectObjects` directly, with no
   `deletedAt` filter.** So soft-deleting the parent event does *not* clear a
   face from a person's history — you must act on the object row itself.

### Which detection types actually "ghost"

| Type | Persistent list? | Object-level view? | Needs object cleanup? |
|---|---|---|---|
| **face** | yes (People) | yes — no `deletedAt` filter | **yes** (unlink/delete the object) |
| person / vehicle / animal | no | no (events-only) | **no** — timeline soft-delete suffices |
| license plate | separate LPR feature | LPR view | only if LPR is enabled |

Faces are the *only* type with a persistent object-level view — which is exactly
why Protect gives faces (and LPR) their own UI sections. After a timeline
cleanup, old person/vehicle/animal `smartDetectObjects` rows still exist in the
DB, but they are **inert** — no passive view surfaces them — so deleting them
buys nothing but a little disk. `clean-orphaned-detections.sh` therefore only
does object-level work for faces.

## Mirroring Protect's real expiry

Protect's expiry **couples** two steps: it deletes an event's child
`smartDetectObjects` first, then soft-deletes the parent event. (Verified:
soft-deleted events retain zero objects.) A faithful cleanup does both, or a
ghost is left behind in one of the two views.

## Age by `detectedAt`, never `createdAt`

`smartDetectObjects.detectedAt` and `events.start` are the real sighting time.
`createdAt` is row-insert time — and after a DB recovery, rows are **re-created**
with a recent `createdAt` while `detectedAt` keeps the original (old) time.
Aging by `createdAt` misses ghosts on any recovered console. Always age by
`detectedAt` / `start` (bigint epoch-ms → `to_timestamp(x / 1000)`).

## Reversibility & the `/root` trap

Backups default to `/root/protect-cleanup-backups`. But **`/root` is mode 700,
and psql runs `\copy` / `pg_restore` as the `postgres` OS user, which cannot
read there** — so a file-based `\copy FROM '/root/…'` fails. The tools sidestep
it entirely:
- **Backups** are written via `COPY … TO STDOUT` / `pg_dump`, captured by the
  (root) shell — root can write `/root`; postgres only produces stdout.
- **Reverts** stream data in via **`COPY … FROM STDIN`**, assembled by root
  (`{ echo cmds; cat file; echo '\.'; } | psql`) and `cat dump | pg_restore` —
  postgres never touches `/root`.

Also: the detection revert backup must capture the **face step's parent-event
ids** too, or revert re-links the objects but leaves those events hidden.

## Foreign-key safety (checked before shipping)

- No favorite or saved clip is ever destroyed: `favoriteEvents → smartDetectObjects`
  and `enhancedImages → smartDetectObjects` are `ON DELETE SET NULL`, and the
  tools additionally exclude locked / favorited / saved / archived events.
- Soft-deleting an event fires **no** cascade (it's an `UPDATE`).
- Unlinking a grouped object (`smartDetectObjectGroupId = NULL`) is a plain,
  fully-reversible `UPDATE`.

## The face-corpus tool: orphans, not accuracy

`clean-orphaned-faces.sh` deletes `ui_face_db` samples older than the oldest
recording — true orphans that accumulate as stale references. It fixes a
**catch-all** identity (a mass of orphaned samples that stamps one name onto
everybody in bursts). It does **not** fix mis-identifications caused by capture
**geometry** — faces at distance, steep down-angles, or the backs/sides of heads
produce weak, ambiguous embeddings the matcher confuses no matter how clean the
corpus is. Two practical corollaries:
- If the corpus is already orphan-free (oldest sample ≈ oldest recording), the
  tool reports "would delete 0". Don't force a harsher cutoff — you'd only remove
  good references. A dry-run returning 0 is itself the *proof* that residual
  mis-IDs are geometry, not orphans.
- A verified reference's match strength is **absolute**, not relative: for this
  model, same-person cosine sits well above the ~0.08 random-noise floor, and a
  sample that matches *nobody* strongly (all scores near the floor) is a
  low-quality capture, not a contaminant — don't prune it by "nearest other".

## Appendix: reading the face data

- **`isDegraded` groups** (`externalId` like `degraded_<uuid>`) are low-quality
  faces the AI couldn't cluster into a real person. Protect lists them in the
  unfiltered face view but excludes them from "unknown faces". They regenerate
  continuously from poor captures and are normal, not a bug.
- **`name` vs `matchedName`**: `name` is what you confirmed; `matchedName` is the
  matcher's guess. They're typically set together (named ⇒ matched). An
  "unnamed-but-matched" group, or an *ungrouped* face object
  (`smartDetectObjectGroupId = NULL`), shows in the unfiltered view but not under
  "unknown faces" — a useful signal when something has been half-processed.
