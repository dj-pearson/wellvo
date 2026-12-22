-- TOP-002: prompts and escalations are resent until the server confirms them.
-- NOW() is fixed for the whole transaction, so "time passes" by moving a row's
-- timestamps back. The tests play the server by writing net._http_response.

CREATE FUNCTION pg_temp.add_receivers(p_count INT, p_time TIME) RETURNS VOID LANGUAGE plpgsql AS $$
DECLARE v_owner UUID := gen_random_uuid(); v_family UUID; v_user UUID; v_member UUID;
BEGIN
    INSERT INTO auth.users (id, email) VALUES (v_owner, v_owner || '@example.test');
    INSERT INTO families (name, owner_id) VALUES ('Test', v_owner) RETURNING id INTO v_family;
    -- The per-plan receiver cap is not what is under test.
    UPDATE families SET max_receivers = p_count WHERE id = v_family;
    FOR i IN 1..p_count LOOP
        v_user := gen_random_uuid();
        INSERT INTO auth.users (id, email) VALUES (v_user, v_user || '@example.test');
        INSERT INTO family_members (family_id, user_id, role, status)
        VALUES (v_family, v_user, 'receiver', 'active') RETURNING id INTO v_member;
        INSERT INTO receiver_settings (family_member_id, checkin_time, timezone)
        VALUES (v_member, p_time, 'UTC')
        ON CONFLICT (family_member_id) DO UPDATE SET checkin_time = EXCLUDED.checkin_time, timezone = 'UTC';
    END LOOP;
END $$;

-- An outbox row whose only attempt was sent p_age ago, and was answered as given.
CREATE FUNCTION pg_temp.attempt(
    p_age INTERVAL, p_status INT DEFAULT NULL, p_error TEXT DEFAULT NULL,
    p_timed_out BOOLEAN DEFAULT NULL
) RETURNS BIGINT LANGUAGE plpgsql AS $$
DECLARE v_req UUID; v_id BIGINT;
BEGIN
    INSERT INTO checkin_requests (family_id, receiver_id, requested_by, type, status, next_escalation_at)
    SELECT f.id, fm.user_id, f.owner_id, 'on_demand', 'pending', NOW() + INTERVAL '30 minutes'
    FROM families f JOIN family_members fm ON fm.family_id = f.id AND fm.role = 'receiver' LIMIT 1
    RETURNING id INTO v_req;
    PERFORM enqueue_dispatch('/escalation-tick', v_req, '{"escalation_step": 2}');
    UPDATE dispatch_outbox SET last_sent_at = NOW() - p_age WHERE checkin_request_id = v_req
    RETURNING id INTO v_id;
    IF p_status IS NOT NULL OR p_error IS NOT NULL OR p_timed_out THEN
        PERFORM pg_temp.answer(v_id, p_status, p_error, p_timed_out);
    END IF;
    RETURN v_id;
END $$;

CREATE FUNCTION pg_temp.answer(p_id BIGINT, p_status INT, p_error TEXT DEFAULT NULL, p_timed_out BOOLEAN DEFAULT NULL)
RETURNS VOID LANGUAGE sql AS $$
    INSERT INTO net._http_response (id, status_code, error_msg, timed_out)
    SELECT net_request_id, p_status, p_error, p_timed_out FROM dispatch_outbox WHERE id = p_id $$;

CREATE FUNCTION pg_temp.expect(p_label TEXT, p_id BIGINT, p_status TEXT, p_attempts INT) RETURNS VOID
LANGUAGE plpgsql AS $$
DECLARE r dispatch_outbox;
BEGIN
    SELECT * INTO STRICT r FROM dispatch_outbox WHERE id = p_id;
    IF r.status <> p_status OR r.attempts <> p_attempts THEN
        RAISE EXCEPTION '%: expected %/% attempts, got %/% (% %)',
            p_label, p_status, p_attempts, r.status, r.attempts, r.last_status_code, r.last_error;
    END IF;
END $$;

SET LOCAL TIME ZONE 'UTC';

