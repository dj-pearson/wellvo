-- Daily OK: Retry scheduled prompts and escalations until the server confirms.
-- Migration: 00056_dispatch_outbox (story TOP-002)
--
-- WHY
-- dispatch_scheduled_checkins and escalation_tick posted to the edge functions
-- with net.http_post and never read the answer. escalation_tick has already
-- advanced the step by then, so a container restart, a timeout or a 429 lost
-- that prompt or alert for good.
--
-- WHAT CHANGES
--   * dispatch_outbox: one row per prompt or escalation step, holding the
--     request body and the pg_net id of the latest attempt.
--   * enqueue_dispatch(): records the row and makes the first attempt. Both
--     producers call it. The only other difference from 00052: escalation_tick
--     marks a request missed once its alerts are settled, not while one is
--     still being retried.
--   * sweep_dispatch_outbox(): runs every minute and settles or resends rows.
--
-- pg_net FACTS THIS RELIES ON
--   * A request is sent only after the calling transaction commits, so a row and
--     its first attempt commit or roll back together.
--   * http_post returns the id that later appears as net._http_response.id.
--   * The worker handles requests in batches (200 by default) and commits a
--     whole batch at once, so one slow request delays the answers of the others.
--   * Transport failures (connection refused, DNS) are recorded with a NULL
--     status_code and an error_msg.
--   * Both net tables are UNLOGGED: a Postgres crash empties them. That shows up
--     here as "no response" and is resent. Responses expire after ~6 hours.
--
-- RETRY POLICY
--   2xx                       delivered
--   4xx other than 408, 429   rejected, final
--   anything else, or nothing within 2 minutes: resend
--   Resends are due 1, 2, 4, 8, 15, 15 and 15 minutes after the previous
--   attempt. After 8 attempts (about an hour) the row is marked failed.
--
-- Delivery is at-least-once: when an answer is lost, the same prompt can arrive
-- twice. A duplicate reminder is better than a missing one.
--
-- BACKWARD-COMPATIBLE (CLAUDE.md, section A): one new table, new functions, one
-- new cron job, and two bodies replaced with identical signatures. Works with
-- edge functions deployed before or after it. Safe to replay.

BEGIN;

-- The sweep reads pg_net's answers as the role running this migration. pg_net
-- 0.12 and later allow that by default; earlier versions may not. Stop here with
-- the remedy instead of installing a sweep that errors every minute.
DO $$
BEGIN
    IF NOT has_schema_privilege(current_user, 'net', 'USAGE')
       OR NOT has_table_privilege(current_user, 'net._http_response', 'SELECT') THEN
        RAISE EXCEPTION '% cannot read net._http_response', current_user
            USING HINT = format('As the owner of schema net, run: GRANT USAGE ON SCHEMA net TO %1$I; '
                                'GRANT SELECT ON net._http_response TO %1$I;', current_user);
    END IF;
END $$;

-- -----------------------------------------------------------------------------
-- 1. Table. No credentials or host are stored: the URL and the service key are
--    read from the database settings at send time.
-- -----------------------------------------------------------------------------
CREATE TABLE IF NOT EXISTS dispatch_outbox (
    id BIGINT GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    -- CASCADE: erasing an account removes its rows here too.
    checkin_request_id UUID NOT NULL REFERENCES checkin_requests(id) ON DELETE CASCADE,
    path TEXT NOT NULL,
    body JSONB NOT NULL,
    -- sent:      attempt in flight, waiting for the answer
    -- retry:     last attempt failed, waiting for next_attempt_at
    -- delivered: server answered 2xx
    -- rejected:  server answered with a final 4xx
    -- failed:    attempts used up
    -- cancelled: request was answered or closed before a resend was due
    status TEXT NOT NULL DEFAULT 'sent'
        CHECK (status IN ('sent', 'retry', 'delivered', 'rejected', 'failed', 'cancelled')),
    attempts INT NOT NULL DEFAULT 1,
    net_request_id BIGINT NOT NULL,
    last_sent_at TIMESTAMPTZ NOT NULL DEFAULT NOW(),
    next_attempt_at TIMESTAMPTZ,
    last_status_code INT,
    last_error TEXT,
    created_at TIMESTAMPTZ NOT NULL DEFAULT NOW(),
    completed_at TIMESTAMPTZ
);

