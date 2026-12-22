# Daily OK — Coolify Deployment Guide

## Architecture Overview

```
┌─────────────────────────────────────────────────┐
│                   Coolify VPS                    │
│                                                  │
│  ┌──────────────────────────────────────────┐   │
│  │         Supabase (Coolify Service)       │   │
│  │  ┌─────────┐  ┌──────┐  ┌───────────┐  │   │
│  │  │ Postgres │  │ Auth │  │  Realtime  │  │   │
│  │  │ + pg_cron│  │      │  │           │   │   │
│  │  └─────────┘  └──────┘  └───────────┘   │   │
│  │  ┌─────────┐  ┌──────┐  ┌───────────┐  │   │
│  │  │  Kong   │  │ Rest │  │  Storage   │  │   │
│  │  │  (API)  │  │      │  │           │   │   │
│  │  └─────────┘  └──────┘  └───────────┘   │   │
│  └──────────────────┬───────────────────────┘   │
│                     │ Docker Network             │
│  ┌──────────────────┴───────────────────────┐   │
│  │     Edge Functions (Docker Compose)      │   │
│  │  ┌─────────────────────────────────┐     │   │
│  │  │  Deno Server (port 9000)        │     │   │
│  │  │  - send-checkin-notification    │     │   │
│  │  │  - process-checkin-response     │     │   │
│  │  │  - escalation-tick              │     │   │
│  │  │  - on-demand-checkin            │     │   │
│  │  │  - subscription-webhook         │     │   │
│  │  │  - invite-receiver              │     │   │
│  │  └─────────────────────────────────┘     │   │
│  └──────────────────────────────────────────┘   │
│                                                  │
│  ┌──────────────────────────────────────────┐   │
│  │             Cloudflare DNS               │   │
│  │  api.dailyok.net → Supabase Kong          │   │
│  │  functions.dailyok.net → Edge Functions        │   │
│  └──────────────────────────────────────────┘   │
└─────────────────────────────────────────────────┘
```

## Step-by-Step Setup

### 1. Deploy Supabase on Coolify

1. In Coolify, go to **Services → New Service → Supabase**
2. Configure environment variables:
   - `POSTGRES_PASSWORD` — strong random password
   - `JWT_SECRET` — 32+ character secret
   - `SITE_URL` — `https://dailyok.net`
   - `API_EXTERNAL_URL` — `https://api.dailyok.net`
   - Enable Apple Sign-In provider
3. Deploy and note the **Docker network name** (usually `supabase_default`)
4. Run the SQL migrations in order:
   ```bash
   psql $DATABASE_URL -f supabase/migrations/00001_create_core_tables.sql
   psql $DATABASE_URL -f supabase/migrations/00002_rls_policies.sql
   psql $DATABASE_URL -f supabase/migrations/00003_pg_cron_jobs.sql
   ```

### 2. Configure Database Settings

Connect to the Postgres instance and set the app-level config:

```sql
ALTER DATABASE dailyok SET app.edge_functions_url = 'http://dailyok-edge-functions:9000';
ALTER DATABASE dailyok SET app.service_role_key = 'your-service-role-key';
```

### 3. Deploy Edge Functions

1. In Coolify, go to **Projects → New Resource → Docker Compose**
2. Point to this repository's `docker-compose.yml`
3. Set environment variables in Coolify:
   - `SUPABASE_URL` — internal Supabase URL (e.g., `http://supabase-kong:8000`)
   - `SUPABASE_SERVICE_ROLE_KEY` — from Supabase setup
   - `APNS_KEY_ID` — from Apple Developer portal
   - `APNS_TEAM_ID` — your Apple Team ID
   - `APNS_PRIVATE_KEY` — base64-encoded .p8 key
   - `APNS_ENVIRONMENT` — `development` or `production`
   - `SUPABASE_NETWORK` — Docker network name from step 1
   - `SUBSCRIPTION_VERIFICATION_MODE` (optional): `log` (default) or `enforce`; the server does not start on anything else
4. Deploy. Leave `SOURCE_COMMIT` undefined: Coolify fills it in, and the deploy workflow reads it from `/health` (see `docs/runbooks/edge-functions-image.md`)

