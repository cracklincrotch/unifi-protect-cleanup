#!/usr/bin/env bash
# ===========================================================================
# clean-orphaned-faces.sh
#
# Removes ORPHANED face-recognition reference samples from UniFi Protect --
# face crops whose source recording has long since recycled off disk. Protect
# keeps using them as match references forever (its expiry never removes them),
# and a pile of stale references can degrade recognition. On one real console,
# a mass of orphaned samples had collapsed into a "catch-all" identity that
# stamped one person's name onto everybody in bursts; removing the orphans
# fixed it.
#
# ---------------------------------------------------------------------------
# WHEN THIS HELPS, AND WHEN IT DOESN'T
#   Removes ONLY samples older than your oldest on-disk recording (true
#   orphans). Right when your corpus still carries months of samples from
#   recordings that no longer exist.
#
#   It will NOT fix mis-identifications caused by CAMERA GEOMETRY -- faces at
#   distance, steep down-angles, or the backs/sides of heads make weak,
#   ambiguous embeddings the matcher confuses no matter how clean the corpus
#   is. If your corpus is already recent, it reports "nothing to do" -- don't
#   force a harsher cutoff; you'd only remove good references.
# ---------------------------------------------------------------------------
#
# SAFE BY DEFAULT: dry-run unless --apply; full pg_dump backup first; the
# printed revert fully restores the face DB.
#
# USAGE (run on the Protect console AS ROOT):
#   bash clean-orphaned-faces.sh                                  # overview
#   bash clean-orphaned-faces.sh --cutoff=2026-06-14              # dry-run
#   bash clean-orphaned-faces.sh --cutoff=2026-06-14 --apply      # apply
#
# CUTOFF = date of your OLDEST recording still on disk. Env equivalents:
# CUTOFF=, APPLY=1, BKDIR=, SERVICES=.
# ===========================================================================

set -euo pipefail

PORT="${PORT:-5433}"
DB="${DB:-smart_detect_face}"
CUTOFF="${CUTOFF:-}"
APPLY="${APPLY:-0}"
BKDIR="${BKDIR:-/root/protect-cleanup-backups}"
# AI/face daemon to restart so it rebuilds the matcher (tried in order):
SERVICES="${SERVICES:-ai-feature-console ai-feature-controller ubnt_ai_daemon}"

for arg in "$@"; do
  case "$arg" in
    --cutoff=*) CUTOFF="${arg#--cutoff=}" ;;
    --bkdir=*)  BKDIR="${arg#--bkdir=}" ;;
    --apply)    APPLY=1 ;;
    -h|--help)  sed -n '2,44p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
    *) echo "unknown argument: $arg (try --help)" >&2; exit 1 ;;
  esac
done

# --- access: root -> su/pg tools as postgres; non-root -> sudo -u postgres --
if [ "$(id -u)" = 0 ]; then
  PSQL()   { su postgres -s /bin/sh -c "psql -p $PORT -d $DB $*"; }
  PGDUMP() { su postgres -s /bin/sh -c "pg_dump -p $PORT -Fc $DB"; }
  RESTORE_CMD="cat '\$BK' | su postgres -s /bin/sh -c \"pg_restore -c -p $PORT -d $DB\""
  ACCESS="su postgres (root)"
elif command -v sudo >/dev/null 2>&1 && sudo -n -u postgres true 2>/dev/null; then
  PSQL()   { sudo -u postgres psql -p "$PORT" -d "$DB" "$@"; }
  PGDUMP() { sudo -u postgres pg_dump -p "$PORT" -Fc "$DB"; }
  RESTORE_CMD="cat '\$BK' | sudo -u postgres pg_restore -c -p $PORT -d $DB"
  ACCESS="sudo -u postgres"
else
  echo "ERROR: run as root (recommended), or as a user who can 'sudo -u postgres'." >&2
  exit 1
fi
q() { printf '%s\n' "$1" | PSQL -Atf - ; }

if ! q "select 1" >/dev/null 2>&1; then
  echo "ERROR: cannot reach DB '$DB' on port $PORT via $ACCESS." >&2; exit 1
fi
if [ "$(q "select to_regclass('public.ui_face_db') is not null")" != "t" ]; then
  echo "ERROR: table ui_face_db not found in '$DB'. Wrong DB?" >&2; exit 1
fi

echo "=== Protect face DB '$DB' (port $PORT, $ACCESS) ==="
q "select 'samples='||count(*)||'  clusters='||count(distinct subject_id)||'  named='||count(distinct subject_id) filter (where coalesce(trim(subject_name),'')<>'')||'  verified='||count(*) filter (where is_verified) from ui_face_db"
echo "sample dates: $(q "select min(created_at)::date||'  ..  '||max(created_at)::date from ui_face_db")"

if [ -z "$CUTOFF" ]; then
  cat <<EOF

Set your retention floor (oldest on-disk recording), then:
  bash "$0" --cutoff=YYYY-MM-DD           # preview, nothing changed

Sample age by month (if nothing predates your oldest recording, you have no
orphans and this script has nothing useful to do):
EOF
  q "select '  '||m||': '||n||' samples' from (select to_char(date_trunc('month',created_at),'YYYY-MM') m, count(*) n from ui_face_db group by 1) x order by m"
  exit 0
fi

echo
echo "=== DRY-RUN for cutoff $CUTOFF (nothing changed) ==="
q "select 'would delete '||count(*) filter (where created_at < timestamptz '$CUTOFF')||' orphan samples of '||count(*)||' total' from ui_face_db"
q "select 'would keep '||count(*) filter (where created_at >= timestamptz '$CUTOFF')||' samples across '||count(distinct subject_id) filter (where created_at >= timestamptz '$CUTOFF')||' clusters' from ui_face_db"
echo "-- named people who would lose ALL references (re-learned next time seen): --"
q "select coalesce(string_agg(person,', '),'(none)') from (select trim(subject_name) person from ui_face_db where coalesce(trim(subject_name),'')<>'' group by 1 having count(*) filter (where created_at >= timestamptz '$CUTOFF')=0) x"

if [ "$APPLY" != 1 ]; then
  echo; echo "Dry-run only. Add --apply when it looks right."
  exit 0
fi

echo
echo "=== APPLYING ==="
mkdir -p "$BKDIR"; BKDIR="$(cd "$BKDIR" && pwd)"
TS="$(date +%Y%m%d-%H%M%S)"
BK="$BKDIR/${DB}-pre-clean-$TS.dump"
echo "1) full backup -> $BK"
PGDUMP > "$BK"
echo "   ok ($(du -h "$BK" | cut -f1))"

echo "2) deleting orphan samples (created_at < $CUTOFF)"
q "delete from ui_face_db where created_at < timestamptz '$CUTOFF'"
echo "   remaining: $(q "select count(*)||' samples, '||count(distinct subject_id)||' clusters' from ui_face_db")"

echo "3) restarting the AI/face daemon so it rebuilds the matcher"
restarted=0
for s in $SERVICES; do
  if command -v systemctl >/dev/null 2>&1 && systemctl restart "$s" 2>/dev/null; then
    echo "   restarted $s"; restarted=1; break
  elif command -v service >/dev/null 2>&1 && service "$s" restart 2>/dev/null; then
    echo "   restarted $s"; restarted=1; break
  fi
done
[ "$restarted" = 0 ] && echo "   (couldn't auto-restart; restart your AI/face service manually)"

echo
echo "DONE. Watch recognition over the next day."
echo "REVERT (full restore of the face DB), then restart the AI service:"
echo "  BK='$BK'; $RESTORE_CMD"
