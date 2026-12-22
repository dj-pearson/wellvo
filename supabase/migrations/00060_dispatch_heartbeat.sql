-- Daily OK: Record every dispatch and escalation run, so a stopped one shows.
-- Migration: 00060_dispatch_heartbeat (story TOP-010)
--
-- WHY
-- Scheduled check-ins were not going out from 2026-03-24 to 2026-10-12 and
-- nothing noticed, because nothing recorded that dispatch had run.
--
-- WHAT CHANGES
--   * dispatch_heartbeats: one row per run, also when nothing was due. Kept 30 days.
--   * run_dispatch_scheduled_checkins(), run_escalation_tick(): what pg_cron now
--     calls. Each runs the existing function unchanged, then writes the row.
--   * dispatch_health(): the aggregate numbers behind GET /health/dispatch.
--
-- A run that raises rolls back and leaves no row, so a run that keeps failing
-- looks the same as one that stopped. Both need the alarm.
--
-- Writing the row can never undo a run: a failure there is only a warning.
--
-- BACKWARD-COMPATIBLE (CLAUDE.md, section A): one new table, new functions, one
-- new cron job, and two existing jobs that call a wrapper. The wrapped functions
-- keep their names and bodies. Safe to replay.

BEGIN;

-- pg_cron keys jobs on (name, role). If another role owns these two, scheduling
-- them here would add a second copy and both would run every minute.
DO $$
DECLARE v_job RECORD;
BEGIN
    SELECT j.jobname, j.username INTO v_job FROM cron.job j
    WHERE j.jobname IN ('dispatch-scheduled-checkins', 'escalation-tick')
      AND j.username <> current_user LIMIT 1;
    IF FOUND THEN
        RAISE EXCEPTION 'cron job % belongs to role %, not %', v_job.jobname, v_job.username, current_user
            USING HINT = format('As %I, run SELECT cron.unschedule(%L); then apply this migration within '
                                '10 minutes: a window due in between is still caught up.',
                                v_job.username, v_job.jobname);
    END IF;
    -- Without superuser rights, row security hides other roles' jobs. Both jobs
    -- exist since 00003, so one this role cannot see may be running elsewhere.
    IF row_security_active('cron.job') AND (
        SELECT COUNT(*) FROM cron.job j
        WHERE j.jobname IN ('dispatch-scheduled-checkins', 'escalation-tick')) < 2
    THEN
        RAISE EXCEPTION '% cannot see both cron jobs, dispatch-scheduled-checkins and escalation-tick', current_user
            USING HINT = format('As a superuser, look for them in cron.job. If another role has one, unschedule it as '
                                'that role. Then, as %I, run SELECT cron.schedule(''dispatch-scheduled-checkins'', '
                                '''* * * * *'', ''SELECT dispatch_scheduled_checkins()''), cron.schedule(''escalation-tick'', '
                                '''* * * * *'', ''SELECT escalation_tick()''); and apply this migration again.', current_user);
    END IF;
END $$;

CREATE TABLE IF NOT EXISTS dispatch_heartbeats (
    id BIGINT GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    job TEXT NOT NULL CHECK (job IN ('dispatch', 'escalation')),
    tick_at TIMESTAMPTZ NOT NULL DEFAULT NOW(),
    -- Prompts or escalation steps this run should have sent. NULL: not counted.
    due INT,
    -- Those it put in dispatch_outbox. Lower than due when it skipped some.
    enqueued INT
);
CREATE INDEX IF NOT EXISTS idx_dispatch_heartbeats_job_tick ON dispatch_heartbeats(job, tick_at);

-- RLS on with no policy, and no table grants either: server-side only.
ALTER TABLE dispatch_heartbeats ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON TABLE dispatch_heartbeats FROM PUBLIC, anon, authenticated;

