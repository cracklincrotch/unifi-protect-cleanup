#!/usr/bin/env bash
# ===========================================================================
# clean-orphaned-detections.sh
#
# Clears IMAGELESS "ghost" detections that pile up in UniFi Protect after
# recordings recycle off disk. Protect's expiry is incomplete (and on consoles
# whose DB has ever been corrupted, it may never clear them), so the UI shows
# detections with no thumbnail -- in a person's face history and in the events
# timeline -- long after the video is gone.
#
# It finishes the job using Protect's OWN mechanisms, and is fully reversible.
#
# TWO COUPLED HALVES (mirroring Protect's real expiry):
#   1. FACE / PERSON VIEW  -- served directly from `smartDetectObjects`. Old
#      grouped detections are UNLINKED from their face group (row preserved =
#      reversible), which removes them from a person's history.
#   2. TIMELINE  -- old, recording-linked events are SOFT-DELETED exactly the
#      way Protect does (deletedAt=now, deletionType='automatic'). No rows are
#      destroyed, no foreign-key cascades fire.
#
# NEVER TOUCHES anything locked, favorited, saved, or in a continuous archive.
#
# CHOOSE WHAT TO TIDY:
#   --tidy-all                 all detection types + the face/person view
#   --types=T1,T2,...          only these event types
#     (known: motion smartDetectZone smartDetectLine smartDetectLoiterZone
#      smartAudioDetect ptzAlarmTriggered)
#   Run with a --cutoff but no type selection to get a per-type breakdown of
#   what's orphaned, so you can decide.
#
# USAGE (run on the Protect console AS ROOT):
#   bash clean-orphaned-detections.sh                              # overview
#   bash clean-orphaned-detections.sh --cutoff=2026-06-19          # per-type
#   bash clean-orphaned-detections.sh --cutoff=2026-06-19 --tidy-all         # dry-run
#   bash clean-orphaned-detections.sh --cutoff=2026-06-19 --tidy-all --apply # apply
#
# CUTOFF = the date of your OLDEST recording still on disk (Protect UI shows its
# age; subtract from today). Detections older than that are imageless orphans.
#
# Env-var equivalents: CUTOFF=, TYPES=, APPLY=1, BKDIR=, PRESERVE_SUBTYPES=
# (PRESERVE_SUBTYPES defaults to empty = sweep license-plate reads and audio
#  alarms too; set e.g. PRESERVE_SUBTYPES=licensePlate,alrmSiren to keep them.)
# ===========================================================================

set -euo pipefail

PORT="${PORT:-5433}"
DB="${DB:-unifi-protect}"
CUTOFF="${CUTOFF:-}"
APPLY="${APPLY:-0}"
BKDIR="${BKDIR:-/root/protect-cleanup-backups}"
TYPES="${TYPES:-}"
PRESERVE_SUBTYPES="${PRESERVE_SUBTYPES:-}"
ALL_TYPES="motion,smartDetectZone,smartDetectLine,smartDetectLoiterZone,smartAudioDetect,ptzAlarmTriggered"

for arg in "$@"; do
  case "$arg" in
    --tidy-all) TYPES="$ALL_TYPES" ;;
    --types=*)  TYPES="${arg#--types=}" ;;
    --cutoff=*) CUTOFF="${arg#--cutoff=}" ;;
    --bkdir=*)  BKDIR="${arg#--bkdir=}" ;;
    --apply)    APPLY=1 ;;
    -h|--help)  sed -n '2,54p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
    *) echo "unknown argument: $arg (try --help)" >&2; exit 1 ;;
  esac
done

# --- access: root -> su postgres; non-root -> sudo -u postgres --------------
if [ "$(id -u)" = 0 ]; then
  PSQL() { su postgres -s /bin/sh -c "psql -p $PORT -d $DB $*"; }
  ACCESS="su postgres (root)"
elif command -v sudo >/dev/null 2>&1 && sudo -n -u postgres true 2>/dev/null; then
  PSQL() { sudo -u postgres psql -p "$PORT" -d "$DB" "$@"; }
  ACCESS="sudo -u postgres"
