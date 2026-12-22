-- TOP-010: every dispatch and escalation run is recorded, and dispatch_health()
-- reports what happened. NOW() is fixed for the whole transaction, so "time
-- passes" by moving timestamps back.

-- A zone where it is about noon now, so "9 minutes ago" is always today.
CREATE FUNCTION pg_temp.noon_zone() RETURNS TEXT LANGUAGE sql AS $$
    SELECT 'Etc/GMT' || CASE WHEN h > 12 THEN '+' || (h - 12) WHEN h < 12 THEN '-' || (12 - h) ELSE '' END
    FROM (SELECT EXTRACT(HOUR FROM NOW() AT TIME ZONE 'UTC')::int AS h) x $$;
CREATE FUNCTION pg_temp.local_time(p_offset INTERVAL DEFAULT '0') RETURNS TIME LANGUAGE sql AS
$$ SELECT date_trunc('minute', NOW() AT TIME ZONE pg_temp.noon_zone() + p_offset)::time $$;
CREATE FUNCTION pg_temp.dow() RETURNS TEXT LANGUAGE sql AS
$$ SELECT LOWER(TO_CHAR(NOW() AT TIME ZONE pg_temp.noon_zone(), 'Dy')) $$;

CREATE FUNCTION pg_temp.receiver(p_offset INTERVAL DEFAULT '0', p_set TEXT DEFAULT '') RETURNS UUID LANGUAGE plpgsql AS $$
DECLARE v_owner UUID := gen_random_uuid(); v_user UUID := gen_random_uuid(); v_family UUID; v_member UUID;
BEGIN
    INSERT INTO auth.users (id, email) VALUES (v_owner, v_owner || '@example.test'), (v_user, v_user || '@example.test');
    INSERT INTO families (name, owner_id) VALUES ('Test', v_owner) RETURNING id INTO v_family;
    INSERT INTO family_members (family_id, user_id, role, status)
    VALUES (v_family, v_user, 'receiver', 'active') RETURNING id INTO v_member;
    INSERT INTO receiver_settings (family_member_id) VALUES (v_member) ON CONFLICT (family_member_id) DO NOTHING;
    UPDATE receiver_settings SET checkin_time = pg_temp.local_time(p_offset), timezone = pg_temp.noon_zone()
    WHERE family_member_id = v_member;
    IF p_set <> '' THEN
        EXECUTE 'UPDATE receiver_settings SET ' || p_set || ' WHERE family_member_id = $1' USING v_member;
    END IF;
    RETURN v_user;
END $$;
CREATE FUNCTION pg_temp.last(p_job TEXT) RETURNS dispatch_heartbeats LANGUAGE sql AS
$$ SELECT h FROM dispatch_heartbeats h WHERE job = p_job ORDER BY id DESC LIMIT 1 $$;

-- No tick yet reads as no data, not as zero or healthy.
DO $$
DECLARE h RECORD;
BEGIN
    SELECT * INTO h FROM dispatch_health();
    ASSERT h.tick_age_seconds IS NULL AND h.delivered = 0 AND h.undelivered = 0, h::text;
END $$;

-- A run with nothing due is still recorded, with zeros.
SELECT run_dispatch_scheduled_checkins();
DO $$
DECLARE h RECORD;
BEGIN
    ASSERT (SELECT COUNT(*) FROM dispatch_heartbeats) = 1, 'one row per run';
    h := pg_temp.last('dispatch');
    ASSERT h.due = 0 AND h.enqueued = 0 AND h.tick_at = NOW(), h::text;
    ASSERT (SELECT tick_age_seconds FROM dispatch_health()) IS NULL, 'escalation has not run yet';
END $$;
SELECT run_escalation_tick();
DO $$
DECLARE h RECORD := pg_temp.last('escalation');
BEGIN
    ASSERT (SELECT COUNT(*) FROM dispatch_heartbeats) = 2, 'one row per run';
    ASSERT h.due = 0 AND h.enqueued = 0, h::text;
    ASSERT (SELECT tick_age_seconds FROM dispatch_health()) = 0, 'both ran';
END $$;

-- undispatched_checkins() agrees with what dispatch_scheduled_checkins() does,
-- over every schedule type and each boundary.
DO $$
DECLARE
    v_dow TEXT := pg_temp.dow();
    v_now TEXT := to_char(pg_temp.local_time(), 'HH24:MI');
    v_ago TEXT := to_char(pg_temp.local_time('-5 minutes'), 'HH24:MI');
    v_far TEXT := to_char(pg_temp.local_time('3 hours'), 'HH24:MI');
    v_user UUID; v_before INT; v_expected INT; v_first BIGINT; h RECORD;