-- 500 receivers due in one minute all enqueue, once each.
SELECT pg_temp.add_receivers(500, date_trunc('minute', NOW())::time);
SELECT dispatch_scheduled_checkins();
SELECT dispatch_scheduled_checkins();
DO $$
DECLARE s RECORD;
BEGIN
    ASSERT (SELECT COUNT(*) FROM checkin_requests WHERE type = 'scheduled') = 500, 'one request each';
    ASSERT (SELECT COUNT(*) FROM net.sent) = 500, 'one send each';
    ASSERT (SELECT COUNT(DISTINCT o.checkin_request_id) FROM dispatch_outbox o
            JOIN net.sent n ON n.id = o.net_request_id AND n.body = o.body
            JOIN checkin_requests cr ON cr.id = o.checkin_request_id
             AND cr.receiver_id = (o.body->>'receiver_id')::uuid
            WHERE o.status = 'sent' AND o.path = '/send-checkin-notification') = 500,
        'every send is tracked by its pg_net id';
    SELECT * INTO s FROM net.sent LIMIT 1;
    ASSERT s.url = 'http://edge.test/send-checkin-notification', s.url;
    ASSERT s.headers = '{"Content-Type": "application/json", "Authorization": "Bearer test-key"}', s.headers::text;
    ASSERT s.body ?& ARRAY['receiver_id', 'family_id', 'type', 'slot_key'], s.body::text;
    ASSERT s.timeout_milliseconds = 20000, 'timeout';
    ASSERT NOT EXISTS (SELECT 1 FROM dispatch_outbox o WHERE o::text LIKE '%test-key%'), 'no key stored';
END $$;

-- All 500 refused for load, then all 500 accepted.
INSERT INTO net._http_response (id, status_code) SELECT net_request_id, 429 FROM dispatch_outbox;
UPDATE dispatch_outbox SET last_sent_at = NOW() - INTERVAL '1 minute';
SELECT sweep_dispatch_outbox();
DO $$ BEGIN
    ASSERT (SELECT COUNT(*) FROM net.sent) = 1000, '429s resent';
    ASSERT (SELECT COUNT(*) FROM dispatch_outbox WHERE status = 'sent' AND attempts = 2) = 500, 'second attempt';
END $$;
INSERT INTO net._http_response (id, status_code) SELECT net_request_id, 200 FROM dispatch_outbox;
SELECT sweep_dispatch_outbox();
SELECT sweep_dispatch_outbox();
DO $$ BEGIN
    ASSERT (SELECT COUNT(*) FROM net.sent) = 1000, 'nothing sent after success';
    ASSERT (SELECT COUNT(*) FROM dispatch_outbox WHERE status = 'delivered' AND completed_at IS NOT NULL) = 500, 'delivered';
END $$;

-- escalation_tick: advances the step and enqueues; step 3 becomes missed, unsent.
DO $$
DECLARE v_req UUID; v_n BIGINT := (SELECT COUNT(*) FROM net.sent); o RECORD;
BEGIN
    SELECT id INTO v_req FROM checkin_requests WHERE type = 'scheduled' LIMIT 1;
    FOR i IN 1..3 LOOP
        UPDATE checkin_requests SET next_escalation_at = NOW() WHERE id = v_req;
        PERFORM escalation_tick();
        ASSERT (SELECT escalation_step FROM checkin_requests WHERE id = v_req) = i, 'step advanced';
        SELECT * INTO o FROM dispatch_outbox WHERE checkin_request_id = v_req ORDER BY id DESC LIMIT 1;
        ASSERT o.path = '/escalation-tick' AND o.status = 'sent', 'enqueued';
        ASSERT (o.body->>'escalation_step')::int = i AND o.body->>'request_id' = v_req::text
           AND o.body ?& ARRAY['receiver_id', 'family_id', 'owner_id'], o.body::text;
        ASSERT (SELECT COUNT(*) FROM net.sent) = v_n + i, 'sent once';
    END LOOP;
    PERFORM pg_temp.answer(id, 200) FROM dispatch_outbox WHERE checkin_request_id = v_req AND status = 'sent';
    PERFORM sweep_dispatch_outbox();
    UPDATE checkin_requests SET next_escalation_at = NOW() WHERE id = v_req;
    PERFORM escalation_tick();
    ASSERT (SELECT status FROM checkin_requests WHERE id = v_req) = 'missed', 'missed';
    ASSERT (SELECT COUNT(*) FROM net.sent) = v_n + 3, 'nothing sent for missed';
END $$;
DELETE FROM dispatch_outbox;