-- -----------------------------------------------------------------------------
-- 1. Windows that are due and have neither a request nor a check-in.
--
-- The same rules as dispatch_scheduled_checkins, written separately on purpose:
-- it is the check on it. Called after a run, so anything it finds was skipped.
-- test_dispatch_heartbeat.sql fails if the two disagree.
--
-- Families marked cancelled or expired are not counted. If dispatch serves some
-- of them, a skipped one goes unnoticed here, but no false alarm results.
-- -----------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION undispatched_checkins()
RETURNS INT
LANGUAGE sql STABLE SECURITY DEFINER
SET search_path = public, pg_temp AS $$
    WITH zones AS MATERIALIZED (
        SELECT name FROM pg_timezone_names
    ), settings AS (
        SELECT fm.user_id AS receiver_id, fm.family_id,
               rs.schedule_type, rs.checkin_time, rs.weekend_checkin_time, rs.custom_schedule,
               rs.quiet_hours_start AS quiet_from, rs.quiet_hours_end AS quiet_to,
               tz.name AS tz, NOW() AT TIME ZONE tz.name AS local_now,
               LOWER(TO_CHAR(NOW() AT TIME ZONE tz.name, 'Dy')) AS dow
        FROM receiver_settings rs
        JOIN family_members fm ON fm.id = rs.family_member_id
        JOIN families f ON f.id = fm.family_id
        LEFT JOIN zones z ON z.name = rs.timezone
        CROSS JOIN LATERAL (SELECT COALESCE(z.name, 'America/New_York') AS name) tz
        WHERE rs.is_active AND NOT rs.schedule_paused
          AND fm.status = 'active'
          AND subscription_allows_checkins(f.subscription_status, f.subscription_expires_at)
    ), days AS (
        SELECT s.*, CASE
            WHEN schedule_type = 'custom' THEN CASE
                WHEN jsonb_typeof(custom_schedule->'multiTimes'->dow) = 'array'
                     AND custom_schedule->'multiTimes'->dow <> '[]' THEN custom_schedule->'multiTimes'->dow
                WHEN custom_schedule->>dow IS NOT NULL THEN jsonb_build_array(custom_schedule->>dow)
                ELSE '[]' END
            WHEN schedule_type = 'weekday_weekend' AND dow IN ('sat', 'sun')
                THEN jsonb_build_array(COALESCE(weekend_checkin_time, checkin_time)::text)
            ELSE jsonb_build_array(checkin_time::text)
        END AS times
        FROM settings s
        WHERE quiet_from IS NULL OR quiet_to IS NULL OR NOT CASE
            WHEN quiet_from <= quiet_to THEN local_now::time BETWEEN quiet_from AND quiet_to
            ELSE local_now::time >= quiet_from OR local_now::time <= quiet_to END
    ), slots AS (
        SELECT d.receiver_id, d.family_id, d.local_now,
               d.local_now::date::timestamp AT TIME ZONE d.tz AS local_midnight,
               -- Text that is not a time has no due moment, so it is not counted.
               CASE WHEN e.value ~ '^([01]?\d|2[0-3]):[0-5]\d(:[0-5]\d(\.\d+)?)?$'
                    THEN date_trunc('minute', e.value::time::interval) END AS at,
               jsonb_array_length(d.times) > 1 AS is_multi
        FROM days d CROSS JOIN LATERAL jsonb_array_elements_text(d.times) e
    )
    SELECT COUNT(*)::int FROM slots s
    WHERE s.local_now::date + s.at <= s.local_now
      -- dispatch_scheduled_checkins' catch-up window.
      AND s.local_now::date + s.at > s.local_now - INTERVAL '10 minutes'
      AND NOT EXISTS (
          SELECT 1 FROM checkins c
          WHERE c.receiver_id = s.receiver_id AND c.family_id = s.family_id
            AND c.checked_in_at >= s.local_midnight
            AND COALESCE(c.slot_key, '') = CASE WHEN s.is_multi THEN to_char(s.at, 'HH24:MI') ELSE '' END)
      AND NOT EXISTS (
          SELECT 1 FROM checkin_requests cr
          WHERE cr.receiver_id = s.receiver_id AND cr.family_id = s.family_id
            AND cr.type = 'scheduled' AND cr.created_at >= s.local_midnight
            AND COALESCE(cr.slot_key, '') = CASE WHEN s.is_multi THEN to_char(s.at, 'HH24:MI') ELSE '' END);
