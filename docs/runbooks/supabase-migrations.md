# Daily OK: database migrations and pre-migration backups

`.github/workflows/supabase-migrations.yml` applies `supabase/migrations/` to
the production database after a merge to `main` and a `production` environment
approval. It does nothing useful until **First run** below has been done once.

## What a run does

1. Checks the backup encryption key. No key, no run.
2. Checks the database URL.
3. `scripts/run-migrations.sh plan`: read-only, lists the pending files. If
   nothing is pending the run ends here.
4. Dumps the database straight into an [age](https://age-encryption.org)-encrypted
   file and uploads it as `db-backup-encrypted-<run id>`, kept 30 days. This
   repo is public, so anyone signed in to GitHub can download that file; only
   the private key opens it.
5. `scripts/run-migrations.sh apply`: runs each pending file and records it.

The record is the table `dailyok_migrations.schema_migrations`, one row per
file, keyed on the **full file name** (two files are numbered 00049). A file and
its row commit in one transaction, so a failing file leaves nothing behind and
the files after it do not run.

The run refuses, without changing anything, when:

- the database has app objects but no ledger (see **First run**);
- the ledger lists a file the checkout does not have (renamed, deleted, or an
  old checkout). Never rename an applied file;
- a pending file has transaction control other than plain `BEGIN;` / `COMMIT;`
  lines, or a psql backslash command.

A pending file that sorts before one already applied still runs, with a `NOTE`.

## Secrets, by name

| Name | Where | What |
| --- | --- | --- |
| `SUPABASE_DB_URL` | Infisical, project `dailyok`, environment `prod` | Postgres connection string, `postgresql://...`. Not the `https://` Supabase project URL. The role must be able to create a schema and own the app tables, and the host must be reachable from GitHub's runners. |
| `BACKUP_AGE_RECIPIENT` | Infisical, project `dailyok`, environment `prod` | age **public** key, starts with `age1`. |
| age private key | The password manager. **Never** Infisical `prod`, GitHub or this repo: CI must not be able to open the backups. | Starts with `AGE-SECRET-KEY-`. |
| `INFISICAL_CLIENT_ID`, `INFISICAL_CLIENT_SECRET` | GitHub Actions secrets | Already used by the other workflows. |

To create the key pair, on your own computer (`brew install age`,
`apt install age`, or `winget install FiloSottile.age`):

```bash
age-keygen -o dailyok-backup.key    # prints "Public key: age1..."
```

Store the contents of `dailyok-backup.key` in the password manager, put the
public key in Infisical as `BACKUP_AGE_RECIPIENT`, then delete the file. If the
private key is lost, every backup made with it is unreadable. When rotating,
keep the old private key for 30 days, until its last backup expires.

## First run: baseline and handover

Production already has the schema. `progress.txt` says a separate tracker
applied it, and this repo does not record which one or how far it got. Find out
on the database; do not infer it from the repo.

**1. Stop the other tracker.** Two appliers will disagree: a file it applies
after the baseline is missing from this ledger, and this workflow would run it
again. From here on, only this workflow applies migrations.

**2. Ask the database what it has.** With `psql "$DB_URL"`, look for the
tracker's own table first (`auth`, `storage` and `realtime` tables belong to
Supabase, not to this app):

```sql
SELECT schemaname, relname, n_live_tup FROM pg_stat_user_tables
WHERE relname ~* 'migration|schema_version';
```

If it lists file names, compare them with `ls supabase/migrations`. Then check
that against the schema itself. Each line is `t` once that file has been applied:

```sql
SELECT '00048_live_activity_push_tokens' AS file, to_regclass('public.live_activity_push_tokens') IS NOT NULL AS applied
UNION ALL SELECT '00050_invite_tokens_used_by_on_delete', EXISTS (
  SELECT 1 FROM pg_constraint WHERE conname = 'invite_tokens_used_by_fkey' AND confdeltype = 'n')
UNION ALL SELECT '00051_lock_privileged_columns', to_regproc('public.guard_checkin_requests_client_write') IS NOT NULL
UNION ALL SELECT '00052_receiver_timezone_and_reliable_dispatch', to_regproc('public.is_valid_timezone') IS NOT NULL
UNION ALL SELECT '00053_checkin_local_day_dedup', EXISTS (
  SELECT 1 FROM pg_indexes WHERE schemaname = 'public'
  AND indexname = 'idx_checkins_unique_daily_slot' AND indexdef LIKE '%local_date%')
UNION ALL SELECT '00054_atomic_invite_redemption', to_regproc('public.redeem_invite') IS NOT NULL
UNION ALL SELECT '00055_urgent_checkin_coexists', EXISTS (
  SELECT 1 FROM pg_indexes WHERE schemaname = 'public'
  AND indexname = 'idx_checkins_unique_daily_slot' AND indexdef LIKE '%need_help%')
UNION ALL SELECT '00056_dispatch_outbox', to_regclass('public.dispatch_outbox') IS NOT NULL
UNION ALL SELECT '00057_retry_failed_notifications', to_regclass('public.unreached_requests') IS NOT NULL
UNION ALL SELECT '00058_app_store_transactions', to_regclass('public.app_store_transactions') IS NOT NULL
UNION ALL SELECT '00059_app_store_notifications', to_regclass('public.app_store_notifications') IS NOT NULL
UNION ALL SELECT '00060_dispatch_heartbeat', to_regclass('public.dispatch_heartbeats') IS NOT NULL
UNION ALL SELECT '00061_android_owner_waitlist', to_regclass('public.android_owner_waitlist') IS NOT NULL
UNION ALL SELECT '00062_email_alerts', to_regclass('public.email_events') IS NOT NULL
UNION ALL SELECT '00063_invite_nudges', EXISTS (
  SELECT 1 FROM information_schema.columns WHERE table_schema = 'public'
  AND table_name = 'dispatch_outbox' AND column_name = 'invite_id')
UNION ALL SELECT '00064_text_checkins', to_regclass('public.sms_opt_outs') IS NOT NULL
UNION ALL SELECT '00065_solo_family_mode', to_regproc('public.guard_solo_family_owner') IS NOT NULL
UNION ALL SELECT '00066_viewer_invites', to_regproc('public.solo_free_viewers') IS NOT NULL
UNION ALL SELECT '00067_dispatch_zones_once', EXISTS (
  SELECT 1 FROM pg_proc WHERE proname = 'dispatch_scheduled_checkins' AND prosrc LIKE '%zones AS MATERIALIZED%')
UNION ALL SELECT '00068_server_only_functions', NOT has_function_privilege('anon', 'public.has_apple_identity(uuid)', 'EXECUTE')
UNION ALL SELECT '00069_tell_owner_on_account_deletion', to_regclass('public.departure_notices') IS NOT NULL
ORDER BY 1;
```