-- One sweep over every kind of answer.
DO $$
DECLARE
    ok BIGINT := pg_temp.attempt('1 minute', 200);
    created BIGINT := pg_temp.attempt('1 minute', 204);
    e503 BIGINT := pg_temp.attempt('1 minute', 503);
    e500 BIGINT := pg_temp.attempt('1 minute', 500);
    e429 BIGINT := pg_temp.attempt('1 minute', 429);
    e408 BIGINT := pg_temp.attempt('1 minute', 408);
    e404 BIGINT := pg_temp.attempt('1 minute', 404);
    e401 BIGINT := pg_temp.attempt('1 minute', 401);
    timeout BIGINT := pg_temp.attempt('1 minute', NULL, 'Timeout was reached', TRUE);
    refused BIGINT := pg_temp.attempt('1 minute', NULL, 'Couldn''t connect to server', FALSE);
    silent BIGINT := pg_temp.attempt('2 minutes');
    waiting BIGINT := pg_temp.attempt('119 seconds');
    early BIGINT := pg_temp.attempt('30 seconds', 503);
    answered BIGINT := pg_temp.attempt('1 minute', 503);
    answered_silent BIGINT := pg_temp.attempt('10 minutes');
    snoozed BIGINT := pg_temp.attempt('1 minute', 503);
    reused_id BIGINT := pg_temp.attempt('1 minute');
    v_n BIGINT := (SELECT COUNT(*) FROM net.sent);
BEGIN
    UPDATE checkin_requests SET status = 'checked_in' WHERE id IN
        (SELECT checkin_request_id FROM dispatch_outbox WHERE id IN (answered, answered_silent));
    UPDATE checkin_requests SET snoozed_until = NOW() + INTERVAL '10 minutes' WHERE id =
        (SELECT checkin_request_id FROM dispatch_outbox WHERE id = snoozed);
    -- A response left over from before a crash restarted pg_net's ids.
    INSERT INTO net._http_response (id, status_code, created)
    SELECT net_request_id, 200, NOW() - INTERVAL '1 hour' FROM dispatch_outbox WHERE id = reused_id;

    PERFORM sweep_dispatch_outbox();

    PERFORM pg_temp.expect('200', ok, 'delivered', 1);
    PERFORM pg_temp.expect('204', created, 'delivered', 1);
    PERFORM pg_temp.expect('503', e503, 'sent', 2);
    PERFORM pg_temp.expect('500', e500, 'sent', 2);
    PERFORM pg_temp.expect('429', e429, 'sent', 2);
    PERFORM pg_temp.expect('408', e408, 'sent', 2);
    PERFORM pg_temp.expect('404', e404, 'rejected', 1);
    PERFORM pg_temp.expect('401', e401, 'rejected', 1);
    PERFORM pg_temp.expect('timeout', timeout, 'sent', 2);
    PERFORM pg_temp.expect('connection refused', refused, 'sent', 2);
    PERFORM pg_temp.expect('no response for 2 minutes', silent, 'sent', 2);
    PERFORM pg_temp.expect('no response yet', waiting, 'sent', 1);
    PERFORM pg_temp.expect('failed, backoff not over', early, 'retry', 1);
    PERFORM pg_temp.expect('answered request', answered, 'cancelled', 1);
    PERFORM pg_temp.expect('answered request, no response', answered_silent, 'cancelled', 1);
    PERFORM pg_temp.expect('snoozed request', snoozed, 'retry', 1);
    PERFORM pg_temp.expect('stale response, same id', reused_id, 'sent', 1);
    ASSERT (SELECT last_status_code FROM dispatch_outbox WHERE id = e404) = 404, '404 recorded';
    ASSERT (SELECT COUNT(*) FROM net.sent) = v_n + 7, 'one resend per retryable failure';
    ASSERT (SELECT n.body = o.body AND n.url = 'http://edge.test/escalation-tick'
            FROM dispatch_outbox o JOIN net.sent n ON n.id = o.net_request_id WHERE o.id = e503), 'same request resent';

    -- Settled and in-flight rows stay put; the snoozed one goes when it ends.
    UPDATE checkin_requests SET snoozed_until = NOW() WHERE id =
        (SELECT checkin_request_id FROM dispatch_outbox WHERE id = snoozed);
    PERFORM sweep_dispatch_outbox();
    PERFORM pg_temp.expect('snooze over', snoozed, 'sent', 2);
    ASSERT (SELECT COUNT(*) FROM net.sent) = v_n + 8, 'only the snoozed row was sent';

    -- A request answered between two retries is not resent either.
    UPDATE checkin_requests SET status = 'checked_in' WHERE id =
        (SELECT checkin_request_id FROM dispatch_outbox WHERE id = early);
    UPDATE dispatch_outbox SET next_attempt_at = NOW() WHERE id = early;
    PERFORM sweep_dispatch_outbox();
    PERFORM pg_temp.expect('answered while waiting to retry', early, 'cancelled', 1);