CREATE INDEX IF NOT EXISTS idx_dispatch_outbox_open
    ON dispatch_outbox(id) WHERE status IN ('sent', 'retry');
CREATE INDEX IF NOT EXISTS idx_dispatch_outbox_created ON dispatch_outbox(created_at);
CREATE INDEX IF NOT EXISTS idx_dispatch_outbox_request ON dispatch_outbox(checkin_request_id);

-- RLS on with no policy, and no table grants either: server-side only.
ALTER TABLE dispatch_outbox ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON TABLE dispatch_outbox FROM PUBLIC, anon, authenticated;

-- -----------------------------------------------------------------------------
-- 2. Sending
-- -----------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION post_dispatch(p_path TEXT, p_body JSONB)
RETURNS BIGINT
LANGUAGE sql VOLATILE SECURITY DEFINER
SET search_path = public, pg_temp AS $$
    -- 20s, not pg_net's 5s default: an escalation that pushes and texts several
    -- people can outlast 5s, and a timeout on work that succeeded means a
    -- duplicate alert. Three full batches at 20s still fit in the 2 minutes the
    -- sweep waits.
    SELECT net.http_post(
        url := current_setting('app.edge_functions_url') || p_path,
        headers := jsonb_build_object(
            'Content-Type', 'application/json',
            'Authorization', 'Bearer ' || current_setting('app.service_role_key')
        ),
        body := p_body,
        timeout_milliseconds := 20000
    );
$$;

-- Errors propagate, as they did from net.http_post: the caller's own handling
-- then undoes the request row or step it had just written.
CREATE OR REPLACE FUNCTION enqueue_dispatch(p_path TEXT, p_request_id UUID, p_body JSONB)
RETURNS void
LANGUAGE sql VOLATILE SECURITY DEFINER
SET search_path = public, pg_temp AS $$
    INSERT INTO dispatch_outbox (checkin_request_id, path, body, net_request_id)
    VALUES (p_request_id, p_path, p_body, post_dispatch(p_path, p_body));
$$;

-- -----------------------------------------------------------------------------
-- 3. Sweep
-- -----------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION sweep_dispatch_outbox()
RETURNS void
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = public, pg_temp AS $$
DECLARE
    c_max_attempts CONSTANT INT := 8;
    c_no_response_after CONSTANT INTERVAL := INTERVAL '2 minutes';
    c_max_backoff_minutes CONSTANT INT := 15;
    -- The sweep ticks once a minute; without this, a tick landing a few
    -- milliseconds early would push each resend back by a whole minute.
    c_tick_jitter CONSTANT INTERVAL := INTERVAL '5 seconds';
    c_keep CONSTANT INTERVAL := INTERVAL '7 days';
    rec RECORD;
    v_due TIMESTAMPTZ;
    v_error TEXT;
    v_request RECORD;
