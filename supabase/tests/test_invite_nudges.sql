-- TOP-013: an invite nobody used is reminded about once per stage, by day only.
-- NOW() is fixed for the whole transaction, so an invite gets older by moving its
-- created_at back, and a person's hour is set by choosing their time zone.

CREATE FUNCTION pg_temp.zone_at(p_hour INT) RETURNS TEXT LANGUAGE sql AS $$
    SELECT 'Etc/GMT' || CASE WHEN o > 0 THEN '-' || o WHEN o < 0 THEN '+' || -o ELSE '' END
    FROM (SELECT (p_hour - EXTRACT(HOUR FROM NOW() AT TIME ZONE 'UTC')::int + 36) % 24 - 12 AS o) x $$;
CREATE FUNCTION pg_temp.person(p_hour INT DEFAULT 12, p_phone TEXT DEFAULT NULL) RETURNS UUID LANGUAGE plpgsql AS $$
DECLARE v UUID := gen_random_uuid();
BEGIN
    INSERT INTO auth.users (id, email, phone) VALUES (v, v || '@example.test', p_phone);
    UPDATE users SET timezone = pg_temp.zone_at(p_hour), display_name = 'Sam' WHERE id = v;
    RETURN v;
END $$;
CREATE FUNCTION pg_temp.family(p_hour INT DEFAULT 12, p_max INT DEFAULT 1) RETURNS UUID LANGUAGE plpgsql AS $$
DECLARE v UUID; v_owner UUID := pg_temp.person(p_hour);
BEGIN
    INSERT INTO families (name, owner_id, max_viewers) VALUES ('Test', v_owner, 3) RETURNING id INTO v;
    UPDATE families SET max_receivers = p_max WHERE id = v;
    INSERT INTO family_members (family_id, user_id, role, status) VALUES (v, v_owner, 'owner', 'active');
    RETURN v;
END $$;
CREATE SEQUENCE pg_temp.n;
CREATE FUNCTION pg_temp.invite(p_family UUID, p_age INTERVAL, p_phone TEXT DEFAULT NULL, p_role user_role DEFAULT 'receiver')
RETURNS UUID LANGUAGE sql AS $$
    INSERT INTO invite_tokens (family_id, role, phone, name, token, pairing_code, created_at, expires_at)
    VALUES (p_family, p_role, COALESCE(p_phone, '+1555' || (2000000 + nextval('pg_temp.n'))), 'Dad',
            'tok-' || gen_random_uuid(), (200000 + nextval('pg_temp.n'))::text,
            NOW() - p_age, NOW() - p_age + INTERVAL '7 days')
    RETURNING id $$;
CREATE FUNCTION pg_temp.age(p_invite UUID, p_age INTERVAL) RETURNS VOID LANGUAGE sql AS
$$ UPDATE invite_tokens SET created_at = NOW() - p_age WHERE id = p_invite $$;
-- Runs the job and returns the stages now posted for an invite, e.g. '24,72'.
CREATE FUNCTION pg_temp.run(p_invite UUID) RETURNS TEXT LANGUAGE plpgsql AS $$
BEGIN
    PERFORM enqueue_invite_nudges();
    RETURN (SELECT COALESCE(string_agg(n.body->>'stage', ',' ORDER BY n.id), '') FROM net.sent n
            WHERE n.url = 'http://edge.test/invite-nudge' AND n.body->>'invite_id' = p_invite::text);
END $$;
CREATE FUNCTION pg_temp.is(p_label TEXT, p_got TEXT, p_want TEXT) RETURNS VOID LANGUAGE plpgsql AS $$
BEGIN
    IF p_got IS DISTINCT FROM p_want THEN
        RAISE EXCEPTION '%: expected %, got %', p_label, p_want, p_got;
    END IF;
END $$;
CREATE FUNCTION pg_temp.start(p_invite UUID, p_stage INT) RETURNS TEXT LANGUAGE sql AS $$
    SELECT CASE WHEN r->>'send' = 'true' THEN 'send' ELSE r->>'reason' END
    FROM start_invite_nudge(p_invite, p_stage) r $$;