The two 00049 files are not in the list because no single object marks them.
Files newer than 00069 need their own check: open the file and look for an
object it creates.

The baseline is one file name, and it claims that **every file up to and
including it** has been applied. If there is a gap, apply the missing file by
hand first. A baseline that is too late skips a migration without any error; one
that is too early runs a file twice, which either fails and rolls back or
repeats its data changes.

**3. Plan.** GitHub > Actions > **Run Supabase Migrations** > **Run workflow**,
branch `main`, *baseline* set to the exact file name (for example
`00054_atomic_invite_redemption.sql`), *plan_only* ticked. Read the pending list
in the **Plan** step. On any branch other than `main` the job is skipped.

**4. Apply.** Run it again with the same baseline and *plan_only* unticked.

The baseline is accepted once. Leave the field empty from then on. If a pending
file fails after the baseline was recorded, the baseline stays: fix the file and
let the next merge run it, or run the workflow with no baseline.

## Writing a migration

- `supabase/tests/run-migration-tests.sh` and
  `supabase/tests/run-release-scripts-tests.sh` run on every pull request that
  touches `supabase/**`. Both also run locally against Postgres 16.
- The whole file is one transaction, including anything outside its own
  `BEGIN;` / `COMMIT;`. So `CREATE INDEX CONCURRENTLY` and `VACUUM` fail and roll
  back. `ALTER TYPE ... ADD VALUE` works, but the new value can only be used by
  a later file.
- Query output is discarded and error detail is cut short, because the log is
  public. Reproduce locally to see more.

## When a run fails

The failure is added to the open `CI Failure: Supabase Migrations` issue. Read
the last `ERROR:` line of the failed step.

- *failed and was rolled back*: the database is as it was before that file.
  Nothing to restore. Fix the file (it was never applied, so editing it is safe)
  and merge.
- *committed or rolled back partway*: the file ended the transaction itself, so
  some of it may be live. Compare the database with the file before any rerun.
- *ended without being recorded*: the file stopped psql before the end, usually
  with `COPY ... FROM STDIN` or a `\q`. It was rolled back unless it also ended
  the transaction itself. Use `INSERT` instead, and check the database first.
- *no migration ledger*: do **First run**.

## Restore

A failed migration does not need this. It is for data that a *successful*
migration damaged. Everything written after the backup is lost for whatever you
restore, check-ins included, so restore as little as you can.

1. Download `db-backup-encrypted-<run id>` from the run's page and unzip it.
2. Fetch the age private key from the password manager into a file on a trusted
   machine that has `age` and the PostgreSQL 16 client tools.
3. Restore into a **new, empty** database, never over production. Decrypting
   into a pipe keeps the plain dump off the disk:

   ```bash
   createdb dailyok_restore
   age -d -i dailyok-backup.key backup-pre-migration-*.dump.age \
     | pg_restore --no-owner --no-acl -d dailyok_restore
   ```

   On a plain Postgres, expect errors for `pg_cron`, `pg_net` and other Supabase
   extensions. The app tables and their rows still load.
4. Check it: `SELECT count(*), max(checked_in_at) FROM checkins;` and
   `SELECT max(filename) FROM dailyok_migrations.schema_migrations;` (absent in
   the backup taken just before the baseline).
5. Copy the damaged rows back into production with `pg_dump --data-only -t
   <table>` or a hand-written `UPDATE`, inside a transaction.
6. If the whole database is lost, restore into a fresh Supabase instance as its
   superuser, without `--no-owner --no-acl` so that owners and grants come back,
   and point the services at it. The ledger comes back with the data, so the
   next run applies what is missing.
7. Delete the restore database and the key file.

CI proves the encrypt, decrypt and restore round trip on a small database. A
full restore of a production backup into Supabase has not been rehearsed; do one
before relying on it, and note the date here.

The nightly `coolify/backup-db.sh` on the server is separate: it is not
encrypted and must stay on the server.