BEGIN
    PERFORM pg_temp.receiver();                                                      -- due
    PERFORM pg_temp.receiver('-9 minutes');                                          -- due
    PERFORM pg_temp.receiver('-10 minutes');                                         -- too old (0 s to spare)
    PERFORM pg_temp.receiver('1 minute');                                            -- not yet
    PERFORM pg_temp.receiver('0', 'is_active = FALSE');
    PERFORM pg_temp.receiver('0', 'schedule_paused = TRUE');
    PERFORM pg_temp.receiver('0', 'quiet_hours_start = pg_temp.local_time(''-1 hour''), quiet_hours_end = pg_temp.local_time(''1 hour'')');
    PERFORM pg_temp.receiver('0', 'quiet_hours_start = pg_temp.local_time(''1 hour''), quiet_hours_end = pg_temp.local_time(''-1 hour'')'); -- due
    PERFORM pg_temp.receiver('3 hours', 'schedule_type = ''weekday_weekend'', weekend_checkin_time = pg_temp.local_time()'); -- due at weekends
    PERFORM pg_temp.receiver('0', 'schedule_type = ''weekday_weekend'', weekend_checkin_time = pg_temp.local_time(''3 hours'')'); -- due on weekdays
    PERFORM pg_temp.receiver('0', format('schedule_type = ''custom'', custom_schedule = %L', jsonb_build_object(v_dow, v_now))); -- due
    PERFORM pg_temp.receiver('0', 'schedule_type = ''custom'', custom_schedule = ''{}''');
    PERFORM pg_temp.receiver('0', 'schedule_type = ''custom'', custom_schedule = NULL');
    PERFORM pg_temp.receiver('0', format('schedule_type = ''custom'', custom_schedule = %L',
        jsonb_build_object('multiTimes', jsonb_build_object(v_dow, jsonb_build_array(v_now, v_ago, v_far))))); -- 2 due
    PERFORM pg_temp.receiver('0', format('schedule_type = ''custom'', custom_schedule = %L',
        jsonb_build_object('multiTimes', jsonb_build_object(v_dow, '[]'::jsonb), v_dow, v_now)));      -- due
    -- Already answered today, and answered for one of two windows.
    v_user := pg_temp.receiver();
    INSERT INTO checkins (receiver_id, family_id, checked_in_at, source)
    SELECT user_id, family_id, NOW(), 'app' FROM family_members WHERE user_id = v_user;
    v_user := pg_temp.receiver('0', format('schedule_type = ''custom'', custom_schedule = %L',
        jsonb_build_object('multiTimes', jsonb_build_object(v_dow, jsonb_build_array(v_now, v_ago)))));  -- 1 due
    INSERT INTO checkins (receiver_id, family_id, checked_in_at, source, slot_key)
    SELECT user_id, family_id, NOW(), 'app', v_ago FROM family_members WHERE user_id = v_user;
    -- Expired family; removed member; grace period.
    v_user := pg_temp.receiver();
    UPDATE families SET subscription_status = 'expired' WHERE id = (SELECT family_id FROM family_members WHERE user_id = v_user);
    v_user := pg_temp.receiver();
    UPDATE family_members SET status = 'deactivated' WHERE user_id = v_user;
    v_user := pg_temp.receiver();
    UPDATE families SET subscription_status = 'grace_period' WHERE id = (SELECT family_id FROM family_members WHERE user_id = v_user); -- due
    -- Cancelled with paid time left (due), and cancelled long after it ended.
    v_user := pg_temp.receiver();
    UPDATE families SET subscription_status = 'cancelled', subscription_expires_at = NOW() + INTERVAL '5 days' WHERE id = (SELECT family_id FROM family_members WHERE user_id = v_user);
    v_user := pg_temp.receiver();
    UPDATE families SET subscription_status = 'cancelled', subscription_expires_at = NOW() - INTERVAL '30 days' WHERE id = (SELECT family_id FROM family_members WHERE user_id = v_user);

    v_before := undispatched_checkins();
    v_expected := 11;
    ASSERT v_before = v_expected, format('counted %s due, expected %s', v_before, v_expected);

    PERFORM run_dispatch_scheduled_checkins();
    h := pg_temp.last('dispatch');
    ASSERT h.enqueued = v_expected AND h.due = v_expected, format('dispatch disagrees: %s', h);
    ASSERT undispatched_checkins() = 0, 'nothing left';

    -- The next run has nothing to do, and does not recount the last one's rows.
    PERFORM run_dispatch_scheduled_checkins();
    h := pg_temp.last('dispatch');
    ASSERT h.enqueued = 0 AND h.due = 0, h::text;