END $$;
DELETE FROM dispatch_outbox;

-- Backoff grows to its ceiling and stops at the cap.
DO $$
DECLARE v_id BIGINT := pg_temp.attempt('0', 503); v_gap INT; v_n BIGINT := (SELECT COUNT(*) FROM net.sent);
BEGIN
    FOREACH v_gap IN ARRAY ARRAY[1, 2, 4, 8, 15, 15, 15] LOOP
        PERFORM sweep_dispatch_outbox();
        ASSERT (SELECT status = 'retry' AND next_attempt_at - last_sent_at
                    = make_interval(mins => v_gap) - INTERVAL '5 seconds'
                FROM dispatch_outbox WHERE id = v_id), format('gap of %s minutes', v_gap);
        UPDATE dispatch_outbox SET next_attempt_at = NOW() WHERE id = v_id;
        PERFORM sweep_dispatch_outbox();
        PERFORM pg_temp.answer(v_id, 503);
    END LOOP;
    PERFORM pg_temp.expect('eighth attempt', v_id, 'sent', 8);
    PERFORM sweep_dispatch_outbox();
    PERFORM sweep_dispatch_outbox();
    PERFORM pg_temp.expect('cap reached', v_id, 'failed', 8);
    ASSERT (SELECT COUNT(*) FROM net.sent) = v_n + 7, 'no ninth send';
END $$;

-- A server down since step 3 fell due, until after the request would be
-- closed, must not cost the viewers their alert: closing the request as missed
-- waits until the alert is settled, and a retry never outlives a closed request.
DO $$
DECLARE v_id BIGINT := pg_temp.attempt('1 minute', 503); v_req UUID; v_n BIGINT := (SELECT COUNT(*) FROM net.sent);
BEGIN
    SELECT checkin_request_id INTO v_req FROM dispatch_outbox WHERE id = v_id;
    UPDATE checkin_requests SET escalation_step = 3, next_escalation_at = NOW() WHERE id = v_req;

    PERFORM escalation_tick();
    PERFORM sweep_dispatch_outbox();
    PERFORM pg_temp.expect('alert still being retried', v_id, 'sent', 2);
    ASSERT (SELECT COUNT(*) FROM net.sent) = v_n + 1, 'alert resent, and no fourth step';

    PERFORM pg_temp.answer(v_id, 200);
    PERFORM sweep_dispatch_outbox();
    PERFORM pg_temp.expect('alert confirmed', v_id, 'delivered', 2);
    PERFORM escalation_tick();
    ASSERT (SELECT status FROM checkin_requests WHERE id = v_req) = 'missed', 'missed once the alert is settled';

    -- Bounded: a sweep that has stopped running cannot hold a request open.
    v_id := pg_temp.attempt('1 minute', 503);
    SELECT checkin_request_id INTO v_req FROM dispatch_outbox WHERE id = v_id;
    UPDATE checkin_requests SET escalation_step = 3, next_escalation_at = NOW() WHERE id = v_req;
    UPDATE dispatch_outbox SET created_at = NOW() - INTERVAL '2 hours' WHERE id = v_id;
    PERFORM escalation_tick();
    ASSERT (SELECT status FROM checkin_requests WHERE id = v_req) = 'missed', 'missed after two hours regardless';

    -- Time spent snoozed does not count: the resend was on hold too.
    v_id := pg_temp.attempt('1 minute', 503);
    SELECT checkin_request_id INTO v_req FROM dispatch_outbox WHERE id = v_id;
    UPDATE checkin_requests SET escalation_step = 3, next_escalation_at = NOW(), snoozed_until = NOW() WHERE id = v_req;
    UPDATE dispatch_outbox SET created_at = NOW() - INTERVAL '3 hours' WHERE id = v_id;
    PERFORM escalation_tick();
    PERFORM sweep_dispatch_outbox();
    PERFORM pg_temp.expect('alert held back by a snooze', v_id, 'sent', 2);