-- Quiet hours are 9pm to 9am, in the zone given, across a clock change.
DO $$
DECLARE r RECORD;
BEGIN
    FOR r IN SELECT * FROM (VALUES
        ('2026-01-15 13:59:59+00'::timestamptz, 'America/New_York', TRUE),   -- 08:59:59
        ('2026-01-15 14:00+00', 'America/New_York', FALSE),                  -- 09:00
        ('2026-01-16 01:59:59+00', 'America/New_York', FALSE),               -- 20:59:59
        ('2026-01-16 02:00+00', 'America/New_York', TRUE),                   -- 21:00
        ('2026-01-16 05:00+00', 'America/New_York', TRUE),                   -- midnight
        ('2026-07-15 13:00+00', 'America/New_York', FALSE),                  -- 09:00, summer time
        ('2026-07-15 12:59+00', 'America/New_York', TRUE),
        ('2026-01-15 03:30+00', 'Asia/Kolkata', FALSE),                      -- 09:00
        ('2026-01-15 03:29+00', 'Asia/Kolkata', TRUE),
        ('2026-01-15 14:00+00', 'Not/AZone', FALSE),
        ('2026-01-15 13:00+00', NULL, TRUE)) t(at, tz, quiet)
    LOOP
        ASSERT is_nudge_quiet_time(r.tz, r.at) = r.quiet, format('%s in %s', r.at, r.tz);
    END LOOP;
END $$;

-- Each stage once, however often the job runs.
DO $$
DECLARE v UUID := pg_temp.invite(pg_temp.family(), '23 hours 59 minutes'); o dispatch_outbox;
BEGIN
    PERFORM pg_temp.is('before 24 hours', pg_temp.run(v), '');
    PERFORM pg_temp.age(v, '24 hours');
    PERFORM pg_temp.is('24 hours', pg_temp.run(v), '24');
    PERFORM pg_temp.is('24 hours, replayed', pg_temp.run(v), '24');
    PERFORM pg_temp.age(v, '47 hours');
    PERFORM pg_temp.is('47 hours', pg_temp.run(v), '24');
    PERFORM pg_temp.age(v, '48 hours');
    PERFORM pg_temp.is('48 hours', pg_temp.run(v), '24,48');
    PERFORM pg_temp.is('48 hours, replayed', pg_temp.run(v), '24,48');
    PERFORM pg_temp.age(v, '72 hours');
    PERFORM pg_temp.is('72 hours', pg_temp.run(v), '24,48,72');
    PERFORM pg_temp.is('72 hours, replayed', pg_temp.run(v), '24,48,72');
    PERFORM pg_temp.age(v, '97 hours');
    PERFORM pg_temp.is('after the last stage', pg_temp.run(v), '24,48,72');

    SELECT * INTO STRICT o FROM dispatch_outbox WHERE invite_id = v AND body->>'stage' = '24';
    ASSERT o.path = '/invite-nudge' AND o.checkin_request_id IS NULL
       AND o.body = jsonb_build_object('invite_id', v, 'stage', 24), o.body::text;
    ASSERT (SELECT headers->>'Authorization' = 'Bearer test-key' FROM net.sent WHERE id = o.net_request_id), 'service role';
    -- An invite already old when this ships is left alone.
    PERFORM pg_temp.is('old invite', pg_temp.run(pg_temp.invite(pg_temp.family(), '5 days')), '');
END $$;