$$;

-- -----------------------------------------------------------------------------
-- 2. What pg_cron calls. No SECURITY DEFINER and no search_path here: the
--    wrapped functions must run exactly as they did when pg_cron called them.
-- -----------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION run_dispatch_scheduled_checkins()
RETURNS void
LANGUAGE plpgsql AS $$
DECLARE
    v_last_id BIGINT;
    v_enqueued INT;
    v_skipped INT;
BEGIN
    SELECT COALESCE(MAX(id), 0) INTO v_last_id FROM public.dispatch_outbox;

    PERFORM public.dispatch_scheduled_checkins();

    BEGIN
        -- created_at is this transaction's start time.
        SELECT COUNT(*) INTO v_enqueued FROM public.dispatch_outbox
        WHERE id > v_last_id AND created_at = NOW() AND path = '/send-checkin-notification';
        BEGIN
            v_skipped := public.undispatched_checkins();
        EXCEPTION WHEN OTHERS THEN
            RAISE WARNING 'undispatched_checkins failed (%): %', SQLSTATE, SQLERRM;
        END;
        INSERT INTO public.dispatch_heartbeats (job, due, enqueued)
        VALUES ('dispatch', v_enqueued + v_skipped, v_enqueued);
    EXCEPTION WHEN OTHERS THEN
        RAISE WARNING 'dispatch heartbeat not recorded (%): %', SQLSTATE, SQLERRM;
    END;
END;
$$;

CREATE OR REPLACE FUNCTION run_escalation_tick()
RETURNS void
LANGUAGE plpgsql AS $$
DECLARE
    v_last_id BIGINT;
    v_due INT;
    v_enqueued INT;
BEGIN
    SELECT COALESCE(MAX(id), 0) INTO v_last_id FROM public.dispatch_outbox;

    BEGIN
        -- escalation_tick's own conditions. Requests at step 3 are closed, not sent.
        SELECT COUNT(*) INTO v_due
        FROM public.checkin_requests cr
        LEFT JOIN public.family_members fm
               ON fm.family_id = cr.family_id AND fm.user_id = cr.receiver_id AND fm.role = 'receiver'
        LEFT JOIN public.receiver_settings rs ON rs.family_member_id = fm.id
        WHERE cr.status = 'pending'
          AND cr.escalation_step < 3
          AND cr.next_escalation_at <= NOW()
          AND COALESCE(rs.escalation_enabled, TRUE)
          AND (cr.snoozed_until IS NULL OR cr.snoozed_until <= NOW());
    EXCEPTION WHEN OTHERS THEN
        RAISE WARNING 'escalation due count failed (%): %', SQLSTATE, SQLERRM;
    END;

    PERFORM public.escalation_tick();

    BEGIN
        SELECT COUNT(*) INTO v_enqueued FROM public.dispatch_outbox
        WHERE id > v_last_id AND created_at = NOW() AND path = '/escalation-tick';
        INSERT INTO public.dispatch_heartbeats (job, due, enqueued)
        VALUES ('escalation', v_due, v_enqueued);
    EXCEPTION WHEN OTHERS THEN
        RAISE WARNING 'escalation heartbeat not recorded (%): %', SQLSTATE, SQLERRM;
    END;
END;
$$;