END $$;

-- Escalation: one step due and sent; a snoozed, an opted-out and a closing one are not due.
DO $$
DECLARE v_ids UUID[]; h RECORD;
BEGIN
    SELECT array_agg(id) INTO v_ids FROM (SELECT id FROM checkin_requests WHERE status = 'pending' ORDER BY id LIMIT 4) x;
    UPDATE checkin_requests SET next_escalation_at = NOW() WHERE id = ANY (v_ids);
    UPDATE checkin_requests SET snoozed_until = NOW() + INTERVAL '5 minutes' WHERE id = v_ids[2];
    UPDATE receiver_settings SET escalation_enabled = FALSE WHERE family_member_id =
        (SELECT fm.id FROM family_members fm JOIN checkin_requests cr ON cr.receiver_id = fm.user_id WHERE cr.id = v_ids[3]);
    UPDATE checkin_requests SET escalation_step = 3 WHERE id = v_ids[4];
    PERFORM run_escalation_tick();
    h := pg_temp.last('escalation');
    ASSERT h.due = 1 AND h.enqueued = 1, h::text;
    ASSERT (SELECT escalation_step FROM checkin_requests WHERE id = v_ids[1]) = 1, 'the step really ran';
END $$;

-- The age is that of the job that is further behind.
DO $$
BEGIN
    UPDATE dispatch_heartbeats SET tick_at = NOW() - INTERVAL '11 minutes' WHERE job = 'dispatch';
    ASSERT (SELECT tick_age_seconds FROM dispatch_health()) = 660, 'a running escalation hides nothing';
    UPDATE dispatch_heartbeats SET tick_at = NOW() - INTERVAL '3 minutes' WHERE job = 'dispatch';
    UPDATE dispatch_heartbeats SET tick_at = NOW() - INTERVAL '12 minutes' WHERE job = 'escalation';
    ASSERT (SELECT tick_age_seconds FROM dispatch_health()) = 720, 'nor does a running dispatch';
END $$;

-- What counts as delivered and undelivered in the last hour.
CREATE FUNCTION pg_temp.sent(p_status TEXT, p_age INTERVAL, p_path TEXT DEFAULT '/send-checkin-notification')
RETURNS UUID LANGUAGE sql AS $$
    WITH r AS (
        INSERT INTO checkin_requests (family_id, receiver_id, requested_by, type, status, next_escalation_at)
        SELECT f.id, fm.user_id, f.owner_id, 'on_demand', 'checked_in', NOW() + INTERVAL '1 hour'
        FROM families f JOIN family_members fm ON fm.family_id = f.id AND fm.role = 'receiver' LIMIT 1 RETURNING id)
    INSERT INTO dispatch_outbox (checkin_request_id, path, body, status, net_request_id, created_at)
    SELECT id, p_path, '{}', p_status, -1, NOW() - p_age FROM r RETURNING checkin_request_id $$;
CREATE FUNCTION pg_temp.expect(p_delivered INT, p_undelivered INT, p_what TEXT) RETURNS VOID LANGUAGE plpgsql AS $$
DECLARE h RECORD;
BEGIN
    SELECT * INTO h FROM dispatch_health();
    ASSERT h.delivered = p_delivered AND h.undelivered = p_undelivered, p_what || ': ' || h::text;
END $$;
DO $$
DECLARE v_id UUID; v_type TEXT;
BEGIN
    DELETE FROM dispatch_outbox;
    PERFORM pg_temp.expect(0, 0, 'empty');
    PERFORM pg_temp.sent('delivered', '10 minutes');
    PERFORM pg_temp.expect(1, 0, 'delivered');
    PERFORM pg_temp.sent('delivered', '61 minutes');
    PERFORM pg_temp.sent('failed', '61 minutes');
    PERFORM pg_temp.expect(1, 0, 'older than an hour');
    PERFORM pg_temp.sent('cancelled', '10 minutes');
    PERFORM pg_temp.expect(1, 0, 'answered before the resend');
    PERFORM pg_temp.sent('sent', '4 minutes');
    PERFORM pg_temp.sent('retry', '4 minutes');
    PERFORM pg_temp.expect(1, 0, 'still in time');
    PERFORM pg_temp.sent('sent', '5 minutes');
    v_id := pg_temp.sent('retry', '10 minutes');
    PERFORM pg_temp.expect(1, 2, 'too long unconfirmed');
    UPDATE checkin_requests SET snoozed_until = NOW() + INTERVAL '1 minute' WHERE id = v_id;
    PERFORM pg_temp.expect(1, 1, 'snoozed');
    PERFORM pg_temp.sent('failed', '10 minutes');
    PERFORM pg_temp.expect(1, 2, 'failed');

    -- A 404 because the receiver has no device leaves a log row; a 401, or a 404
    -- because the route does not exist, leaves none.
    v_id := pg_temp.sent('rejected', '10 minutes');
    PERFORM pg_temp.expect(1, 3, 'rejected');
    INSERT INTO notification_log (user_id, checkin_request_id, type, status)
    SELECT receiver_id, id, 'checkin_reminder', 'failed' FROM checkin_requests WHERE id = v_id;
    PERFORM pg_temp.expect(1, 2, 'rejected, no device');
    INSERT INTO dispatch_outbox (checkin_request_id, path, body, status, net_request_id)
    VALUES (v_id, '/escalation-tick', '{}', 'rejected', -1);
    PERFORM pg_temp.expect(1, 3, 'a rejected escalation always counts');