-- Starting a stage: what to send, and an invite that works for another week.
DO $$
DECLARE v_family UUID := pg_temp.family(); v UUID := pg_temp.invite(v_family, '24 hours'); r JSONB; i invite_tokens; before invite_tokens;
BEGIN
    SELECT * INTO before FROM invite_tokens WHERE id = v;
    PERFORM pg_temp.is('nobody scheduled it', pg_temp.start(v, 24), 'not_scheduled');
    PERFORM pg_temp.run(v);
    r := start_invite_nudge(v, 24);
    SELECT * INTO i FROM invite_tokens WHERE id = v;
    ASSERT i.expires_at = NOW() + INTERVAL '7 days' AND before.expires_at < i.expires_at, 'fresh for a week';
    ASSERT i.token = before.token AND i.pairing_code = before.pairing_code, 'the link already sent still works';
    ASSERT r = jsonb_build_object('send', TRUE, 'owner_id', (SELECT owner_id FROM families WHERE id = v_family),
        'owner_name', 'Sam', 'receiver_name', 'Dad', 'phone', NULL, 'token', i.token,
        'pairing_code', i.pairing_code, 'push_sent', FALSE, 'text_id', NULL), r::text;
    UPDATE invite_nudges SET push_sent_at = NOW() WHERE invite_id = v AND stage = 24;
    ASSERT (start_invite_nudge(v, 24)->>'push_sent')::boolean, 'a replay knows the push went out';
    -- Nowhere new holds the link or the code.
    ASSERT NOT EXISTS (SELECT 1 FROM dispatch_outbox o WHERE o::text LIKE '%' || i.token || '%' OR o.body::text LIKE '%' || i.pairing_code || '%');
    ASSERT NOT EXISTS (SELECT 1 FROM net.sent s WHERE s::text LIKE '%' || i.token || '%');
    -- And it can be redeemed.
    ASSERT redeem_invite(v, pg_temp.person())->>'status' = 'joined', 'fresh invite works';
END $$;

-- Joined, cancelled or impossible: no post, and nothing sent by a retry of an
-- earlier one.
DO $$
DECLARE v_family UUID; v UUID; v_user UUID; v_case TEXT;
BEGIN
    FOREACH v_case IN ARRAY ARRAY['none', 'redeemed', 'joined by phone', 'joined then left us', 'cancelled', 'cancelled by a fast clock', 'full', 'solo', 'lapsed'] LOOP
        v_family := pg_temp.family(12, 2);
        v := pg_temp.invite(v_family, '24 hours', '+1 (555) 010-0001');
        PERFORM pg_temp.is(v_case || ', before', pg_temp.run(v), '24');
        CASE v_case
            WHEN 'none' THEN NULL;
            WHEN 'redeemed' THEN PERFORM redeem_invite(v, pg_temp.person());
            WHEN 'joined by phone' THEN
                INSERT INTO family_members (family_id, user_id, role, status)
                VALUES (v_family, pg_temp.person(12, '15550100001'), 'receiver', 'active');
            WHEN 'joined then left us' THEN
                v_user := pg_temp.person();
                PERFORM redeem_invite(v, v_user);
                DELETE FROM auth.users WHERE id = v_user;
                ASSERT (SELECT used_by IS NULL FROM invite_tokens WHERE id = v), 'no trace of the user';
            WHEN 'cancelled' THEN UPDATE invite_tokens SET expires_at = NOW() WHERE id = v;
            -- The iPhone app cancels with the phone's own clock, and a re-send
            -- with the server's: either can be ahead of the database.
            WHEN 'cancelled by a fast clock' THEN UPDATE invite_tokens SET expires_at = NOW() + INTERVAL '10 minutes' WHERE id = v;
            WHEN 'full' THEN
                INSERT INTO family_members (family_id, user_id, role, status)
                SELECT v_family, pg_temp.person(), 'receiver', 'active' FROM generate_series(1, 2);
            WHEN 'solo' THEN UPDATE families SET mode = 'solo' WHERE id = v_family;
            WHEN 'lapsed' THEN UPDATE families SET subscription_status = 'expired' WHERE id = v_family;
        END CASE;
        PERFORM pg_temp.is(v_case || ', retry', pg_temp.start(v, 24), CASE v_case WHEN 'none' THEN 'send' ELSE 'not_waiting' END);
        ASSERT v_case NOT LIKE 'cancelled%' OR (SELECT expires_at <= NOW() + INTERVAL '10 minutes' FROM invite_tokens WHERE id = v), 'a cancelled invite is not revived';
        PERFORM pg_temp.age(v, '48 hours');
        PERFORM pg_temp.is(v_case || ', 48 hours', pg_temp.run(v), CASE v_case WHEN 'none' THEN '24,48' ELSE '24' END);
        PERFORM pg_temp.is(v_case || ', text', pg_temp.start(v, 48), CASE v_case WHEN 'none' THEN 'send' ELSE 'not_waiting' END);
        PERFORM pg_temp.age(v, '72 hours');
        PERFORM pg_temp.is(v_case || ', 72 hours', pg_temp.run(v), CASE v_case WHEN 'none' THEN '24,48,72' ELSE '24' END);
    END LOOP;
    v := pg_temp.invite(pg_temp.family(), '24 hours', NULL, 'viewer');
    PERFORM pg_temp.is('viewer invite', pg_temp.run(v), '');
    PERFORM pg_temp.is('viewer invite, direct', pg_temp.start(v, 24), 'not_waiting');
    PERFORM pg_temp.is('no such invite', pg_temp.start(gen_random_uuid(), 24), 'not_waiting');