else
  echo "ERROR: run as root (recommended), or as a user who can 'sudo -u postgres'." >&2
  exit 1
fi
q() { printf '%s\n' "$1" | PSQL -Atf - ; }
listsql() { printf "'%s'" "$(printf '%s' "$1" | sed "s/,/','/g")"; }

if ! q "select 1" >/dev/null 2>&1; then
  echo "ERROR: cannot reach DB '$DB' on port $PORT via $ACCESS." >&2; exit 1
fi

case ",$TYPES," in *,smartDetectZone,*) DO_FACES=1 ;; *) DO_FACES=0 ;; esac
TYPES_SQL="$(listsql "${TYPES:-__none__}")"
ALL_SQL="$(listsql "$ALL_TYPES")"
SUB_SQL="$(listsql "${PRESERVE_SUBTYPES:-__none__}")"

faces_pred() { cat <<SQL
"smartDetectObjectGroupId" is not null and to_timestamp("detectedAt"/1000) < timestamptz '$CUTOFF'
SQL
}
events_pred() { cat <<SQL
"deletedAt" is null and not locked
  and to_timestamp(start/1000) < timestamptz '$CUTOFF'
  and type in ($TYPES_SQL)
  and ('$PRESERVE_SUBTYPES'='' or "smartDetectTypes" is null or not ("smartDetectTypes"::jsonb ?| array[$SUB_SQL]))
  and not exists (select 1 from "favoriteEvents"       x where x."eventId" = events.id)
  and not exists (select 1 from "savedRecordingEvents" x where x."eventId" = events.id)
  and not exists (select 1 from "savedRecordings"      x where x."eventId" = events.id)
  and not exists (select 1 from "continuousArchives"   x where x."eventId" = events.id)
SQL
}

echo "=== Protect DB '$DB' (port $PORT, $ACCESS) ==="
q "select 'events: '||count(*)||' total, '||count(*) filter (where \"deletedAt\" is null)||' visible' from events"

if [ -z "$CUTOFF" ]; then
  echo "detection events by type (all ages):"
  q "select '  '||type||': '||n from (select type, count(*) n from events where type in ($ALL_SQL) group by type) t order by n desc"
  cat <<EOF

Set your retention floor (oldest on-disk recording), then choose what to tidy:
  bash "$0" --cutoff=YYYY-MM-DD                 # per-type orphan breakdown
  bash "$0" --cutoff=YYYY-MM-DD --tidy-all      # dry-run everything
  bash "$0" --cutoff=YYYY-MM-DD --types=motion  # dry-run one type
EOF
  exit 0
fi

if [ -z "$TYPES" ]; then
  echo
  echo "=== imageless detections OLDER than $CUTOFF, by type ==="
  q "select '  '||type||': '||n||' orphaned' from (select type, count(*) n from events where \"deletedAt\" is null and to_timestamp(start/1000) < timestamptz '$CUTOFF' and type in ($ALL_SQL) group by type) t order by n desc"
  echo "  [face/person view] grouped detections: $(q "select count(*) from \"smartDetectObjects\" where \"smartDetectObjectGroupId\" is not null and to_timestamp(\"detectedAt\"/1000) < timestamptz '$CUTOFF'")"
  cat <<EOF

Choose and re-run (add --apply to actually do it; without it = dry-run):
  --tidy-all                          everything above
  --types=motion,smartAudioDetect     just those types
EOF
  exit 0
fi

echo
echo "=== DRY-RUN: cutoff $CUTOFF, types [$TYPES]$([ "$DO_FACES" = 1 ] && echo ' + face/person view') ==="
[ "$DO_FACES" = 1 ] && echo "-- face/person grouped detections to UNLINK: $(q "select count(*) from \"smartDetectObjects\" where $(faces_pred)")"
echo "-- timeline events to SOFT-DELETE: $(q "select count(*) from events where $(events_pred)")"
q "select '     '||type||' = '||n from (select type, count(*) n from events where $(events_pred) group by type) t order by n desc"
echo "-- preserved: locked=$(q "select count(*) from events where locked")  favorited=$(q "select count(*) from \"favoriteEvents\"")  saved=$(q "select count(*) from \"savedRecordings\"")"

