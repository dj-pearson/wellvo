-- TOP-006: prompts that failed are retried within the cap and window, only while
-- the request is pending, and never alongside the dispatch outbox.
-- NOW() is fixed for the whole transaction, so "time passes" by moving a row's
-- timestamps back.

CREATE FUNCTION pg_temp.add_request() RETURNS UUID LANGUAGE plpgsql AS $$
DECLARE v_owner UUID := gen_random_uuid(); v_user UUID := gen_random_uuid(); v_family UUID; v_req UUID;
BEGIN
    INSERT INTO auth.users (id, email) VALUES (v_owner, v_owner || '@example.test'), (v_user, v_user || '@example.test');
    INSERT INTO families (name, owner_id) VALUES ('Test', v_owner) RETURNING id INTO v_family;
    INSERT INTO family_members (family_id, user_id, role, status) VALUES (v_family, v_user, 'receiver', 'active');
    INSERT INTO checkin_requests (family_id, receiver_id, requested_by, type, status, next_escalation_at)
    VALUES (v_family, v_user, v_owner, 'scheduled', 'pending', NOW() + INTERVAL '30 minutes')
    RETURNING id INTO v_req;
    RETURN v_req;
END $$;

-- A due log row for a request of its own, unless given one.
CREATE FUNCTION pg_temp.add_log(
    p_status notification_status, p_req UUID DEFAULT pg_temp.add_request(),
    p_type notification_type DEFAULT 'checkin_reminder', p_age INTERVAL DEFAULT '2 minutes'
) RETURNS UUID LANGUAGE sql AS $$
    INSERT INTO notification_log (user_id, checkin_request_id, type, status, sent_at, next_retry_at)
    SELECT receiver_id, id, p_type, p_status, NOW() - p_age, NOW() FROM checkin_requests WHERE id = p_req
    RETURNING id $$;

CREATE FUNCTION pg_temp.request_of(p_log UUID) RETURNS UUID LANGUAGE sql AS
$$ SELECT checkin_request_id FROM notification_log WHERE id = p_log $$;

-- How many times the job has sent this row, and that retry_count agrees.
CREATE FUNCTION pg_temp.expect(p_label TEXT, p_log UUID, p_sends INT) RETURNS VOID LANGUAGE plpgsql AS $$
DECLARE v_sends INT; v_count INT;
BEGIN
    SELECT COUNT(*) INTO v_sends FROM net.sent WHERE body->>'notification_log_id' = p_log::text;
    SELECT retry_count INTO v_count FROM notification_log WHERE id = p_log;
    IF v_sends <> p_sends OR v_count <> p_sends THEN
        RAISE EXCEPTION '%: expected % sends, got % (retry_count %)', p_label, p_sends, v_sends, v_count;
    END IF;
END $$;

DO $$
DECLARE
    failed UUID := pg_temp.add_log('failed');
    on_demand UUID := pg_temp.add_log('failed');
    unconfirmed UUID := pg_temp.add_log('sent');
    confirmed UUID := pg_temp.add_log('failed');
    exhausted UUID := pg_temp.add_log('failed');
    not_due UUID := pg_temp.add_log('failed');
    never_due UUID := pg_temp.add_log('failed');
    too_old UUID := pg_temp.add_log('failed', p_age => '2 hours');
    in_window UUID := pg_temp.add_log('failed', p_age => '119 minutes');
    checked_in UUID := pg_temp.add_log('failed');
    missed UUID := pg_temp.add_log('failed');
    expired UUID := pg_temp.add_log('sent');
    snoozed UUID := pg_temp.add_log('failed');
    snooze_over UUID := pg_temp.add_log('failed');
    owner_alert UUID := pg_temp.add_log('failed', p_type => 'owner_alert');
    viewer_alert UUID := pg_temp.add_log('failed', p_type => 'viewer_alert');
    step_one UUID := pg_temp.add_log('failed', p_type => 'escalation');
    s RECORD;
