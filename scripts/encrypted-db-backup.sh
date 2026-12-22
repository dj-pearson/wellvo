#!/usr/bin/env bash
# Dump a database straight into an age-encrypted file. The plain dump is never
# written to disk.
#
#   scripts/encrypted-db-backup.sh --check        only validate the key
#   scripts/encrypted-db-backup.sh OUT.dump.age
#
# Env: BACKUP_AGE_RECIPIENT  age public key (age1...). The matching private key
#                            must not be available to CI.
#      DB_URL                connection string (not needed for --check)
set -euo pipefail
die() { echo "ERROR: $*" >&2; exit 1; }

OUT="${1:-}"
[ -n "$OUT" ] || die "usage: $0 --check | OUTFILE.age"
command -v age >/dev/null || die "age is not installed"

KEY="${BACKUP_AGE_RECIPIENT:-}"
[ -n "$KEY" ] || die "BACKUP_AGE_RECIPIENT is not set (Infisical: project dailyok, environment prod). Refusing to continue without an encrypted backup"
# Never echo the value: a private key pasted here by mistake would be published.
[[ "$KEY" =~ ^age1[a-z0-9]+$ ]] || die "BACKUP_AGE_RECIPIENT is not an age public key (age1...)"
age -r "$KEY" -o /dev/null </dev/null 2>/dev/null || die "age rejects BACKUP_AGE_RECIPIENT"
if [ "$OUT" = --check ]; then echo "Backup key OK"; exit 0; fi

[[ "$OUT" == *.age ]] || die "the output name must end in .age"
[ -n "${DB_URL:-}" ] || die "DB_URL is not set"
trap 'rm -f "$OUT.partial"' EXIT
pg_dump "$DB_URL" -w --format=custom | age -r "$KEY" -o "$OUT.partial"
[ "$(head -c 21 "$OUT.partial")" = "age-encryption.org/v1" ] || die "the output is not an age file"
mv "$OUT.partial" "$OUT"
echo "Encrypted backup: $OUT ($(stat -c %s "$OUT") bytes)"