END $$;

-- Quiet hours delay a stage. The owner's zone counts for the owner; the
-- receiver's for the text when they have an account, else the owner's.
DO $$
DECLARE v UUID; v_owner UUID; r RECORD;
BEGIN
    FOR r IN SELECT * FROM (VALUES (8, ''), (9, '24'), (20, '24'), (21, ''), (0, '')) t(hour, want) LOOP
        PERFORM pg_temp.is(format('owner at %s', r.hour),
            pg_temp.run(pg_temp.invite(pg_temp.family(r.hour), '24 hours')), r.want);
    END LOOP;

    v := pg_temp.invite(pg_temp.family(22), '24 hours');
    SELECT f.owner_id INTO v_owner FROM families f JOIN invite_tokens i ON i.family_id = f.id WHERE i.id = v;
    PERFORM pg_temp.is('10pm', pg_temp.run(v), '');
    PERFORM pg_temp.age(v, '35 hours');
    UPDATE users SET timezone = pg_temp.zone_at(9) WHERE id = v_owner;
    PERFORM pg_temp.is('the next morning', pg_temp.run(v), '24');

    -- A retry that arrives after 9pm is not sent, and the stage is owed again.
    UPDATE users SET timezone = pg_temp.zone_at(21) WHERE id = v_owner;
    PERFORM pg_temp.is('late retry', pg_temp.start(v, 24), 'quiet_hours');
    PERFORM pg_temp.is('still night', pg_temp.run(v), '24');
    UPDATE users SET timezone = pg_temp.zone_at(9) WHERE id = v_owner;
    PERFORM pg_temp.is('morning after a late retry', pg_temp.run(v), '24,24');
    -- Unless the push already went out.
    UPDATE invite_nudges SET push_sent_at = NOW() WHERE invite_id = v;
    UPDATE users SET timezone = pg_temp.zone_at(21) WHERE id = v_owner;
    PERFORM pg_temp.is('late retry for the email', pg_temp.start(v, 24), 'quiet_hours');
    UPDATE users SET timezone = pg_temp.zone_at(9) WHERE id = v_owner;
    PERFORM pg_temp.is('not pushed twice', pg_temp.run(v), '24,24');

    PERFORM pg_temp.is('text, owner asleep, receiver unknown', pg_temp.run(pg_temp.invite(pg_temp.family(3), '48 hours', '+15550100010')), '');
    PERFORM pg_temp.is('text, owner awake, receiver unknown', pg_temp.run(pg_temp.invite(pg_temp.family(12), '48 hours', '+15550100010')), '48');
    PERFORM pg_temp.person(3, '15550100011');
    PERFORM pg_temp.is('text, receiver asleep', pg_temp.run(pg_temp.invite(pg_temp.family(12), '48 hours', '+15550100011')), '');
    PERFORM pg_temp.person(12, '15550100012');
    PERFORM pg_temp.is('text, receiver awake', pg_temp.run(pg_temp.invite(pg_temp.family(3), '48 hours', '+15550100012')), '48');
    PERFORM pg_temp.is('owner nudge ignores the receiver zone', pg_temp.run(pg_temp.invite(pg_temp.family(12), '72 hours', '+15550100011')), '72');
END $$;