END $$;
DELETE FROM dispatch_outbox;

-- One row that cannot be sent does not stop the others.
DO $$
DECLARE bad BIGINT := pg_temp.attempt('1 minute', 503); good BIGINT := pg_temp.attempt('1 minute', 503);
BEGIN
    UPDATE dispatch_outbox SET attempts = 2147483647 - 1, status = 'retry', next_attempt_at = NOW() WHERE id = bad;
    ALTER TABLE dispatch_outbox ADD CONSTRAINT test_bad CHECK (attempts < 2147483647) NOT VALID;
    PERFORM sweep_dispatch_outbox();
    PERFORM pg_temp.expect('bad row untouched', bad, 'retry', 2147483646);
    PERFORM pg_temp.expect('good row resent', good, 'sent', 2);
END $$;

-- Rows older than 7 days are purged, newer ones kept.
DO $$
DECLARE old BIGINT := pg_temp.attempt('0', 200); young BIGINT := pg_temp.attempt('0', 200);
BEGIN
    UPDATE dispatch_outbox SET created_at = NOW() - INTERVAL '7 days 1 minute' WHERE id = old;
    UPDATE dispatch_outbox SET created_at = NOW() - INTERVAL '6 days 23 hours' WHERE id = young;
    PERFORM sweep_dispatch_outbox();
    ASSERT NOT EXISTS (SELECT 1 FROM dispatch_outbox WHERE id = old), 'old row purged';
    ASSERT EXISTS (SELECT 1 FROM dispatch_outbox WHERE id = young), 'recent row kept';
END $$;

-- If the send cannot be queued, the request is undone too, so the next tick
-- tries again (as in 00052).
DO $$
DECLARE v_n BIGINT;
BEGIN
    PERFORM pg_temp.add_receivers(1, date_trunc('minute', NOW())::time);
    v_n := (SELECT COUNT(*) FROM checkin_requests);
    ALTER FUNCTION net.http_post(TEXT, JSONB, JSONB, JSONB, INT) RENAME TO http_post_gone;
    PERFORM dispatch_scheduled_checkins();
    ASSERT (SELECT COUNT(*) FROM checkin_requests) = v_n, 'request rolled back with its send';
    ALTER FUNCTION net.http_post_gone(TEXT, JSONB, JSONB, JSONB, INT) RENAME TO http_post;
    PERFORM dispatch_scheduled_checkins();
    ASSERT (SELECT COUNT(*) FROM checkin_requests) = v_n + 1, 'next tick sends it';
END $$;

-- Erasing a request's family removes its outbox rows; clients see nothing.
DO $$
DECLARE r TEXT;
BEGIN
    ASSERT (SELECT COUNT(*) FROM dispatch_outbox) > 0;
    ASSERT (SELECT relrowsecurity FROM pg_class WHERE oid = 'dispatch_outbox'::regclass), 'RLS on';
    ASSERT NOT EXISTS (SELECT 1 FROM pg_policies WHERE tablename = 'dispatch_outbox'), 'no policies';
    FOREACH r IN ARRAY ARRAY['anon', 'authenticated'] LOOP
        ASSERT NOT has_table_privilege(r, 'dispatch_outbox', 'SELECT, INSERT, UPDATE, DELETE'), r || ' table access';
        ASSERT NOT has_function_privilege(r, 'post_dispatch(text, jsonb)', 'EXECUTE'), r || ' post';
        ASSERT NOT has_function_privilege(r, 'enqueue_dispatch(text, uuid, jsonb)', 'EXECUTE'), r || ' enqueue';
        ASSERT NOT has_function_privilege(r, 'sweep_dispatch_outbox()', 'EXECUTE'), r || ' sweep';
    END LOOP;
    ASSERT has_table_privilege('service_role', 'dispatch_outbox', 'SELECT'), 'service role can inspect';
    ASSERT (SELECT schedule = '* * * * *' FROM cron.job WHERE jobname = 'sweep-dispatch-outbox'), 'scheduled';
    DELETE FROM checkin_requests;
    ASSERT (SELECT COUNT(*) FROM dispatch_outbox) = 0, 'cascade';
END $$;
