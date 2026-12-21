#!/usr/bin/env bash
# Apply the files in supabase/migrations/ that this database has not had yet.
#
#   scripts/run-migrations.sh plan  [--baseline FILE]   read-only: say what apply would do
#   scripts/run-migrations.sh apply [--baseline FILE]
#
# Env: DB_URL (required), MIGRATIONS_DIR (default supabase/migrations).
#
# The ledger is dailyok_migrations.schema_migrations, keyed on the full file
# name because two files are numbered 00049. It has its own schema because
# PostgREST exposes `public`.
#
# A database that has app objects but no ledger was migrated by something else.
# How far it got cannot be inferred, so this refuses until --baseline names the
# last file already applied there. See docs/runbooks/supabase-migrations.md.
#
# This repo's action logs are public: query output is discarded and errors are
# terse, because Postgres puts row values in the DETAIL line.
set -euo pipefail
export LC_ALL=C

die() { echo "ERROR: $*" >&2; exit 1; }

MODE="${1:-}"
case "$MODE" in plan|apply) shift ;; *) die "usage: $0 plan|apply [--baseline FILE]" ;; esac
BASELINE=""
while [ $# -gt 0 ]; do
  case "$1" in
    --baseline)
      BASELINE="${2:-}"; [ -n "$BASELINE" ] || die "--baseline needs a file name"
      shift 2 ;;
    *) die "unknown argument: $1" ;;
  esac
done
[ -n "${DB_URL:-}" ] || die "DB_URL is not set"
DIR="${MIGRATIONS_DIR:-supabase/migrations}"
LEDGER="dailyok_migrations.schema_migrations"

db() { psql "$DB_URL" -X -w -q -v ON_ERROR_STOP=1 -v VERBOSITY=terse "$@"; }
ask() { db -At -c "$1" </dev/null; }

WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT

# --- What the checkout has -------------------------------------------------
[ -d "$DIR" ] || die "no such directory: $DIR"
find "$DIR" -maxdepth 1 -name '*.sql' -exec basename {} \; | sort > "$WORK/files"
[ -s "$WORK/files" ] || die "no migrations in $DIR"
# Names are embedded in SQL below, so hold them to the pattern already in use.
if grep -vE '^[0-9]{5}_[a-z0-9_]+\.sql$' "$WORK/files"; then
  die "the file name(s) above are not NNNNN_lower_snake_case.sql"
fi

# --- What the database has -------------------------------------------------
: > "$WORK/applied"
has_ledger="$(ask "SELECT to_regclass('$LEDGER') IS NOT NULL")"
if [ "$has_ledger" = t ]; then
  ask "SELECT filename FROM $LEDGER" | sort > "$WORK/applied"
fi
# Anything in public that no extension put there.
has_app="$(ask "
  SELECT EXISTS (
    SELECT 1 FROM (
      SELECT 'pg_class'::regclass AS cat, oid FROM pg_class
        WHERE relnamespace = 'public'::regnamespace AND relkind IN ('r','p','v','m','f','S')
      UNION ALL SELECT 'pg_proc'::regclass, oid FROM pg_proc WHERE pronamespace = 'public'::regnamespace
      UNION ALL SELECT 'pg_type'::regclass, oid FROM pg_type
        WHERE typnamespace = 'public'::regnamespace AND typtype IN ('e','d')
    ) o WHERE NOT EXISTS (
      SELECT 1 FROM pg_depend d WHERE d.classid = o.cat AND d.objid = o.oid AND d.deptype = 'e'))")"

: > "$WORK/baseline"
if [ -n "$BASELINE" ]; then
  [ ! -s "$WORK/applied" ] || die "the ledger already has entries; --baseline is for the first run only"
  [ "$has_app" = t ] || die "this database is empty, so nothing has been applied; run without --baseline"
  grep -qxF -- "$BASELINE" "$WORK/files" || die "--baseline must be the exact name of a file in $DIR"
  awk -v last="$BASELINE" '{ print } $0 == last { exit }' "$WORK/files" > "$WORK/baseline"
elif [ ! -s "$WORK/applied" ] && [ "$has_app" = t ]; then
  die "this database has app objects but no migration ledger. Name the last file already applied to it with --baseline (docs/runbooks/supabase-migrations.md)"
fi

if [ -n "$(comm -13 "$WORK/files" "$WORK/applied")" ]; then
  comm -13 "$WORK/files" "$WORK/applied" >&2
  die "the ledger lists the file(s) above, which this checkout lacks: renamed, deleted, or an older checkout"
fi

sort -m "$WORK/applied" "$WORK/baseline" > "$WORK/done"
comm -23 "$WORK/files" "$WORK/done" > "$WORK/pending"
pending_count="$(wc -l < "$WORK/pending")"
newest="$(tail -n 1 "$WORK/done")"

