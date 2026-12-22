# Daily OK: check-ins are not going out

You are here because of an issue titled `CI Failure: Dispatch Health`. Until it
is fixed, receivers may get no prompt and families no alert for a missed
check-in. Treat it as an outage of the product.

The issue is opened by `.github/workflows/dispatch-probe.yml`, which reads
`https://functions.dailyok.net/health/dispatch` every 10 minutes. While it
fails, it comments once the issue has been quiet for 6 hours, and it closes the issue on the first `ok`.

## Check first

```bash
curl -s -w '\nHTTP %{http_code}\n' https://functions.dailyok.net/health/dispatch
```

| It says | Meaning | Go to |
| --- | --- | --- |
| No answer, or HTTP 502 | The edge functions are down | The container log in Coolify, then [Edge functions image and deploy](edge-functions-image.md) |
| HTTP 401 | The running edge functions predate this endpoint | Deploy `main` |
| 503 `unknown` | Nothing has been recorded, or the database did not answer | A, then B |
| 503 `stale` | The dispatch or the escalation job has not completed a run for over 10 minutes | B |
| 503 `degraded` | The jobs run, but under 95% of the last hour's sends got through | C |
| 200 `unknown` | The jobs run and nothing was sent in the last hour. Not an alarm | |
| 200 `ok` | Working | |

`newest_tick_age_seconds` is the age of whichever job is further behind. A
reading is reused for up to 15 seconds.

The queries below are read-only. Run them on the production database as the role
that owns the cron jobs (or a superuser: other roles don't see them).

### A. Is migration 00060 there?

```sql
SELECT to_regclass('public.dispatch_heartbeats');
```

Empty means it has not been applied: see
[Database migrations and backups](supabase-migrations.md). This is expected
between the first deploy of this endpoint and the approval of that migration.
If the table is there, look for `Could not read dispatch health` in the edge
functions log; it says why the reading failed.

### B. Is pg_cron running the jobs?

```sql
SELECT job, MAX(tick_at) AS newest, NOW() - MAX(tick_at) AS age
FROM dispatch_heartbeats GROUP BY job;

SELECT jobid, jobname, username, active, command FROM cron.job
WHERE jobname IN ('dispatch-scheduled-checkins', 'escalation-tick', 'sweep-dispatch-outbox');

SELECT j.jobname, d.status, d.return_message, d.start_time
FROM cron.job_run_details d JOIN cron.job j USING (jobid)
WHERE j.jobname IN ('dispatch-scheduled-checkins', 'escalation-tick')
ORDER BY d.start_time DESC LIMIT 10;
```

- **Runs with status `failed`**: `return_message` is the error. A run that fails
  leaves no heartbeat, by design. A missing function or column means a migration
  was skipped, which is what happened from March to October 2026.
- **Runs succeed but there is no new heartbeat**: the job's `command` should be
  `SELECT run_dispatch_scheduled_checkins()` or `SELECT run_escalation_tick()`.
  If it is, look for `heartbeat not recorded` in the Postgres log.
- **A job is missing**: it was unscheduled. The `cron.schedule` calls at the end
  of `00060_dispatch_heartbeat.sql` restore it, run as the role that owns the
  other jobs.
- **`active` is false**: it was switched off. `cron.schedule` alone keeps it off;
  first run `SELECT cron.unschedule('<jobname>');`, then the same call.
- **No runs at all**: pg_cron itself is not running. Check that
  `SHOW shared_preload_libraries` contains `pg_cron`, then restart Postgres.
- **The same job twice, under two roles**: both run every minute. Unschedule the
  one whose command does not start with `SELECT run_`, as its own role.

Windows missed by more than 10 minutes are not sent afterwards. Once it runs
again, tell affected families if a whole check-in was skipped.

### C. Why are sends failing?

```sql
SELECT path, status, last_status_code, last_error, COUNT(*), MAX(created_at) AS newest
FROM dispatch_outbox WHERE created_at > NOW() - INTERVAL '1 hour'
GROUP BY 1, 2, 3, 4 ORDER BY 5 DESC;

SELECT tick_at, job, due, enqueued FROM dispatch_heartbeats
WHERE enqueued < due AND tick_at > NOW() - INTERVAL '1 hour' ORDER BY tick_at DESC LIMIT 20;
```

- **401 or 403**: the service key in the database setting `app.service_role_key`
  is not the one the edge functions use (`SUPABASE_SERVICE_ROLE_KEY`).
- **`no response`, `timed out`, or connection errors**: `app.edge_functions_url`
  is wrong, or the server is overloaded. If every row says `no response`, the
  pg_net worker may have stopped; restarting Postgres starts it again.
- **5xx**: the edge functions log has the error.
- **Rows in the second query**: dispatch ran but skipped windows that were due.
  The Postgres log has a `skipped settings` warning with the reason.

What counts as not delivered: `failed`; `rejected`; still unconfirmed after 5
minutes; and windows skipped by two runs in a row. A 404 because the receiver
has no device doesn't count either way. With few sends in an hour a single
failure is enough to go below 95%, and it stays in the figure for an hour.

## What this alarm does not cover

- **It runs from the default branch only.** GitHub ignores the schedule in this
  workflow until the file is on `main`, and always runs `main`'s copy. "Run
  workflow" on the Actions page also needs the file on `main` first.
- **GitHub can start scheduled runs late or skip one**, and it switches schedules
  off in a public repository after 60 days without activity. Every 10 minutes is
  therefore the aim, not a promise. An outside monitor on the same URL (alert on
  anything but HTTP 200) closes that gap.
- **Delivered means the edge functions accepted it**, not that a phone showed it.