BEGIN
    FOR rec IN
        WITH responses AS MATERIALIZED (
            SELECT DISTINCT ON (r.id) r.id, r.status_code, r.timed_out, r.error_msg, r.created
            FROM net._http_response r
            ORDER BY r.id, r.created DESC
        )
        SELECT o.id, o.status, o.path, o.body, o.attempts, o.checkin_request_id,
               o.last_sent_at, o.next_attempt_at,
               r.id IS NOT NULL AS answered, r.status_code, r.timed_out, r.error_msg
        FROM dispatch_outbox o
        -- pg_net ids can restart after a crash, so an older response with the
        -- same id is not ours. The minute of slack is because "created" is when
        -- the worker's batch began, not when the answer arrived.
        LEFT JOIN responses r
               ON r.id = o.net_request_id
              AND r.created >= o.last_sent_at - INTERVAL '1 minute'
        WHERE o.status IN ('sent', 'retry')
        ORDER BY o.id
        -- Two overlapping sweeps must not both resend a row.
        FOR UPDATE OF o SKIP LOCKED
    LOOP
        BEGIN
            v_due := rec.next_attempt_at;

            IF rec.status = 'sent' THEN
                IF rec.status_code BETWEEN 200 AND 299 THEN
                    UPDATE dispatch_outbox
                    SET status = 'delivered', last_status_code = rec.status_code,
                        last_error = NULL, completed_at = NOW()
                    WHERE id = rec.id;
                    CONTINUE;
                END IF;

                IF rec.status_code BETWEEN 400 AND 499 AND rec.status_code NOT IN (408, 429) THEN
                    UPDATE dispatch_outbox
                    SET status = 'rejected', last_status_code = rec.status_code,
                        last_error = 'HTTP ' || rec.status_code, completed_at = NOW()
                    WHERE id = rec.id;
                    CONTINUE;
                END IF;

                CONTINUE WHEN NOT rec.answered AND rec.last_sent_at > NOW() - c_no_response_after;

                v_error := CASE
                    WHEN NOT rec.answered THEN 'no response'
                    WHEN rec.timed_out THEN 'timed out'
                    WHEN rec.status_code IS NOT NULL THEN 'HTTP ' || rec.status_code
                    ELSE COALESCE(rec.error_msg, 'request failed')
                END;

                IF rec.attempts >= c_max_attempts THEN
                    UPDATE dispatch_outbox
                    SET status = 'failed', last_status_code = rec.status_code,
                        last_error = v_error, completed_at = NOW()
                    WHERE id = rec.id;
                    RAISE WARNING 'dispatch_outbox: gave up on row % (%) after % attempts: %',
                        rec.id, rec.path, rec.attempts, v_error;
                    CONTINUE;
                END IF;

                v_due := rec.last_sent_at - c_tick_jitter + make_interval(
                    mins => LEAST(c_max_backoff_minutes, (2 ^ (rec.attempts - 1))::int));
                UPDATE dispatch_outbox
                SET status = 'retry', next_attempt_at = v_due,
                    last_status_code = rec.status_code, last_error = v_error
                WHERE id = rec.id;
            END IF;

            -- Read now rather than in the loop query: the receiver may have
            -- answered while earlier rows were being handled.
            SELECT cr.status, cr.snoozed_until INTO v_request
            FROM checkin_requests cr
            WHERE cr.id = rec.checkin_request_id;

            IF v_request.status IS DISTINCT FROM 'pending' THEN
                UPDATE dispatch_outbox
                SET status = 'cancelled', completed_at = NOW()
                WHERE id = rec.id;
                CONTINUE;
            END IF;

            -- A snooze defers the resend, as it defers escalation_tick.
            CONTINUE WHEN v_due > NOW() OR v_request.snoozed_until > NOW();

            UPDATE dispatch_outbox
            SET status = 'sent', attempts = rec.attempts + 1,
                net_request_id = post_dispatch(rec.path, rec.body),
                last_sent_at = NOW(), next_attempt_at = NULL
            WHERE id = rec.id;
        EXCEPTION WHEN OTHERS THEN
            -- The row keeps its previous state and is picked up next minute.
            RAISE WARNING 'sweep_dispatch_outbox: skipped row % (%): %',
                rec.id, SQLSTATE, SQLERRM;
        END;
    END LOOP;

    DELETE FROM dispatch_outbox WHERE created_at < NOW() - c_keep;
END;
$$;

REVOKE EXECUTE ON FUNCTION post_dispatch(TEXT, JSONB) FROM PUBLIC, anon, authenticated;
REVOKE EXECUTE ON FUNCTION enqueue_dispatch(TEXT, UUID, JSONB) FROM PUBLIC, anon, authenticated;
REVOKE EXECUTE ON FUNCTION sweep_dispatch_outbox() FROM PUBLIC, anon, authenticated;

-- -----------------------------------------------------------------------------
-- 4. Producers. Bodies are 00052's except for the send, and that escalation_tick
--    does not mark a request missed while one of its alerts is still unconfirmed.
-- -----------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION dispatch_scheduled_checkins()
RETURNS void AS $$
DECLARE
    -- A window is dispatched if it came due within this lookback and has no
    -- request yet today. Covers late or skipped pg_cron ticks.
    c_catch_up CONSTANT INTERVAL := INTERVAL '10 minutes';
    rec RECORD;
    v_tz TEXT;
    v_local_now TIMESTAMP;
    v_local_today DATE;
    v_local_midnight TIMESTAMPTZ;
    v_local_time TIME;
    current_dow TEXT;
    target_times TIME[];
    is_multi BOOLEAN;
    t TIME;
    v_due TIMESTAMP;
    v_slot_key TEXT;
    v_owner UUID;
    v_request_id UUID;