-- One text per number: not on a replay, not for a second invite, not after the
-- first invite is gone, not from another family, and not after STOP.
DO $$
DECLARE v_family UUID := pg_temp.family(12, 5); v UUID; w UUID; r JSONB; v_user UUID;
BEGIN
    v := pg_temp.invite(v_family, '48 hours', '+1 555 010 0020');
    PERFORM pg_temp.run(v);
    r := start_invite_nudge(v, 48);
    ASSERT r->>'send' = 'true' AND r->>'phone' = '+1 555 010 0020' AND r->>'text_id' IS NOT NULL, r::text;
    ASSERT (SELECT outcome FROM invite_reminder_texts WHERE id = (r->>'text_id')::uuid) = 'sending';
    ASSERT NOT EXISTS (SELECT 1 FROM invite_reminder_texts t WHERE t::text LIKE '%0100020%'), 'number not stored';
    PERFORM pg_temp.is('text replayed', pg_temp.start(v, 48), 'already_texted');

    DELETE FROM invite_tokens WHERE id = v;
    w := pg_temp.invite(v_family, '48 hours', '(555) 010-0020');
    PERFORM pg_temp.is('second invite is posted', pg_temp.run(w), '48');
    PERFORM pg_temp.is('second invite, same number', pg_temp.start(w, 48), 'already_texted');
    w := pg_temp.invite(pg_temp.family(), '48 hours', '15550100020');
    PERFORM pg_temp.run(w);
    PERFORM pg_temp.is('another family, same number', pg_temp.start(w, 48), 'already_texted');

    UPDATE invite_reminder_texts SET outcome = 'opted_out' WHERE id = (r->>'text_id')::uuid;
    PERFORM pg_temp.is('Twilio said STOP', pg_temp.start(w, 48), 'opted_out');

    -- STOP seen on an alert text to the same number.
    v_user := pg_temp.person();
    UPDATE users SET phone = '+15550100021' WHERE id = v_user;
    INSERT INTO notification_log (user_id, type, status, error_message)
    VALUES (v_user, 'viewer_alert', 'failed', 'SMS failed: Attempt to send to unsubscribed recipient');
    w := pg_temp.invite(v_family, '48 hours', '5550100021');
    PERFORM pg_temp.run(w);
    PERFORM pg_temp.is('STOP on an alert', pg_temp.start(w, 48), 'opted_out');
    UPDATE notification_log SET error_message = 'SMS failed: Too Many Requests' WHERE user_id = v_user;
    PERFORM pg_temp.is('another failure is not STOP', pg_temp.start(w, 48), 'send');

    w := pg_temp.invite(v_family, '48 hours', '');
    PERFORM pg_temp.run(w);
    PERFORM pg_temp.is('no number', pg_temp.start(w, 48), 'already_texted');

    -- No more texts in a week than the plan has receivers.
    v_family := pg_temp.family(12, 1);
    v := pg_temp.invite(v_family, '48 hours'); w := pg_temp.invite(v_family, '48 hours');
    PERFORM enqueue_invite_nudges();
    PERFORM pg_temp.is('first number', pg_temp.start(v, 48), 'send');
    PERFORM pg_temp.is('second number', pg_temp.start(w, 48), 'family_limit');
END $$;

