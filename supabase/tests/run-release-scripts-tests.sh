#!/usr/bin/env bash
# Exercise scripts/run-migrations.sh and scripts/encrypted-db-backup.sh against
# throwaway local databases. Same requirements as run-migration-tests.sh, plus
# age and pg_dump.
set -euo pipefail
cd "$(dirname "$0")/../.."

case "${PGHOST:-}" in
  ''|localhost|127.0.0.1|/*) ;;
  *) echo "Refusing to run against PGHOST=$PGHOST (local only)"; exit 1 ;;
esac

TMP="$(mktemp -d)"
DBS=()
cleanup() {
  for d in "${DBS[@]}"; do dropdb --if-exists --force "$d" >/dev/null 2>&1 || true; done
  rm -rf "$TMP"
}
trap cleanup EXIT

fails=0
pass() { echo "ok   $1"; }
fail() { echo "FAIL $1"; fails=1; }
is() { if [ "$2" = "$3" ]; then pass "$1"; else fail "$1: expected '$3', got '$2'"; fi; }

newdb() { # newdb NAME: sets DB and DB_URL
  DB="dailyok_rel_$$_$1"; DBS+=("$DB")
  createdb "$DB"
  export DB_URL="postgresql:///$DB"
}
q() { psql -d "$DB" -X -q -At -v ON_ERROR_STOP=1 -c "$1"; }
ledger() { q "SELECT count(*) FROM dailyok_migrations.schema_migrations WHERE source = '$1'"; }
runner() { scripts/run-migrations.sh "$@" > "$TMP/out" 2>&1; }
succeeds() { local what="$1"; shift; if "$@"; then pass "$what"; else fail "$what"; cat "$TMP/out"; fi; }
refuses() { # refuses DESCRIPTION EXPECTED_TEXT COMMAND...
  local what="$1" text="$2"; shift 2
  if "$@"; then fail "$what: it succeeded"; cat "$TMP/out"
  elif grep -qF -- "$text" "$TMP/out"; then pass "$what"
  else fail "$what: wrong reason"; cat "$TMP/out"; fi
}
schema() { pg_dump -d "$DB" --schema-only --no-owner --exclude-schema=dailyok_migrations | grep -vE '^\\(un)?restrict '; }

# --- The real migrations ---------------------------------------------------
# pg_cron and pg_net are stubbed by the bootstrap, so drop only their CREATE
# EXTENSION lines, as run-migration-tests.sh does.
real="$TMP/real"; mkdir "$real"
for m in supabase/migrations/*.sql; do
  sed -E '/CREATE EXTENSION IF NOT EXISTS "?(pg_cron|pg_net)"?/d' "$m" > "$real/$(basename "$m")"
done
total="$(find "$real" -name '*.sql' | wc -l)"
last="$(find "$real" -name '*.sql' -exec basename {} \; | LC_ALL=C sort | tail -n 1)"
bootstrap() { PGOPTIONS='--client-min-messages=warning' psql -d "$DB" -X -q -v ON_ERROR_STOP=1 -f supabase/tests/00_bootstrap.sql >/dev/null; }

export MIGRATIONS_DIR="$real"
newdb fresh; bootstrap
succeeds "fresh: every real migration applies" runner apply
is "fresh: all $total are in the ledger" "$(ledger migration)" "$total"
schema > "$TMP/fresh.sql"
succeeds "fresh: a second run succeeds" runner apply
is "fresh: and applies nothing" "$(grep -c '^Applying' "$TMP/out" || true)" 0
is "ledger: anon cannot read or write it" \
  "$(q "SELECT has_schema_privilege('anon', 'dailyok_migrations', 'USAGE')")" f

newdb byhand; bootstrap
for m in "$real"/*.sql; do
  PGOPTIONS='--client-min-messages=warning' psql -d "$DB" -X -q -v ON_ERROR_STOP=1 -f "$m" >/dev/null
done
schema > "$TMP/byhand.sql"
if diff "$TMP/byhand.sql" "$TMP/fresh.sql" > "$TMP/out"; then pass "fresh: same schema as running each file with psql"
else fail "fresh: schema differs from running each file with psql"; head -40 "$TMP/out"; fi
refuses "absent ledger: apply is refused" "no migration ledger" runner apply
refuses "absent ledger: plan is refused" "no migration ledger" runner plan
is "absent ledger: refusing creates nothing" "$(q "SELECT to_regnamespace('dailyok_migrations') IS NULL")" t
refuses "baseline: an unknown file is refused" "exact name" runner apply --baseline 00049
succeeds "baseline: the last real file is accepted" runner apply --baseline "$last"
is "baseline: all $total recorded, none run" "$(ledger baseline)/$(ledger migration)" "$total/0"
schema > "$TMP/after.sql"
is "baseline: schema unchanged" "$(cmp "$TMP/byhand.sql" "$TMP/after.sql" && echo same)" same
refuses "baseline: a second one is refused" "first run only" runner apply --baseline "$last"

# --- Small synthetic sets --------------------------------------------------
syn="$TMP/syn"; mkdir "$syn"; export MIGRATIONS_DIR="$syn"
printf 'BEGIN;\nCREATE TABLE one (id INT);\nCOMMIT;\n' > "$syn/00001_one.sql"
printf 'CREATE TABLE two_a (id INT);\n' > "$syn/00002_a.sql"
printf 'BEGIN;\nCREATE TABLE two_b (id INT);\nCOMMIT;\nSELECT 1;\n' > "$syn/00002_b.sql"

newdb pending
refuses "baseline: refused on an empty database" "nothing has been applied" runner apply --baseline 00001_one.sql
q 'CREATE TABLE one (id INT); CREATE TABLE two_a (id INT)'
succeeds "plan: accepts a baseline" runner plan --baseline 00002_a.sql
is "plan: writes nothing" "$(q "SELECT to_regnamespace('dailyok_migrations') IS NULL")" t
succeeds "baseline + pending: runs" runner apply --baseline 00002_a.sql
is "baseline + pending: only the file after the baseline ran, though both are 00002" \
  "$(grep '^Applying' "$TMP/out")" "Applying 00002_b.sql"
printf 'CREATE TABLE three (id INT);\n' > "$syn/00003_three.sql"
: > "$TMP/gh"
GITHUB_OUTPUT="$TMP/gh" scripts/run-migrations.sh plan > "$TMP/out"
is "pending: plan reports work to do" "$(cat "$TMP/gh")" "work=true"
succeeds "pending: apply" runner apply
is "pending: only the new file ran" "$(grep '^Applying' "$TMP/out")" "Applying 00003_three.sql"
: > "$TMP/gh"
GITHUB_OUTPUT="$TMP/gh" scripts/run-migrations.sh plan > "$TMP/out"
is "up to date: plan reports no work" "$(cat "$TMP/gh")" "work=false"

# A file with statements outside its own BEGIN/COMMIT must still be all or nothing.
printf 'CREATE TABLE four_out (id INT);\nBEGIN;\nCREATE TABLE four_in (email TEXT UNIQUE);\nCOMMIT;\nINSERT INTO four_in VALUES (%s), (%s);\n' \
  "'a@example.test'" "'a@example.test'" > "$syn/00004_four.sql"
printf 'CREATE TABLE five (id INT);\n' > "$syn/00005_five.sql"
refuses "failing: exits non-zero" "00004_four.sql failed and was rolled back" runner apply
is "failing: nothing it did remains, and later files did not run" \
  "$(q "SELECT to_regclass('four_out') IS NULL AND to_regclass('four_in') IS NULL AND to_regclass('five') IS NULL")" t
is "failing: not in the ledger" "$(q "SELECT max(filename) FROM dailyok_migrations.schema_migrations")" 00003_three.sql
is "failing: row values stay out of the log" "$(grep -c 'example.test' "$TMP/out" || true)" 0
is "failing: psql's line number is the file's" "$(grep -c 'run.sql:5: ERROR' "$TMP/out")" 1
printf 'CREATE TABLE four (id INT);\n' > "$syn/00004_four.sql"
succeeds "failing: a fixed file resumes from where it stopped" runner apply
is "failing: both are recorded" "$(q "SELECT count(*) FROM dailyok_migrations.schema_migrations WHERE filename > '00004'")" 2

try() { # try DESCRIPTION EXPECTED_TEXT SQL: a file that must be refused
  printf '%b' "$3" > "$syn/00006_six.sql"
  refuses "$1" "$2" runner apply
  is "$1: no trace" "$(q "SELECT to_regclass('six') IS NULL AND NOT EXISTS (SELECT 1 FROM dailyok_migrations.schema_migrations WHERE filename LIKE '00006%')")" t
  rm "$syn/00006_six.sql"
}
try "unbalanced COMMIT" "COMMIT; line(s)" 'CREATE TABLE six (id INT);\nCOMMIT;\n'
try "indented COMMIT" "transaction control" 'CREATE TABLE six (id INT);\n  COMMIT;\n'
try "ROLLBACK" "transaction control" 'CREATE TABLE six (id INT);\nROLLBACK;\n'
try "psql command" "psql command" 'CREATE TABLE six (id INT);\n\\q\n'
try "unterminated string" "failed and was rolled back" "CREATE TABLE six (id INT);\nSELECT 'x;\n"
try "unterminated comment" "failed and was rolled back" 'CREATE TABLE six (id INT);\n/* x\n'
try "COMMIT after another statement" "transaction control" 'CREATE TABLE six (id INT); COMMIT;\n'
# psql exits 0 for these two, having rolled everything back.
try "COPY FROM STDIN swallows the rest" "ended without being recorded" 'CREATE TABLE six (t TEXT);\nCOPY six FROM STDIN;\nx\n'
try "psql command after a statement" "ended without being recorded" 'CREATE TABLE six (id INT); \\q\n'
# This spelling slips past the text check; the ledger row must not.
printf 'SELECT 1;\nCOMMIT /* x */;\n' > "$syn/00006_six.sql"
refuses "hidden COMMIT: fails" "committed or rolled back partway" runner apply
is "hidden COMMIT: not recorded" "$(q "SELECT count(*) FROM dailyok_migrations.schema_migrations WHERE filename LIKE '00006%'")" 0
rm "$syn/00006_six.sql"