BEGIN
    FOR rec IN
        SELECT
            rs.id AS setting_id,
            fm.user_id AS receiver_id,
            fm.family_id,
            f.owner_id,
            rs.checkin_time,
            rs.timezone,
            rs.grace_period_minutes,
            rs.schedule_type,
            rs.weekend_checkin_time,
            rs.custom_schedule,
            rs.quiet_hours_start,
            rs.quiet_hours_end
        FROM receiver_settings rs
        JOIN family_members fm ON fm.id = rs.family_member_id
        JOIN families f ON f.id = fm.family_id
        WHERE rs.is_active = TRUE
          AND rs.schedule_paused = FALSE
          AND fm.status = 'active'
          AND f.subscription_status IN ('active', 'grace_period')
    LOOP
        BEGIN
            v_tz := CASE WHEN is_valid_timezone(rec.timezone) THEN rec.timezone
                         ELSE 'America/New_York' END;
            v_local_now := NOW() AT TIME ZONE v_tz;
            v_local_today := v_local_now::date;
            -- Local midnight as an absolute instant, independent of the
            -- session timezone.
            v_local_midnight := v_local_today::timestamp AT TIME ZONE v_tz;
            v_local_time := v_local_now::time;
            current_dow := LOWER(TO_CHAR(v_local_now, 'Dy'));

            -- Quiet hours, including ranges that wrap midnight.
            IF rec.quiet_hours_start IS NOT NULL AND rec.quiet_hours_end IS NOT NULL THEN
                IF (rec.quiet_hours_start <= rec.quiet_hours_end
                        AND v_local_time BETWEEN rec.quiet_hours_start AND rec.quiet_hours_end)
                   OR (rec.quiet_hours_start > rec.quiet_hours_end
                        AND (v_local_time >= rec.quiet_hours_start OR v_local_time <= rec.quiet_hours_end))
                THEN
                    CONTINUE;
                END IF;
            END IF;

            CASE rec.schedule_type
                WHEN 'daily' THEN
                    target_times := ARRAY[rec.checkin_time];
                WHEN 'weekday_weekend' THEN
                    IF current_dow IN ('sat', 'sun') THEN
                        target_times := ARRAY[COALESCE(rec.weekend_checkin_time, rec.checkin_time)];
                    ELSE
                        target_times := ARRAY[rec.checkin_time];
                    END IF;
                WHEN 'custom' THEN
                    IF rec.custom_schedule IS NOT NULL
                       AND rec.custom_schedule->'multiTimes' ? current_dow
                       AND jsonb_typeof(rec.custom_schedule->'multiTimes'->current_dow) = 'array'
                       AND jsonb_array_length(rec.custom_schedule->'multiTimes'->current_dow) > 0
                    THEN
                        SELECT array_agg(elem::time)
                        INTO target_times
                        FROM jsonb_array_elements_text(rec.custom_schedule->'multiTimes'->current_dow) AS elem;
                    ELSIF rec.custom_schedule IS NOT NULL
                          AND rec.custom_schedule ? current_dow
                          AND rec.custom_schedule->>current_dow IS NOT NULL
                    THEN
                        target_times := ARRAY[(rec.custom_schedule->>current_dow)::time];
                    ELSE
                        CONTINUE;
                    END IF;
                ELSE
                    target_times := ARRAY[rec.checkin_time];
            END CASE;

            is_multi := COALESCE(array_length(target_times, 1), 0) > 1;
            v_owner := rec.owner_id;

            FOREACH t IN ARRAY target_times LOOP
                -- Seconds are ignored so "08:00:30" behaves like "08:00".
                v_due := v_local_today + date_trunc('minute', t::interval)::time;
                CONTINUE WHEN v_due > v_local_now OR v_due <= v_local_now - c_catch_up;

                -- slot_key distinguishes windows on a multi-window day; NULL on
                -- a single-window day keeps the legacy one-per-day dedup.
                v_slot_key := CASE WHEN is_multi THEN to_char(t, 'HH24:MI') ELSE NULL END;

                -- Per-slot: skip if this slot already has a check-in today.
                CONTINUE WHEN EXISTS (
                    SELECT 1 FROM checkins c
                    WHERE c.receiver_id = rec.receiver_id
                      AND c.family_id = rec.family_id
                      AND c.checked_in_at >= v_local_midnight
                      AND COALESCE(c.slot_key, '') = COALESCE(v_slot_key, '')
                );

                -- Per-slot idempotency: at most one scheduled request per slot
                -- per local day, however many ticks see the window as due.
                CONTINUE WHEN EXISTS (
                    SELECT 1 FROM checkin_requests cr
                    WHERE cr.receiver_id = rec.receiver_id
                      AND cr.family_id = rec.family_id
                      AND cr.type = 'scheduled'
                      AND cr.created_at >= v_local_midnight
                      AND COALESCE(cr.slot_key, '') = COALESCE(v_slot_key, '')
                );

                INSERT INTO checkin_requests (
                    family_id, receiver_id, requested_by, type, status,
                    escalation_step, next_escalation_at, slot_key
                ) VALUES (
                    rec.family_id,
                    rec.receiver_id,
                    v_owner,
                    'scheduled',
                    'pending',
                    0,
                    NOW() + (rec.grace_period_minutes || ' minutes')::interval,
                    v_slot_key
                )
                RETURNING id INTO v_request_id;

                PERFORM enqueue_dispatch(
                    '/send-checkin-notification',
                    v_request_id,
                    jsonb_build_object(
                        'receiver_id', rec.receiver_id,
                        'family_id', rec.family_id,
                        'type', 'scheduled',
                        'slot_key', v_slot_key
                    )
                );
            END LOOP;
        EXCEPTION WHEN OTHERS THEN
            -- One malformed row (bad custom_schedule time, etc.) must not stop
            -- every other receiver's check-in for this minute.
            RAISE WARNING 'dispatch_scheduled_checkins: skipped settings % (%): %',
                rec.setting_id, SQLSTATE, SQLERRM;
        END;
    END LOOP;
