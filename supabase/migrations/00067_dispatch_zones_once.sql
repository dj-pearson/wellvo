-- Daily OK: Look the time zones up once per dispatch run.
-- Migration: 00067_dispatch_zones_once (story TOP-023)
--
-- WHY
-- dispatch_scheduled_checkins() runs every minute and called is_valid_timezone()
-- for each receiver. Each call lists pg_timezone_names, which reads every zone
-- file on the server.
--
-- WHAT CHANGES
--   * dispatch_scheduled_checkins(): the 00065 body, with the zone list read once
--     and joined, as undispatched_checkins() already does. An unknown zone still
--     means America/New_York. Who is prompted, when, and what is sent are the same,
--     so undispatched_checkins() does not change.
--
-- BACKWARD-COMPATIBLE (CLAUDE.md, section A): one body replaced with an identical
-- signature. Safe to replay.

BEGIN;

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
        -- MATERIALIZED: listing the zones reads every zone file on the server.
        WITH zones AS MATERIALIZED (
            SELECT name FROM pg_timezone_names
        )
        SELECT
            rs.id AS setting_id,
            fm.user_id AS receiver_id,
            fm.family_id,
            f.owner_id,
            rs.checkin_time,
            COALESCE(z.name, 'America/New_York') AS tz,
            rs.grace_period_minutes,
            rs.schedule_type,
            rs.weekend_checkin_time,
            rs.custom_schedule,
            rs.quiet_hours_start,
            rs.quiet_hours_end
        FROM receiver_settings rs
        JOIN family_members fm ON fm.id = rs.family_member_id
        JOIN families f ON f.id = fm.family_id
        LEFT JOIN zones z ON z.name = rs.timezone
        WHERE rs.is_active = TRUE
          AND rs.schedule_paused = FALSE
          AND fm.status = 'active'
          AND member_checks_in(fm.role, fm.user_id, f.owner_id, f.mode)
          AND subscription_allows_checkins(f.subscription_status, f.subscription_expires_at)
    LOOP
        BEGIN
            v_tz := rec.tz;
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

COMMIT;