END $$;

-- A dispatcher that runs but sends nothing. The heartbeat stays fresh, so only
-- the skipped window shows it. One skip is forgiven; two in a row are not.
DELETE FROM dispatch_outbox;
DELETE FROM dispatch_heartbeats;
SELECT pg_temp.receiver() IS NOT NULL;
CREATE OR REPLACE FUNCTION dispatch_scheduled_checkins() RETURNS void LANGUAGE sql AS 'SELECT';
SELECT run_dispatch_scheduled_checkins();
DO $$
DECLARE h RECORD := pg_temp.last('dispatch');
BEGIN
    ASSERT h.due = 1 AND h.enqueued = 0, h::text;
    PERFORM pg_temp.expect(0, 0, 'one skip');
    PERFORM run_dispatch_scheduled_checkins();
    PERFORM run_dispatch_scheduled_checkins();
    PERFORM pg_temp.expect(0, 1, 'skipped by three runs, one window');
    -- "Not counted" is neither a skip nor a clean run.
    UPDATE dispatch_heartbeats SET due = NULL WHERE id = (SELECT id FROM dispatch_heartbeats ORDER BY id OFFSET 1 LIMIT 1);
    PERFORM pg_temp.expect(0, 0, 'uncounted run');
END $$;

-- A run that raises leaves no heartbeat: failing every minute must look stopped.
CREATE OR REPLACE FUNCTION escalation_tick() RETURNS void LANGUAGE plpgsql AS $$ BEGIN RAISE EXCEPTION 'broken'; END $$;
DO $$
DECLARE v_n BIGINT := (SELECT COUNT(*) FROM dispatch_heartbeats); v_raised BOOLEAN := FALSE;
BEGIN
    BEGIN PERFORM run_escalation_tick(); EXCEPTION WHEN OTHERS THEN v_raised := SQLERRM = 'broken'; END;
    ASSERT v_raised, 'the error reaches pg_cron';
    ASSERT (SELECT COUNT(*) FROM dispatch_heartbeats) = v_n, 'no heartbeat';
END $$;

-- The reverse: bookkeeping that breaks must not undo the run. The stand-ins leave
-- a mark so we can see that their work survived.
CREATE TEMP TABLE ran (job TEXT);
CREATE OR REPLACE FUNCTION dispatch_scheduled_checkins() RETURNS void LANGUAGE sql AS $$ INSERT INTO ran VALUES ('dispatch') $$;
CREATE OR REPLACE FUNCTION escalation_tick() RETURNS void LANGUAGE sql AS $$ INSERT INTO ran VALUES ('escalation') $$;
CREATE OR REPLACE FUNCTION undispatched_checkins() RETURNS INT LANGUAGE plpgsql AS $$ BEGIN RAISE EXCEPTION 'broken'; END $$;
SET LOCAL client_min_messages = error;
SELECT run_dispatch_scheduled_checkins();
DO $$
DECLARE h RECORD := pg_temp.last('dispatch');
BEGIN
    ASSERT h.enqueued = 0 AND h.due IS NULL, 'an uncounted run is still a run: ' || h::text;
END $$;
ALTER TABLE dispatch_heartbeats RENAME TO dispatch_heartbeats_gone;
SELECT run_dispatch_scheduled_checkins();
SELECT run_escalation_tick();
DO $$ BEGIN
    ASSERT (SELECT array_agg(job ORDER BY job) FROM ran) = ARRAY['dispatch', 'dispatch', 'escalation'], 'work kept';