END;
$$ LANGUAGE plpgsql SECURITY DEFINER;

CREATE OR REPLACE FUNCTION escalation_tick()
RETURNS void AS $$
DECLARE
    rec RECORD;
BEGIN
    FOR rec IN
        SELECT
            cr.id AS request_id,
            cr.family_id,
            cr.receiver_id,
            cr.escalation_step,
            cr.requested_by,
            f.owner_id,
            COALESCE(rs.reminder_interval_minutes, 30) AS reminder_interval_minutes
        FROM checkin_requests cr
        JOIN families f ON f.id = cr.family_id
        LEFT JOIN family_members fm
               ON fm.family_id = cr.family_id
              AND fm.user_id = cr.receiver_id
              AND fm.role = 'receiver'
        LEFT JOIN receiver_settings rs ON rs.family_member_id = fm.id
        WHERE cr.status = 'pending'
          AND cr.next_escalation_at <= NOW()
          AND COALESCE(rs.escalation_enabled, TRUE) = TRUE
          AND (cr.snoozed_until IS NULL OR cr.snoozed_until <= NOW())
    LOOP
        IF rec.escalation_step >= 3 THEN
            -- Closing the request cancels its unconfirmed sends, so wait for
            -- them: with a short reminder interval the viewers' alert may still
            -- be retrying. Two hours outlasts every retry; the limit is there so
            -- a stopped sweep cannot hold requests open for good.
            UPDATE checkin_requests cr
            SET status = 'missed'
            WHERE cr.id = rec.request_id
              AND cr.status = 'pending'
              AND NOT EXISTS (
                  SELECT 1 FROM dispatch_outbox o
                  WHERE o.checkin_request_id = cr.id
                    AND o.status IN ('sent', 'retry')
                    AND GREATEST(o.created_at, cr.snoozed_until) > NOW() - INTERVAL '2 hours'
              );
        ELSE
            UPDATE checkin_requests
            SET escalation_step = rec.escalation_step + 1,
                next_escalation_at = NOW() + (rec.reminder_interval_minutes || ' minutes')::interval
            WHERE id = rec.request_id
              AND status = 'pending';

            -- Answered between the SELECT and this UPDATE: nothing to send.
            CONTINUE WHEN NOT FOUND;

            PERFORM enqueue_dispatch(
                '/escalation-tick',
                rec.request_id,
                jsonb_build_object(
                    'request_id', rec.request_id,
                    'receiver_id', rec.receiver_id,
                    'family_id', rec.family_id,
                    'escalation_step', rec.escalation_step + 1,
                    'owner_id', rec.owner_id
                )
            );
        END IF;
    END LOOP;
END;
$$ LANGUAGE plpgsql SECURITY DEFINER;

SELECT cron.schedule(
    'sweep-dispatch-outbox',
    '* * * * *',
    $$SELECT sweep_dispatch_outbox()$$
);

COMMIT;