mv "$syn/00003_three.sql" "$syn/00003_renamed.sql"
refuses "renamed file: refused, not run again" "this checkout lacks" runner apply
mv "$syn/00003_renamed.sql" "$syn/00003_three.sql"
printf 'CREATE TABLE late (id INT);\n' > "$syn/00002_c.sql"
succeeds "out of order: applied" runner apply
is "out of order: and said so" "$(grep -c '^NOTE: 00002_c.sql sorts before' "$TMP/out")" 1
printf 'SELECT 1;\n' > "$syn/7 bad.sql"
refuses "bad file name: refused" "not NNNNN_lower_snake_case.sql" runner apply
rm "$syn/7 bad.sql"
refuses "unreachable database: fails" "" env DB_URL="postgresql://127.0.0.1:1/x" scripts/run-migrations.sh apply

# --- Encrypted backup ------------------------------------------------------
backup() { scripts/encrypted-db-backup.sh "$@" > "$TMP/out" 2>&1; }
age-keygen -o "$TMP/key" 2>/dev/null
pub="$(age-keygen -y "$TMP/key")"
q "INSERT INTO one VALUES (4242)"
out="$TMP/b.dump.age"
unset BACKUP_AGE_RECIPIENT
refuses "backup: no key, check fails" "BACKUP_AGE_RECIPIENT is not set" backup --check
refuses "backup: no key, no dump" "BACKUP_AGE_RECIPIENT is not set" backup "$out"
export BACKUP_AGE_RECIPIENT; BACKUP_AGE_RECIPIENT="$(grep SECRET "$TMP/key")"
refuses "backup: a private key is refused" "not an age public key" backup --check
is "backup: and not printed" "$(grep -c 'SECRET' "$TMP/out" || true)" 0
BACKUP_AGE_RECIPIENT="age1notarealkey"
refuses "backup: a malformed key is refused" "age rejects" backup --check
BACKUP_AGE_RECIPIENT="$pub"
succeeds "backup: a good key passes the check" backup --check
refuses "backup: a failed pg_dump fails" "" env DB_URL="postgresql://127.0.0.1:1/x" scripts/encrypted-db-backup.sh "$out"
is "backup: and leaves no file to upload" "$(find "$TMP" -name 'b.dump*' | wc -l)" 0
succeeds "backup: runs" backup "$out"
is "backup: only the encrypted file exists" "$(cd "$TMP" && echo b.dump*)" b.dump.age
is "backup: pg_restore cannot read it as is" "$(pg_restore -l "$out" >/dev/null 2>&1 || echo no)" no
src="$DB"
newdb restored
age -d -i "$TMP/key" "$out" | pg_restore --exit-on-error -d "$DB"
is "backup: restores with the private key" "$(q 'SELECT id FROM one')" 4242
is "backup: the ledger comes back with it" "$(ledger migration)/$(ledger baseline)" \
  "$(DB="$src"; ledger migration)/$(DB="$src"; ledger baseline)"

[ "$fails" = 0 ] && echo "all passed"
exit "$fails"