BEGIN
    UPDATE notification_log SET delivery_confirmed_at = NOW() WHERE id = confirmed;
    UPDATE notification_log SET max_retries = 0 WHERE id = exhausted;
    UPDATE notification_log SET next_retry_at = NOW() + INTERVAL '1 second' WHERE id = not_due;
    UPDATE notification_log SET next_retry_at = NULL WHERE id = never_due;
    UPDATE checkin_requests SET status = 'checked_in' WHERE id = pg_temp.request_of(checked_in);
    UPDATE checkin_requests SET status = 'missed' WHERE id = pg_temp.request_of(missed);
    UPDATE checkin_requests SET status = 'expired' WHERE id = pg_temp.request_of(expired);
    UPDATE checkin_requests SET snoozed_until = NOW() + INTERVAL '1 minute' WHERE id = pg_temp.request_of(snoozed);
    UPDATE checkin_requests SET snoozed_until = NOW() WHERE id = pg_temp.request_of(snooze_over);

    UPDATE checkin_requests SET type = 'on_demand' WHERE id = pg_temp.request_of(on_demand);

    PERFORM retry_undelivered_notifications();

    PERFORM pg_temp.expect('failed', failed, 1);
    PERFORM pg_temp.expect('owner''s own request (TOP-022)', on_demand, 1);
    PERFORM pg_temp.expect('sent but unconfirmed', unconfirmed, 1);
    PERFORM pg_temp.expect('inside the window', in_window, 1);
    PERFORM pg_temp.expect('snooze over', snooze_over, 1);
    PERFORM pg_temp.expect('confirmed', confirmed, 0);
    PERFORM pg_temp.expect('cap used up', exhausted, 0);
    PERFORM pg_temp.expect('not due', not_due, 0);
    PERFORM pg_temp.expect('no retry time', never_due, 0);
    PERFORM pg_temp.expect('outside the window', too_old, 0);
    PERFORM pg_temp.expect('checked in', checked_in, 0);
    PERFORM pg_temp.expect('missed', missed, 0);
    PERFORM pg_temp.expect('expired', expired, 0);
    PERFORM pg_temp.expect('snoozed', snoozed, 0);
    PERFORM pg_temp.expect('owner alert', owner_alert, 0);
    PERFORM pg_temp.expect('viewer alert', viewer_alert, 0);
    PERFORM pg_temp.expect('step 1 reminder', step_one, 0);
    ASSERT (SELECT COUNT(*) FROM net.sent) = 5, 'nothing else sent';

    SELECT n.*, cr.receiver_id, cr.family_id INTO s
    FROM net.sent n, checkin_requests cr
    WHERE n.body->>'notification_log_id' = failed::text AND cr.id = pg_temp.request_of(failed);
    ASSERT s.url = 'http://edge.test/send-checkin-notification', s.url;
    ASSERT s.headers->>'Authorization' = 'Bearer test-key', 'authorized';
    ASSERT s.body = jsonb_build_object('receiver_id', s.receiver_id, 'family_id', s.family_id,
        'type', 'scheduled', 'is_retry', true, 'notification_log_id', failed), s.body::text;
END $$;
DELETE FROM net.sent;

-- Backoff is 2, 4, 8 minutes and stops after three retries.
DO $$
DECLARE v_log UUID := pg_temp.add_log('failed'); v_gap INT; v_n INT := 0;
BEGIN
    FOREACH v_gap IN ARRAY ARRAY[2, 4, 8] LOOP
        PERFORM retry_undelivered_notifications();
        PERFORM retry_undelivered_notifications();
        v_n := v_n + 1;
        PERFORM pg_temp.expect('retry ' || v_n, v_log, v_n);
        ASSERT (SELECT next_retry_at = NOW() + make_interval(mins => v_gap) FROM notification_log WHERE id = v_log),
            format('gap of %s minutes', v_gap);
        UPDATE notification_log SET next_retry_at = NOW() WHERE id = v_log;
    END LOOP;
    PERFORM retry_undelivered_notifications();
    PERFORM pg_temp.expect('after the cap', v_log, 3);
END $$;