# --- Refuse files that would escape the runner's transaction ---------------
# Each file runs, with its ledger row, inside one transaction opened here. The
# files carry their own BEGIN; / COMMIT; lines, which are blanked out.
while IFS= read -r f; do
  body="$DIR/$f"
  b="$(grep -ciE '^BEGIN;[[:space:]]*(--.*)?$' "$body" || true)"
  c="$(grep -ciE '^COMMIT;[[:space:]]*(--.*)?$' "$body" || true)"
  [ "$b" = "$c" ] || die "$f: $b BEGIN; line(s) but $c COMMIT; line(s)"
  sed -E 's/^(BEGIN|COMMIT);[[:space:]]*(--.*)?$/-- (transaction opened by run-migrations.sh)/I' "$body" > "$WORK/$f"
  if grep -niE '^[[:space:]]*\\|(^|;)[[:space:]]*((BEGIN|COMMIT|ROLLBACK|ABORT)[[:space:]]*;|START[[:space:]]+TRANSACTION|(BEGIN|COMMIT|END|ROLLBACK|ABORT)[[:space:]]+(TRANSACTION|WORK))' "$WORK/$f" >&2; then
    die "$f: transaction control or a psql command on the line(s) above; only plain BEGIN; and COMMIT; at the start of a line are allowed"
  fi
  if [ -n "$newest" ] && [[ "$f" < "$newest" ]]; then
    echo "NOTE: $f sorts before $newest, which is already applied; it will run out of order"
  fi
done < "$WORK/pending"

# --- Plan ------------------------------------------------------------------
if [ -s "$WORK/baseline" ]; then
  echo "Baseline: $(wc -l < "$WORK/baseline") file(s) through $BASELINE recorded as applied, not run"
fi
echo "Applied: $(wc -l < "$WORK/applied")   Pending: $pending_count"
sed 's/^/  pending  /' "$WORK/pending"
if [ -n "${GITHUB_OUTPUT:-}" ] && [ "$MODE" = plan ]; then
  if [ "$pending_count" -gt 0 ] || [ -s "$WORK/baseline" ]; then work=true; else work=false; fi
  echo "work=$work" >> "$GITHUB_OUTPUT"
fi
[ "$MODE" = apply ] || exit 0

# --- Apply -----------------------------------------------------------------
{
  echo "BEGIN;"
  echo "CREATE SCHEMA IF NOT EXISTS dailyok_migrations;"
  echo "REVOKE ALL ON SCHEMA dailyok_migrations FROM PUBLIC;"
  echo "CREATE TABLE IF NOT EXISTS $LEDGER ("
  echo "  filename TEXT PRIMARY KEY CONSTRAINT migration_ended_its_transaction CHECK (filename <> ''),"
  echo "  applied_at TIMESTAMPTZ NOT NULL DEFAULT NOW(),"
  echo "  source TEXT NOT NULL CHECK (source IN ('baseline', 'migration')));"
  sed "s/.*/INSERT INTO $LEDGER (filename, source) VALUES ('&', 'baseline');/" "$WORK/baseline"
  echo "COMMIT;"
} > "$WORK/ledger"
PGOPTIONS='--client-min-messages=warning' db -f "$WORK/ledger" >/dev/null

while IFS= read -r f; do
  echo "Applying $f"
  {
    # On one line with the file's first line, so psql reports its line numbers.
    # The name lives in a transaction-local setting: if the body ever ended our
    # transaction, it would be blank at the INSERT and fail the CHECK.
    printf '%s ' "BEGIN; LOCK TABLE $LEDGER IN SHARE ROW EXCLUSIVE MODE;" \
      "DO \$run\$ BEGIN PERFORM set_config('dailyok_migrations.file', '$f', true);" \
      "IF EXISTS (SELECT 1 FROM $LEDGER WHERE filename = '$f') THEN" \
      "RAISE EXCEPTION '$f was applied by another run'; END IF; END \$run\$;"
    cat "$WORK/$f"
    printf '\n;\n%s\n%s\n' \
      "INSERT INTO $LEDGER (filename, source) VALUES (current_setting('dailyok_migrations.file', true), 'migration');" \
      "COMMIT;"
  } > "$WORK/run.sql"
  if ! db -f "$WORK/run.sql" >/dev/null 2>"$WORK/err"; then
    cat "$WORK/err" >&2
    if grep -q migration_ended_its_transaction "$WORK/err"; then
      die "$f committed or rolled back partway, so some of its changes may be live. It is not in the ledger; inspect the database before running again"
    fi
    die "$f failed and was rolled back; later files were not run"
  fi
  cat "$WORK/err" >&2
  # psql exits 0 when the file swallows the rest of the script (COPY FROM STDIN)
  # or quits it, and the transaction is then rolled back. Believe only the row.
  recorded="$(ask "SELECT count(*) FROM $LEDGER WHERE filename = '$f'")"
  [ "$recorded" = 1 ] || die "$f ended without being recorded, so it is not applied (COPY FROM STDIN or a psql command in it?). Later files were not run; inspect the database before running again"
done < "$WORK/pending"
echo "Done: $pending_count migration(s) applied"