-- The outbox: a nudge is retried like a prompt, and one the server never took is
-- posted again by the hourly job.
DELETE FROM dispatch_outbox;
DO $$
DECLARE v UUID := pg_temp.invite(pg_temp.family(), '24 hours'); v_id BIGINT; h RECORD;
BEGIN
    PERFORM pg_temp.is('posted', pg_temp.run(v), '24');
    SELECT outbox_id INTO v_id FROM invite_nudges WHERE invite_id = v;
    INSERT INTO net._http_response (id, status_code) SELECT net_request_id, 503 FROM dispatch_outbox WHERE id = v_id;
    UPDATE dispatch_outbox SET last_sent_at = NOW() - INTERVAL '1 minute' WHERE id = v_id;
    PERFORM sweep_dispatch_outbox();
    ASSERT (SELECT status = 'sent' AND attempts = 2 FROM dispatch_outbox WHERE id = v_id), 'resent';
    PERFORM pg_temp.is('while retrying', pg_temp.run(v), '24,24');

    INSERT INTO net._http_response (id, status_code) SELECT net_request_id, 404 FROM dispatch_outbox WHERE id = v_id;
    PERFORM sweep_dispatch_outbox();
    ASSERT (SELECT status = 'rejected' FROM dispatch_outbox WHERE id = v_id), 'rejected';
    SELECT * INTO h FROM dispatch_health();
    ASSERT h.delivered = 0 AND h.undelivered = 0, 'not part of the check-in alarm';
    PERFORM pg_temp.is('server had no such route', pg_temp.run(v), '24,24,24');
    PERFORM pg_temp.is('and only once more', pg_temp.run(v), '24,24,24');

    SELECT outbox_id INTO v_id FROM invite_nudges WHERE invite_id = v;
    INSERT INTO net._http_response (id, status_code) SELECT net_request_id, 200 FROM dispatch_outbox WHERE id = v_id;
    PERFORM sweep_dispatch_outbox();
    PERFORM pg_temp.is('delivered', pg_temp.run(v), '24,24,24');
    SELECT * INTO h FROM dispatch_health();
    ASSERT h.delivered = 0, 'does not hide failed prompts either';

    BEGIN
        INSERT INTO dispatch_outbox (path, body, net_request_id) VALUES ('/x', '{}', 1);
        RAISE EXCEPTION 'row about nothing accepted';
    EXCEPTION WHEN check_violation THEN NULL;
    END;
    DELETE FROM invite_tokens WHERE id = v;
    ASSERT NOT EXISTS (SELECT 1 FROM dispatch_outbox) AND NOT EXISTS (SELECT 1 FROM invite_nudges WHERE invite_id = v), 'goes with the invite';
END $$;

-- One invite that fails does not stop the others.
DO $$
DECLARE bad UUID := pg_temp.invite(pg_temp.family(), '24 hours'); good UUID := pg_temp.invite(pg_temp.family(), '24 hours');
BEGIN
    EXECUTE format('ALTER TABLE invite_nudges ADD CONSTRAINT test_bad CHECK (invite_id <> %L) NOT VALID', bad);
    PERFORM pg_temp.is('good one', pg_temp.run(good), '24');
    PERFORM pg_temp.is('bad one', pg_temp.run(bad), '');
END $$;

-- Hourly, and closed to clients.
DO $$
DECLARE r TEXT; f TEXT;
BEGIN
    ASSERT (SELECT schedule = '7 * * * *' AND command = 'SELECT enqueue_invite_nudges()'
            FROM cron.job WHERE jobname = 'enqueue-invite-nudges'), 'scheduled';
    FOREACH r IN ARRAY ARRAY['anon', 'authenticated'] LOOP
        ASSERT NOT has_table_privilege(r, 'invite_nudges', 'SELECT, INSERT, UPDATE, DELETE'), r;
        ASSERT NOT has_table_privilege(r, 'invite_reminder_texts', 'SELECT, INSERT, UPDATE, DELETE'), r;
        FOREACH f IN ARRAY ARRAY['enqueue_invite_nudges()', 'start_invite_nudge(uuid, int)', 'invite_nudge_blocked(uuid, int)',
                                 'phone_opted_out_of_texts(text)', 'sweep_dispatch_outbox()', 'dispatch_health()'] LOOP
            ASSERT NOT has_function_privilege(r, f, 'EXECUTE'), r || ' ' || f;
        END LOOP;
    END LOOP;
    ASSERT has_function_privilege('service_role', 'start_invite_nudge(uuid, int)', 'EXECUTE');
    ASSERT has_table_privilege('service_role', 'invite_nudges', 'UPDATE')
       AND has_table_privilege('service_role', 'invite_reminder_texts', 'UPDATE'), 'server records outcomes';
    ASSERT (SELECT bool_and(relrowsecurity) FROM pg_class
            WHERE oid IN ('invite_nudges'::regclass, 'invite_reminder_texts'::regclass)), 'RLS on';
END $$;