-- The outbox and this job never both resend one prompt.
DO $$
DECLARE v_req UUID := pg_temp.add_request(); v_log UUID; v_new UUID; v_box BIGINT;
BEGIN
    -- The answer was lost after the server had logged a failure.
    PERFORM enqueue_dispatch('/send-checkin-notification', v_req, '{"type": "scheduled"}');
    SELECT id INTO v_box FROM dispatch_outbox WHERE checkin_request_id = v_req;
    UPDATE dispatch_outbox SET last_sent_at = NOW() - INTERVAL '2 minutes' WHERE id = v_box;
    v_log := pg_temp.add_log('failed', v_req);
    PERFORM retry_undelivered_notifications();
    PERFORM pg_temp.expect('outbox waiting for its answer', v_log, 0);

    PERFORM sweep_dispatch_outbox();
    ASSERT (SELECT status = 'sent' AND attempts = 2 FROM dispatch_outbox WHERE id = v_box), 'outbox resent it';
    PERFORM retry_undelivered_notifications();
    PERFORM pg_temp.expect('outbox resend in flight', v_log, 0);

    UPDATE dispatch_outbox SET status = 'retry', next_attempt_at = NOW() + INTERVAL '15 minutes' WHERE id = v_box;
    PERFORM retry_undelivered_notifications();
    PERFORM pg_temp.expect('outbox resend planned', v_log, 0);

    -- That resend logged its own row, and is settled: only the new row counts.
    v_new := pg_temp.add_log('failed', v_req, p_age => '1 minute');
    UPDATE dispatch_outbox SET status = 'delivered' WHERE id = v_box;
    PERFORM retry_undelivered_notifications();
    PERFORM pg_temp.expect('older row of the same prompt', v_log, 0);
    PERFORM pg_temp.expect('newest row of the same prompt', v_new, 1);

    -- Confirmed on any device: done, whichever row recorded it.
    UPDATE notification_log SET next_retry_at = NOW() WHERE id = v_new;
    UPDATE notification_log SET delivery_confirmed_at = NOW(), next_retry_at = NULL WHERE id = v_log;
    PERFORM retry_undelivered_notifications();
    PERFORM pg_temp.expect('another row was confirmed', v_new, 1);

    -- A 404 (no push token) is final for the outbox; the retry is this job's.
    v_req := pg_temp.add_request();
    PERFORM enqueue_dispatch('/send-checkin-notification', v_req, '{"type": "scheduled"}');
    UPDATE dispatch_outbox SET last_sent_at = NOW() - INTERVAL '1 minute' WHERE checkin_request_id = v_req;
    INSERT INTO net._http_response (id, status_code) SELECT net_request_id, 404 FROM dispatch_outbox WHERE checkin_request_id = v_req;
    v_log := pg_temp.add_log('failed', v_req);
    PERFORM sweep_dispatch_outbox();
    PERFORM retry_undelivered_notifications();
    PERFORM pg_temp.expect('no push token', v_log, 1);
    ASSERT (SELECT status = 'rejected' AND attempts = 1 FROM dispatch_outbox WHERE checkin_request_id = v_req), 'outbox done';

    -- A sweep that has stopped does not hold retries back for good, and an open
    -- escalation step is a different message.
    v_req := pg_temp.add_request();
    PERFORM enqueue_dispatch('/send-checkin-notification', v_req, '{"type": "scheduled"}');
    UPDATE dispatch_outbox SET last_sent_at = NOW() - INTERVAL '5 minutes' WHERE checkin_request_id = v_req;
    PERFORM enqueue_dispatch('/escalation-tick', v_req, '{"escalation_step": 1}');
    v_log := pg_temp.add_log('failed', v_req);
    PERFORM retry_undelivered_notifications();
    PERFORM pg_temp.expect('sweep stopped', v_log, 1);

    -- The sweep holds a resend back during a snooze, so its due time can be long
    -- past when the snooze ends. It is still the outbox's to send, once.
    v_req := pg_temp.add_request();
    PERFORM enqueue_dispatch('/send-checkin-notification', v_req, '{"type": "scheduled"}');
    UPDATE dispatch_outbox SET status = 'retry', next_attempt_at = NOW() - INTERVAL '15 minutes' WHERE checkin_request_id = v_req;
    v_log := pg_temp.add_log('failed', v_req, p_age => '20 minutes');
    UPDATE checkin_requests SET snoozed_until = NOW() - INTERVAL '1 second' WHERE id = v_req;
    PERFORM retry_undelivered_notifications();
    PERFORM pg_temp.expect('outbox resend held back by a snooze', v_log, 0);
    PERFORM sweep_dispatch_outbox();
    ASSERT (SELECT attempts FROM dispatch_outbox WHERE checkin_request_id = v_req) = 2, 'outbox sent it';
    UPDATE dispatch_outbox SET last_sent_at = NOW() - INTERVAL '5 minutes' WHERE checkin_request_id = v_req;
    UPDATE checkin_requests SET snoozed_until = NOW() - INTERVAL '5 minutes' WHERE id = v_req;
    PERFORM retry_undelivered_notifications();
    PERFORM pg_temp.expect('sweep stopped after a snooze', v_log, 1);