-- -----------------------------------------------------------------------------
-- 3. The numbers behind GET /health/dispatch. The edge function holds the
--    thresholds (shared/dispatch-health.ts); this only counts.
-- -----------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION dispatch_health()
RETURNS TABLE (tick_age_seconds DOUBLE PRECISION, delivered BIGINT, undelivered BIGINT)
LANGUAGE sql STABLE SECURITY DEFINER
SET search_path = public, pg_temp AS $$
    SELECT
        -- The newest tick of whichever job is further behind, so one running job
        -- cannot hide the other. NULL until both have run.
        (SELECT CASE WHEN COUNT(t.latest) = 2 THEN EXTRACT(EPOCH FROM NOW() - MIN(t.latest))::float8 END
         FROM (SELECT (SELECT MAX(h.tick_at) FROM dispatch_heartbeats h WHERE h.job = j.job) AS latest
               FROM (VALUES ('dispatch'), ('escalation')) j(job)) t),
        o.delivered,
        o.undelivered + m.missed
    FROM (
        SELECT
            COUNT(*) FILTER (WHERE d.status = 'delivered') AS delivered,
            COUNT(*) FILTER (WHERE
                d.status = 'failed'
                -- The server records a prompt it could not send because the
                -- receiver has no device. It did its part, so that is not a
                -- failure of dispatch, and one such family must not keep the
                -- alarm on. A rejection it never recorded is one.
                OR (d.status = 'rejected' AND NOT EXISTS (
                        SELECT 1 FROM notification_log nl
                        WHERE nl.checkin_request_id = d.checkin_request_id
                          AND nl.type = 'checkin_reminder'
                          AND d.path = '/send-checkin-notification'))
                -- Still trying after 5 minutes: the outbox takes an hour to give
                -- up, too long to wait. A snoozed request is waiting on purpose.
                OR (d.status IN ('sent', 'retry')
                    AND d.created_at <= NOW() - INTERVAL '5 minutes'
                    AND NOT EXISTS (
                        SELECT 1 FROM checkin_requests cr
                        WHERE cr.id = d.checkin_request_id AND cr.snoozed_until > NOW()))
            ) AS undelivered
        FROM dispatch_outbox d
        WHERE d.created_at > NOW() - INTERVAL '1 hour'
    ) o, (
        -- Work that never reached the outbox. Skipped twice running, because a
        -- single skip is caught up by the next run. A window is counted by ten
        -- runs in a row, so this takes the largest count, not the sum: a floor.
        SELECT COALESCE(MAX(LEAST(s.skipped, s.skipped_before)), 0) AS missed
        FROM (SELECT h.due - h.enqueued AS skipped,
                     LAG(h.due - h.enqueued) OVER (PARTITION BY h.job ORDER BY h.tick_at, h.id) AS skipped_before
              FROM dispatch_heartbeats h
              WHERE h.tick_at > NOW() - INTERVAL '1 hour') s
        -- LEAST ignores NULLs, and "not counted" is not a skip.
        WHERE s.skipped IS NOT NULL AND s.skipped_before IS NOT NULL
    ) m;
$$;

REVOKE EXECUTE ON FUNCTION undispatched_checkins() FROM PUBLIC, anon, authenticated;
REVOKE EXECUTE ON FUNCTION run_dispatch_scheduled_checkins() FROM PUBLIC, anon, authenticated;
REVOKE EXECUTE ON FUNCTION run_escalation_tick() FROM PUBLIC, anon, authenticated;
REVOKE EXECUTE ON FUNCTION dispatch_health() FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION dispatch_health() TO service_role;

SELECT cron.schedule(
    'dispatch-scheduled-checkins',
    '* * * * *',
    $$SELECT run_dispatch_scheduled_checkins()$$
);
SELECT cron.schedule(
    'escalation-tick',
    '* * * * *',
    $$SELECT run_escalation_tick()$$
);
SELECT cron.schedule(
    'purge-dispatch-heartbeats',
    '37 3 * * *',
    $$DELETE FROM dispatch_heartbeats WHERE tick_at < NOW() - INTERVAL '30 days'$$
);

-- PostgREST finds a new function only after reloading its schema.
NOTIFY pgrst, 'reload schema';

COMMIT;