END $$;
ALTER TABLE dispatch_heartbeats_gone RENAME TO dispatch_heartbeats;

-- Schedule, purge and access.
DO $$
DECLARE r TEXT; f TEXT; v_purge TEXT;
BEGIN
    ASSERT (SELECT COUNT(*) FROM cron.job WHERE jobname IN ('dispatch-scheduled-checkins', 'escalation-tick')) = 2, 'no second copy';
    ASSERT (SELECT command = 'SELECT run_dispatch_scheduled_checkins()' AND schedule = '* * * * *'
            FROM cron.job WHERE jobname = 'dispatch-scheduled-checkins'), 'dispatch job';
    ASSERT (SELECT command = 'SELECT run_escalation_tick()' AND schedule = '* * * * *'
            FROM cron.job WHERE jobname = 'escalation-tick'), 'escalation job';

    DELETE FROM dispatch_heartbeats;
    INSERT INTO dispatch_heartbeats (job, tick_at, due, enqueued) VALUES
        ('dispatch', NOW() - INTERVAL '30 days 1 second', 0, 0), ('dispatch', NOW() - INTERVAL '29 days', 0, 0);
    SELECT command INTO STRICT v_purge FROM cron.job WHERE jobname = 'purge-dispatch-heartbeats';
    EXECUTE v_purge;
    ASSERT (SELECT COUNT(*) FROM dispatch_heartbeats) = 1
       AND EXISTS (SELECT 1 FROM dispatch_heartbeats WHERE tick_at > NOW() - INTERVAL '30 days'), 'purge';

    ASSERT (SELECT relrowsecurity FROM pg_class WHERE oid = 'dispatch_heartbeats'::regclass), 'RLS on';
    FOREACH r IN ARRAY ARRAY['anon', 'authenticated'] LOOP
        ASSERT NOT has_table_privilege(r, 'dispatch_heartbeats', 'SELECT, INSERT, UPDATE, DELETE'), r || ' table access';
        FOREACH f IN ARRAY ARRAY['undispatched_checkins()', 'run_dispatch_scheduled_checkins()', 'run_escalation_tick()', 'dispatch_health()'] LOOP
            ASSERT NOT has_function_privilege(r, f, 'EXECUTE'), r || ' ' || f;
        END LOOP;
    END LOOP;
    ASSERT has_function_privilege('service_role', 'dispatch_health()', 'EXECUTE'), 'the edge function can read it';
END $$;

-- The migration's first block refuses to add a second copy of a job that another
-- role runs, also when row security hides that job from it.
\set guard `sed -n '/^DO \$\$/,/^END \$\$;/p' supabase/migrations/00060_dispatch_heartbeat.sql`
CREATE TEMP TABLE guard AS SELECT :'guard'::text AS body;
CREATE ROLE test_migrator;
GRANT USAGE ON SCHEMA cron TO test_migrator;
GRANT SELECT ON cron.job, guard TO test_migrator;
CREATE FUNCTION pg_temp.guard_says() RETURNS TEXT LANGUAGE plpgsql AS $$
BEGIN
    EXECUTE (SELECT body FROM guard);
    RETURN 'ok';
EXCEPTION WHEN raise_exception THEN RETURN SQLERRM;
END $$;
DO $$
BEGIN
    ASSERT (SELECT body FROM guard) LIKE 'DO %END %;', 'guard not found in the migration';
    ASSERT pg_temp.guard_says() = 'ok', 'a replay by the owner: ' || pg_temp.guard_says();

    SET LOCAL ROLE test_migrator;
    ASSERT pg_temp.guard_says() LIKE 'test_migrator cannot see both cron jobs%', 'hidden: ' || pg_temp.guard_says();
    RESET ROLE;
    UPDATE cron.job SET username = 'test_migrator' WHERE jobname = 'dispatch-scheduled-checkins';
    ASSERT pg_temp.guard_says() LIKE 'cron job dispatch-scheduled-checkins belongs to role test_migrator%', 'visible: ' || pg_temp.guard_says();
    SET LOCAL ROLE test_migrator;
    ASSERT pg_temp.guard_says() LIKE 'test_migrator cannot see both cron jobs%', 'one hidden: ' || pg_temp.guard_says();
    RESET ROLE;
    UPDATE cron.job SET username = 'test_migrator' WHERE jobname = 'escalation-tick';
    SET LOCAL ROLE test_migrator;
    ASSERT pg_temp.guard_says() = 'ok', 'owns both: ' || pg_temp.guard_says();
    RESET ROLE;
END $$;