END $$;
DELETE FROM dispatch_outbox;

-- Bringing the clock forward after a failed step 2 (what escalation-tick does)
-- sends step 3 on the next tick. The request then stays open for the full
-- interval and while the owner's alert is still being resent.
DO $$
DECLARE v_req UUID := pg_temp.add_request(); v_owner_step BIGINT;
BEGIN
    UPDATE checkin_requests SET escalation_step = 1, next_escalation_at = NOW() WHERE id = v_req;
    PERFORM escalation_tick();
    PERFORM escalation_tick();
    ASSERT (SELECT escalation_step FROM checkin_requests WHERE id = v_req) = 2, 'waits out the interval by default';
    SELECT id INTO v_owner_step FROM dispatch_outbox WHERE checkin_request_id = v_req;

    UPDATE checkin_requests SET next_escalation_at = NOW() WHERE id = v_req;
    PERFORM escalation_tick();
    PERFORM escalation_tick();
    ASSERT (SELECT escalation_step = 3 AND status = 'pending' AND next_escalation_at > NOW()
            FROM checkin_requests WHERE id = v_req), 'viewer step ran once, request still open';
    ASSERT (SELECT COUNT(*) FROM dispatch_outbox WHERE checkin_request_id = v_req
            AND (body->>'escalation_step')::int = 3) = 1, 'viewer step enqueued once';

    UPDATE dispatch_outbox SET status = 'delivered' WHERE checkin_request_id = v_req AND id <> v_owner_step;
    UPDATE dispatch_outbox SET status = 'retry', next_attempt_at = NOW() + INTERVAL '1 minute' WHERE id = v_owner_step;
    UPDATE checkin_requests SET next_escalation_at = NOW() WHERE id = v_req;
    PERFORM escalation_tick();
    ASSERT (SELECT status FROM checkin_requests WHERE id = v_req) = 'pending', 'open while the owner alert retries';
    UPDATE dispatch_outbox SET status = 'delivered' WHERE id = v_owner_step;
    PERFORM escalation_tick();
    ASSERT (SELECT status FROM checkin_requests WHERE id = v_req) = 'missed', 'closed once settled';
END $$;

-- One report per request; server-side only; goes with its request.
DO $$
DECLARE v_req UUID := pg_temp.add_request(); r TEXT; v_dup BOOLEAN := FALSE;
BEGIN
    SET LOCAL ROLE service_role;
    INSERT INTO unreached_requests (checkin_request_id) VALUES (v_req);
    BEGIN
        INSERT INTO unreached_requests (checkin_request_id) VALUES (v_req);
    EXCEPTION WHEN unique_violation THEN v_dup := TRUE;
    END;
    RESET ROLE;
    ASSERT v_dup, 'second report refused';
    ASSERT (SELECT relrowsecurity FROM pg_class WHERE oid = 'unreached_requests'::regclass), 'RLS on';
    FOREACH r IN ARRAY ARRAY['anon', 'authenticated'] LOOP
        ASSERT NOT has_table_privilege(r, 'unreached_requests', 'SELECT, INSERT, UPDATE, DELETE'), r || ' table access';
        ASSERT NOT has_function_privilege(r, 'retry_undelivered_notifications()', 'EXECUTE'), r || ' retry';
    END LOOP;
    ASSERT (SELECT schedule = '*/2 * * * *' FROM cron.job WHERE jobname = 'retry-undelivered-notifications'), 'still scheduled';
    DELETE FROM checkin_requests WHERE id = v_req;
    ASSERT NOT EXISTS (SELECT 1 FROM unreached_requests), 'cascade';
END $$;