if [ "$APPLY" != 1 ]; then
  echo; echo "Dry-run only. Add --apply when it looks right."
  exit 0
fi

# --- APPLY -----------------------------------------------------------------
mkdir -p "$BKDIR"; BKDIR="$(cd "$BKDIR" && pwd)"
TS="$(date +%Y%m%d-%H%M%S)"
FACES_BK="$BKDIR/faces-unlinked-$TS.csv"
EVT_BK="$BKDIR/events-softdeleted-$TS.txt"
REV="$BKDIR/revert-$TS.sh"
: > "$EVT_BK"

echo
echo "=== APPLYING (backups -> $BKDIR) ==="
if [ "$DO_FACES" = 1 ]; then
  q "copy (select id, \"smartDetectObjectGroupId\" from \"smartDetectObjects\" where $(faces_pred)) to stdout with csv" > "$FACES_BK"
  q "select id from events where id in (select \"eventId\" from \"smartDetectObjects\" where $(faces_pred)) and \"deletedAt\" is null and not locked and not exists (select 1 from \"favoriteEvents\" x where x.\"eventId\"=events.id) and not exists (select 1 from \"savedRecordingEvents\" x where x.\"eventId\"=events.id) and not exists (select 1 from \"savedRecordings\" x where x.\"eventId\"=events.id)" >> "$EVT_BK"
  q "begin;
       update events set \"deletedAt\"=now(), \"deletionType\"='automatic' where id in (select \"eventId\" from \"smartDetectObjects\" where $(faces_pred)) and \"deletedAt\" is null and not locked and not exists (select 1 from \"favoriteEvents\" x where x.\"eventId\"=events.id) and not exists (select 1 from \"savedRecordingEvents\" x where x.\"eventId\"=events.id) and not exists (select 1 from \"savedRecordings\" x where x.\"eventId\"=events.id);
       update \"smartDetectObjects\" set \"smartDetectObjectGroupId\"=null where $(faces_pred);
     commit;"
  echo "  unlinked $(wc -l < "$FACES_BK") face/person detections"
fi
q "select id from events where $(events_pred)" >> "$EVT_BK"
q "update events set \"deletedAt\"=now(), \"deletionType\"='automatic' where $(events_pred)"
echo "  soft-deleted $(wc -l < "$EVT_BK") events total"

# --- generate a self-contained, /root-safe revert (COPY FROM STDIN) --------
{
  echo "#!/usr/bin/env bash"
  echo "# Reverts clean-orphaned-detections run $TS. Restores exactly what it changed."
  echo "PORT=$PORT; DB=$DB"
  echo "FACES_BK='$FACES_BK'; EVT_BK='$EVT_BK'"
  cat <<'REVSH'
set -euo pipefail
if [ "$(id -u)" = 0 ]; then P() { su postgres -s /bin/sh -c "psql -p $PORT -d $DB $*"; }
else P() { sudo -u postgres psql -p "$PORT" -d "$DB" "$@"; }; fi
if [ -s "$FACES_BK" ]; then
  { echo "create temp table _r(id text, gid text);"; echo "copy _r from stdin with csv;"; cat "$FACES_BK"; echo '\.'; echo 'update "smartDetectObjects" o set "smartDetectObjectGroupId"=r.gid from _r r where o.id=r.id;'; } | P -Atf -
  echo "re-linked face/person detections"
fi
if [ -s "$EVT_BK" ]; then
  { echo "create temp table _e(id text);"; echo "copy _e from stdin;"; cat "$EVT_BK"; echo '\.'; echo 'update events set "deletedAt"=null, "deletionType"=null where id in (select id from _e);'; } | P -Atf -
  echo "re-showed soft-deleted events"
fi
echo "revert complete."
REVSH
} > "$REV"
chmod +x "$REV"

echo
echo "DONE. Refresh Protect; the imageless ghosts should be gone from both views."
echo "REVERT anytime:  bash $REV"
