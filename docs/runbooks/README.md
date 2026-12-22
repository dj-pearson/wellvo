# Daily OK — Operational runbooks

Step-by-step procedures for recurring or emergency operational tasks. Each
runbook is self-contained; this index just tracks what exists and its cadence.

## Recurring tasks

| Runbook | Cadence | Owner | Why it matters |
| --- | --- | --- | --- |
| [Sign in with Apple `client_secret` rotation](../auth/sign-in-with-apple-rotation.md) | **Every 5 months** (hard expiry at 6 months) | Backend / ops | If the JWT expires, **all Sign-in-with-Apple logins fail silently**. A reminder issue is auto-opened 30 days before expiry by `.github/workflows/siwa-secret-expiry-reminder.yml`. |

## On-demand / emergency

| Runbook | Trigger |
| --- | --- |
| [Check-ins are not going out](dispatch-stopped.md) | An issue titled `CI Failure: Dispatch Health`, or anyone reporting that prompts stopped |
| [Database migrations and backups](supabase-migrations.md) | First run of the migration workflow (baseline and handover), a failed migration, or a restore |
| [Edge functions image and deploy](edge-functions-image.md) | The deploy workflow failed at the vulnerability gate or the health check, or Deno needs an update |

Add new runbooks under `docs/` and link them here with their trigger and
cadence.