`SUBSCRIPTION_VERIFICATION_MODE` decides what happens to a purchase that arrives without a valid
App Store signed transaction: `log` grants it as before and logs `Subscription request without a
valid App Store transaction`, `enforce` refuses it. Switch to `enforce` only when all three hold:

- migration `00058_app_store_transactions.sql` has run;
- `MIN_SUPPORTED_IOS_APP_VERSION` is a release that sends `signed_transaction`;
- Google Play purchases are verified too (US-EDGE005). Until then `enforce` refuses every Android purchase.

#### Email (optional)

Alert emails go through [Resend](https://resend.com). Until the first three are all set, no email is
sent and the server logs `Email is off` with the names of the missing ones. Push and SMS are not affected.

| Variable | Value |
|---|---|
| `RESEND_API_KEY` | API key with sending access only, limited to the sending domain |
| `EMAIL_FROM` | e.g. `Daily OK <alerts@mail.dailyok.net>`; the domain must be verified in Resend |
| `EMAIL_LINK_SECRET` | 32 or more random characters (`openssl rand -hex 32`). Changing it breaks links in emails already sent, unsubscribe links included |
| `EMAIL_LINK_BASE_URL` | Optional. Public address of this server; default `https://functions.dailyok.net` |

DNS for the sending domain `mail.dailyok.net`, all "DNS only" (grey cloud). Resend shows the exact
hosts and values under Domains > Records; copy them from there. Expect these, plus DMARC:

| Type | Purpose |
|---|---|
| TXT (`resend._domainkey...`) | DKIM |
| TXT (`send...`) | SPF |
| MX (`send...`) | Bounces |
| TXT `_dmarc.mail` | DMARC, e.g. `v=DMARC1; p=none; rua=mailto:<a mailbox you read>` |

Leave click and open tracking off for the domain: click tracking rewrites the links in the alerts.
People who use Apple's Hide My Email get nothing until the sending domain is also registered at
Apple: Developer portal > Services > Sign in with Apple for Email Communication.

#### Setup reminders

Migration `00063_invite_nudges.sql` reminds an owner 24 and 72 hours after an invite nobody used,
by push and, when email is on, by email. Nothing needs to be set for that.

`INVITE_REMINDER_SMS_ENABLED=true` also sends the invited person one text after 48 hours. It is off by
default, because that person has not agreed to texts from us. **Decided 2026-12-22: it stays off.** If that is
ever revisited, all three must hold first:

- the Twilio A2P 10DLC campaign covers a setup reminder to an invited person;
- `website/src/pages/Privacy.tsx` says so. It now says that escalation alerts are the only texts we send;
- someone has decided that the owner's invite is enough consent for this text.

#### Check-ins by text (optional, off by default)

People without a smartphone can check in by replying to a text. Until `TEXT_CHECKINS_ENABLED` is
`true` the routes `/text-receiver` and `/twilio-inbound` do not exist and nobody is texted. Before
turning it on, in this order:

1. The A2P 10DLC campaign must be approved for this use: a daily check-in text to someone the
   account holder named, who agrees by replying YES. The texts are in `edge-functions/shared/sms-copy.ts`.
2. The privacy policy and terms on the website must describe it.
3. Migration `00064_text_checkins.sql` has run.
4. In Twilio, on the number (or the Messaging Service that owns it), set the incoming message
   webhook **and** the fallback URL to `https://functions.dailyok.net/twilio-inbound`, method POST.
   Twilio delivers a text again only to the fallback URL. Any other address needs
   `TWILIO_INBOUND_URL` set to exactly what Twilio has, or every text is refused.
5. In Twilio, leave the automatic answers to STOP and START on, and turn off or reword the one to
   HELP: here HELP alerts the family, and we answer it ourselves.
6. Set `TEXT_CHECKINS_ENABLED=true`, redeploy, and try YES, OK, HELP, STOP and START with your own phone.

Do not turn it off again while someone checks in by text: they would get no prompts, their replies
would go unread, and their families would be told they missed check-ins. Move or remove them first:

```sql
SELECT family_id, name, status FROM sms_consents WHERE status IN ('active', 'stopped');
```

If the owner's phone cannot be reached when someone replies STOP, the job `retry-text-stop-notices`
tries again every 15 minutes for a day.

A number that replies STOP gets no text of any kind from this server until it texts START,
escalation alerts included. That holds with the feature off too.

### 4. Configure Cloudflare DNS

| Record | Type  | Value                |
|--------|-------|----------------------|
| @      | A     | Your VPS IP          |
| api    | A     | Your VPS IP          |
| edge   | A     | Your VPS IP          |
| www    | CNAME | dailyok.net           |

Enable Cloudflare proxy (orange cloud) for all records.

### 5. Configure iOS App Secrets

In your GitHub repository **Settings → Secrets and Variables → Actions**, add:

| Secret                        | Description                              |
|-------------------------------|------------------------------------------|
| `APPLE_TEAM_ID`              | Your Apple Developer Team ID             |
| `BUILD_CERTIFICATE_BASE64`   | Base64-encoded .p12 distribution cert    |
| `P12_PASSWORD`               | Password for the .p12 file               |
| `PROVISIONING_PROFILE_BASE64`| Base64-encoded provisioning profile      |
| `PROVISIONING_PROFILE_NAME`  | Name of the provisioning profile         |
| `KEYCHAIN_PASSWORD`          | Temporary keychain password (any string) |
| `ASC_KEY_ID`                 | App Store Connect API Key ID             |
| `ASC_ISSUER_ID`              | App Store Connect API Issuer ID          |
| `ASC_PRIVATE_KEY`            | App Store Connect API .p8 key contents   |
| `SUPABASE_URL`               | `https://api.dailyok.net`                 |
| `SUPABASE_ANON_KEY`          | Supabase anonymous key                   |
| `SUPABASE_DB_URL`            | PostgreSQL connection string             |
| `COOLIFY_WEBHOOK_URL`        | Coolify deployment webhook URL           |
| `COOLIFY_API_TOKEN`          | Coolify API token                        |
| `EDGE_FUNCTIONS_HEALTH_URL`  | `https://functions.dailyok.net`                |

### 6. Database Backup Setup

The `backup-db.sh` script automates daily PostgreSQL backups with 30-day retention.

**Setup:**

```bash
# Copy script to server
scp coolify/backup-db.sh your-vps:/opt/dailyok/coolify/

# Make executable
chmod +x /opt/dailyok/coolify/backup-db.sh

# Add cron job (runs daily at 3 AM)
echo "0 3 * * * DATABASE_URL='postgresql://...' /opt/dailyok/coolify/backup-db.sh >> /var/log/dailyok-backup.log 2>&1" | crontab -

# Verify cron is set
crontab -l
```

**Configuration (environment variables):**

| Variable | Default | Description |
|----------|---------|-------------|
| `DATABASE_URL` | (required) | PostgreSQL connection string |
| `BACKUP_DIR` | `/var/backups/dailyok` | Where backups are stored |
| `RETENTION_DAYS` | `30` | Delete backups older than this |

**Restore from backup:**

```bash
# Decompress and restore
gunzip -c /var/backups/dailyok/dailyok-backup-20260318-030000.sql.gz | psql "$DATABASE_URL"
```

### 7. Apple Developer Setup

1. **App ID**: Register `net.dailyok.app` with capabilities:
   - Push Notifications
   - Sign in with Apple
   - Critical Alerts (requires justification)
2. **APNs Key**: Create in Certificates, Identifiers & Profiles → Keys
3. **Provisioning Profile**: App Store distribution profile
4. **App Store Connect**: Create the app, configure subscriptions:
   - `net.dailyok.caregiver.monthly` — $3.99/mo
   - `net.dailyok.caregiver.yearly` — $29.99/yr
   - `net.dailyok.family.monthly` — $6.99/mo
   - `net.dailyok.family.yearly` — $49.99/yr
   - `net.dailyok.familyplus.monthly` — $9.99/mo
   - `net.dailyok.familyplus.yearly` — $79.99/yr
   - `net.dailyok.addon.receiver` — $2.49/mo
   - `net.dailyok.addon.viewer` — $0.99/mo
   See `docs/PRICING_RESEARCH.md` and
   `docs/APP_STORE_CONNECT_AND_SUPABASE_SETUP.md` §3 for full config.
