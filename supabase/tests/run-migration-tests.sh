#!/usr/bin/env bash
# Apply every migration, in order, to a throwaway Postgres database, then run
# supabase/tests/test_*.sql against it. Each test file runs in a transaction
# that is rolled back, and fails by raising (ASSERT / RAISE EXCEPTION).
#
#   supabase/tests/run-migration-tests.sh [test-name-substring]
#
# Needs psql/createdb and a local superuser via the usual PG* variables. It
# refuses any PGHOST that is not local: this must never touch a real database.
set -euo pipefail
cd "$(dirname "$0")/../.."

case "${PGHOST:-}" in
  ''|localhost|127.0.0.1|/*) ;;
  *) echo "Refusing to run against PGHOST=$PGHOST (local only)"; exit 1 ;;
esac

DB="dailyok_test_$$"
trap 'dropdb --if-exists --force "$DB" >/dev/null 2>&1 || true' EXIT
createdb "$DB"
psql -d "$DB" -qc "ALTER DATABASE $DB SET app.edge_functions_url = 'http://edge.test'" \
  -c "ALTER DATABASE $DB SET app.service_role_key = 'test-key'"
run() { PGOPTIONS='--client-min-messages=warning' psql -d "$DB" -X -q -v ON_ERROR_STOP=1 "$@"; }

run -f supabase/tests/00_bootstrap.sql >/dev/null
for m in $(ls supabase/migrations/*.sql | sort); do
  # pg_cron and pg_net are stubbed by the bootstrap; everything else is real.
  if ! sed -E '/CREATE EXTENSION IF NOT EXISTS "?(pg_cron|pg_net)"?/d' "$m" | run >/dev/null; then
    echo "FAIL migration $m"; exit 1
  fi
done
echo "ok   $(ls supabase/migrations/*.sql | wc -l) migrations applied"

status=0; ran=0
for t in supabase/tests/test_*.sql; do
  [ -e "$t" ] || continue
  [[ "$t" == *"${1:-}"* ]] || continue
  ran=$((ran + 1))
  if { echo 'BEGIN;'; cat "$t"; echo; echo 'ROLLBACK;'; } | run >/dev/null; then
    echo "ok   $t"
  else
    echo "FAIL $t"; status=1
  fi
done
echo "$ran test file(s) run"
exit $status
