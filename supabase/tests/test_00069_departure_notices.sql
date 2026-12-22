-- TOP-026: deleting an account tells the family's owner, and leaves nothing behind
-- that could alert anyone later.

CREATE FUNCTION pg_temp.person(p_name TEXT DEFAULT 'Test') RETURNS UUID LANGUAGE plpgsql AS $$
DECLARE v UUID := gen_random_uuid();
BEGIN
    INSERT INTO auth.users (id, email) VALUES (v, v || '@example.test');
    UPDATE users SET display_name = p_name WHERE id = v;
    RETURN v;
END $$;
CREATE FUNCTION pg_temp.family(p_owner UUID) RETURNS UUID LANGUAGE plpgsql AS $$
DECLARE v UUID;
BEGIN
    INSERT INTO families (name, owner_id, max_receivers, max_viewers) VALUES ('Test', p_owner, 3, 3) RETURNING id INTO v;
    INSERT INTO family_members (family_id, user_id, role, status) VALUES (v, p_owner, 'owner', 'active');
    RETURN v;
END $$;
CREATE FUNCTION pg_temp.joins(p_family UUID, p_user UUID, p_role user_role, p_status TEXT DEFAULT 'active') RETURNS UUID LANGUAGE plpgsql AS $$
DECLARE v UUID;
BEGIN
    EXECUTE format('INSERT INTO family_members (family_id, user_id, role, status) VALUES (%L, %L, %L, %L) RETURNING id',
                   p_family, p_user, p_role, p_status) INTO v;
    IF p_role = 'receiver' THEN
        INSERT INTO receiver_settings (family_member_id) VALUES (v) ON CONFLICT DO NOTHING;
    END IF;
    RETURN v;
END $$;
-- An open request, already escalating.
CREATE FUNCTION pg_temp.open_request(p_family UUID, p_receiver UUID, p_by UUID) RETURNS UUID LANGUAGE plpgsql AS $$
DECLARE v UUID;
BEGIN
    INSERT INTO checkin_requests (family_id, receiver_id, requested_by, escalation_step, next_escalation_at)
    VALUES (p_family, p_receiver, p_by, 1, NOW() - INTERVAL '1 minute') RETURNING id INTO v;
    RETURN v;
END $$;
-- As the apps do it. Returns the first column, or the message.
CREATE FUNCTION pg_temp.deletes_account(p_user UUID, p_target UUID DEFAULT NULL) RETURNS TEXT LANGUAGE plpgsql AS $$
DECLARE v TEXT;
BEGIN
    PERFORM set_config('request.jwt.claim.sub', p_user::text, TRUE);
    SET LOCAL ROLE authenticated;
    BEGIN
        EXECUTE format('SELECT delete_user_account(p_user_id => %L)', COALESCE(p_target, p_user)) INTO v;
    EXCEPTION WHEN OTHERS THEN v := SQLERRM;
    END;
    RESET ROLE;
    PERFORM set_config('request.jwt.claim.sub', '', TRUE);
    RETURN v;
END $$;
CREATE FUNCTION pg_temp.posts(p_notice UUID) RETURNS BIGINT LANGUAGE sql AS
$$ SELECT COUNT(*) FROM net.sent WHERE url = 'http://edge.test/member-left' AND body = jsonb_build_object('notice_id', p_notice) $$;

-- A receiver leaves in the middle of an escalation.
DO $$
DECLARE
    v_owner UUID := pg_temp.person('Sam'); v_family UUID := pg_temp.family(v_owner); v_mom UUID := pg_temp.person('Mom');
    v_member UUID := pg_temp.joins(v_family, v_mom, 'receiver'); v_request UUID; v_notice departure_notices; v JSONB; n BIGINT;
BEGIN
    UPDATE receiver_settings SET sms_escalation_enabled = TRUE WHERE family_member_id = v_member;
    INSERT INTO push_tokens (user_id, token, platform) VALUES (v_mom, 'mom-phone', 'ios'), (v_owner, 'owner-phone', 'ios');
    INSERT INTO live_activity_push_tokens (owner_id, receiver_id, family_id, push_token) VALUES (v_owner, v_mom, v_family, 'timer');
    INSERT INTO live_activity_push_tokens (owner_id, receiver_id, family_id, push_token, is_active)
        VALUES (v_owner, v_mom, v_family, 'old-timer', FALSE);
    v_request := pg_temp.open_request(v_family, v_mom, v_owner);
    PERFORM enqueue_dispatch('/escalation-tick', v_request, '{}');
    INSERT INTO alerts (family_id, receiver_id, type, title, message) VALUES (v_family, v_mom, 'missed_checkin', 'x', 'x');

    -- Nobody else can do it for them, and then nobody is told.
    ASSERT pg_temp.deletes_account(v_owner, v_mom) = 'Unauthorized';
    ASSERT NOT EXISTS (SELECT 1 FROM departure_notices);

    ASSERT pg_temp.deletes_account(v_mom) = 'true';
    ASSERT NOT EXISTS (SELECT 1 FROM auth.users WHERE id = v_mom) AND NOT EXISTS (SELECT 1 FROM users WHERE id = v_mom);
    ASSERT NOT EXISTS (SELECT 1 FROM checkin_requests WHERE id = v_request);
    ASSERT NOT EXISTS (SELECT 1 FROM dispatch_outbox WHERE checkin_request_id = v_request), 'nothing left to resend';
    ASSERT NOT EXISTS (SELECT 1 FROM alerts WHERE receiver_id = v_mom);
    ASSERT EXISTS (SELECT 1 FROM families WHERE id = v_family) AND EXISTS (SELECT 1 FROM push_tokens WHERE user_id = v_owner);

    SELECT * INTO STRICT v_notice FROM departure_notices WHERE family_id = v_family;
    ASSERT v_notice.name = 'Mom' AND v_notice.role = 'receiver' AND v_notice.sms_enabled
        AND v_notice.live_activity_tokens = '{timer}', v_notice::text;
    ASSERT pg_temp.posts(v_notice.id) = 1, 'sent by the delete itself';
    ASSERT (SELECT COUNT(*) FROM net.sent WHERE body::text LIKE '%Mom%') = 0, 'the queue does not hold the name';

    -- Neither job has anything left to say about them.
    SELECT COUNT(*) INTO n FROM net.sent;
    PERFORM escalation_tick(); PERFORM dispatch_scheduled_checkins(); PERFORM sweep_dispatch_outbox();
    ASSERT (SELECT COUNT(*) FROM net.sent) = n;

    -- A repeat, when the app never got the answer.
    ASSERT pg_temp.deletes_account(v_mom) = 'true';
    ASSERT (SELECT COUNT(*) FROM departure_notices WHERE family_id = v_family) = 1;

    v := claim_departure_notice(v_notice.id);
    ASSERT v = jsonb_build_object('status', 'send', 'owner_id', v_owner, 'name', 'Mom', 'role', 'receiver', 'solo', FALSE,
                                  'sms_enabled', TRUE, 'live_activity_tokens', '["timer"]'::jsonb), v::text;
    ASSERT claim_departure_notice(v_notice.id) = '{"status": "busy"}', 'one attempt at a time';
    DELETE FROM departure_notices WHERE id = v_notice.id;
    ASSERT claim_departure_notice(v_notice.id) = '{"status": "gone"}';
END $$;

-- A viewer, who owns a family of their own as well and was once removed from a third.
DO $$
DECLARE
    v_owner UUID := pg_temp.person('Sam'); v_family UUID := pg_temp.family(v_owner);
    v_other UUID := pg_temp.family(pg_temp.person('Kim')); v_jo UUID := pg_temp.person('Jo'); v_own UUID := pg_temp.family(v_jo);
    v_dad UUID := pg_temp.person('Dad'); v_request UUID;
BEGIN
    PERFORM pg_temp.joins(v_family, v_jo, 'viewer');
    PERFORM pg_temp.joins(v_other, v_jo, 'viewer', 'deactivated');
    PERFORM pg_temp.joins(v_family, v_dad, 'receiver');
    -- Jo owned this family when Dad was asked, and handed it over since.
    v_request := pg_temp.open_request(v_family, v_dad, v_jo);

    ASSERT pg_temp.deletes_account(v_jo) = 'true';
    ASSERT (SELECT array_agg(family_id) FROM departure_notices WHERE name = 'Jo') = ARRAY[v_family],
        'not the family they had left, nor their own';
    ASSERT (SELECT role = 'viewer' AND NOT sms_enabled AND live_activity_tokens = '{}' FROM departure_notices WHERE name = 'Jo');
    ASSERT NOT EXISTS (SELECT 1 FROM families WHERE id = v_own);
    ASSERT (SELECT requested_by = v_owner AND status = 'pending' AND next_escalation_at IS NOT NULL
            FROM checkin_requests WHERE id = v_request), 'Dad''s open check-in goes on';

    -- The family goes to someone else before the notice does.
    UPDATE families SET owner_id = v_dad WHERE id = v_family;
    ASSERT (SELECT claim_departure_notice(id)->>'owner_id' FROM departure_notices WHERE name = 'Jo') = v_dad::text;
END $$;

-- Someone who checks in for themselves: their friend leaves, then they do.
DO $$
DECLARE
    v_owner UUID := pg_temp.person('Sam'); v_family UUID := pg_temp.family(v_owner); v_ann UUID := pg_temp.person('Ann');
    v_bob UUID := pg_temp.person('Bob');
BEGIN
    PERFORM pg_temp.joins(v_family, v_ann, 'viewer');
    PERFORM pg_temp.joins(v_family, v_bob, 'viewer');
    PERFORM set_config('request.jwt.claim.sub', v_owner::text, TRUE);
    PERFORM set_family_mode(v_family, 'solo', '09:00', 'America/New_York');
    PERFORM set_config('request.jwt.claim.sub', '', TRUE);

    ASSERT pg_temp.deletes_account(v_ann) = 'true';
    ASSERT (SELECT claim_departure_notice(id)->>'solo' FROM departure_notices WHERE name = 'Ann') = 'true';

    PERFORM pg_temp.open_request(v_family, v_owner, v_owner);
    ASSERT pg_temp.deletes_account(v_owner) = 'true';
    ASSERT NOT EXISTS (SELECT 1 FROM families WHERE id = v_family) AND NOT EXISTS (SELECT 1 FROM checkin_requests WHERE receiver_id = v_owner);
    ASSERT NOT EXISTS (SELECT 1 FROM departure_notices WHERE family_id = v_family), 'nobody is left to be told about Ann';
    PERFORM escalation_tick();
    ASSERT NOT EXISTS (SELECT 1 FROM net.sent WHERE url LIKE '%/escalation-tick' AND body->>'family_id' = v_family::text),
        'no friend is alerted';
END $$;

-- Someone who checks in by text, and an owner who has such a receiver.
DO $$
DECLARE v_owner UUID; v_family UUID; v_mom UUID; v_phone TEXT; v_consent UUID; v_leaves TEXT;
BEGIN
    FOREACH v_leaves IN ARRAY ARRAY['receiver', 'owner'] LOOP
        v_phone := CASE v_leaves WHEN 'receiver' THEN '+15005550170' ELSE '+15005550171' END;
        v_owner := pg_temp.person('Sam'); v_family := pg_temp.family(v_owner);
        v_consent := (request_text_receiver(v_family, v_owner, v_phone, 'Mom', '08:00', 'UTC')->>'consent_id')::uuid;
        INSERT INTO auth.users (phone, raw_app_meta_data) VALUES (ltrim(v_phone, '+'), '{"created_for": "text_checkins"}')
            RETURNING id INTO v_mom;
        ASSERT accept_text_consent(v_consent, v_mom, 'Yes')->>'status' = 'joined';
        PERFORM pg_temp.open_request(v_family, v_mom, v_owner);

        ASSERT pg_temp.deletes_account(CASE v_leaves WHEN 'receiver' THEN v_mom ELSE v_owner END) = 'true', v_leaves;
        ASSERT NOT EXISTS (SELECT 1 FROM checkin_requests WHERE receiver_id = v_mom), v_leaves;
        ASSERT NOT EXISTS (SELECT 1 FROM sms_consents WHERE phone = v_phone), v_leaves;
        ASSERT text_context(v_phone)->'families' = '[]', v_leaves;
        ASSERT (SELECT COUNT(*) FROM departure_notices WHERE family_id = v_family)
            = CASE v_leaves WHEN 'receiver' THEN 1 ELSE 0 END, v_leaves;
    END LOOP;
END $$;

-- A dispatcher that is not set up does not keep the account. The job sends it later,
-- further and further apart, and forgets the name after 3 days.
DO $$
DECLARE v_family UUID := pg_temp.family(pg_temp.person('Sam')); v_mom UUID := pg_temp.person('Late'); v_id UUID;
BEGIN
    PERFORM pg_temp.joins(v_family, v_mom, 'receiver');
    ALTER FUNCTION post_dispatch(TEXT, JSONB) RENAME TO post_dispatch_away;
    ASSERT pg_temp.deletes_account(v_mom) = 'true';
    ALTER FUNCTION post_dispatch_away(TEXT, JSONB) RENAME TO post_dispatch;
    SELECT id INTO STRICT v_id FROM departure_notices WHERE name = 'Late';
    ASSERT pg_temp.posts(v_id) = 0;

    PERFORM retry_departure_notices();
    ASSERT pg_temp.posts(v_id) = 0, 'the first attempt may still be on its way';
    UPDATE departure_notices SET created_at = NOW() - INTERVAL '5 minutes' WHERE id = v_id;
    PERFORM retry_departure_notices();
    ASSERT pg_temp.posts(v_id) = 1;
    UPDATE departure_notices SET created_at = NOW() - INTERVAL '8 hours', last_attempt_at = NOW() - INTERVAL '1 hour' WHERE id = v_id;
    PERFORM retry_departure_notices();
    ASSERT pg_temp.posts(v_id) = 1, 'too soon';
    UPDATE departure_notices SET last_attempt_at = NOW() - INTERVAL '3 hours' WHERE id = v_id;
    PERFORM retry_departure_notices();
    ASSERT pg_temp.posts(v_id) = 2;
    ASSERT claim_departure_notice(v_id)->>'status' = 'send';
    UPDATE departure_notices SET created_at = NOW() - INTERVAL '73 hours' WHERE id = v_id;
    PERFORM retry_departure_notices();
    ASSERT NOT EXISTS (SELECT 1 FROM departure_notices WHERE id = v_id);
    ASSERT EXISTS (SELECT 1 FROM cron.job WHERE jobname = 'retry-departure-notices');
END $$;

-- The job itself without a dispatcher: the name still goes after 3 days.
DO $$
DECLARE v_family UUID := pg_temp.family(pg_temp.person('Sam')); v_old UUID; v_due UUID;
BEGIN
    INSERT INTO departure_notices (family_id, name, role, created_at) VALUES (v_family, 'Old', 'viewer', NOW() - INTERVAL '73 hours')
        RETURNING id INTO v_old;
    INSERT INTO departure_notices (family_id, name, role, created_at) VALUES (v_family, 'Due', 'viewer', NOW() - INTERVAL '1 hour')
        RETURNING id INTO v_due;
    ALTER FUNCTION post_dispatch(TEXT, JSONB) RENAME TO post_dispatch_away;
    PERFORM retry_departure_notices();
    ALTER FUNCTION post_dispatch_away(TEXT, JSONB) RENAME TO post_dispatch;
    ASSERT NOT EXISTS (SELECT 1 FROM departure_notices WHERE id = v_old), 'the name outlived its 3 days';
    ASSERT EXISTS (SELECT 1 FROM departure_notices WHERE id = v_due), 'still due';
END $$;

-- No app can read who left, or send a notice.
DO $$
DECLARE r TEXT;
BEGIN
    FOREACH r IN ARRAY ARRAY['anon', 'authenticated'] LOOP
        ASSERT NOT has_table_privilege(r, 'departure_notices', 'SELECT, INSERT, UPDATE, DELETE'), r;
        ASSERT NOT has_function_privilege(r, 'claim_departure_notice(uuid)', 'EXECUTE'), r;
        ASSERT NOT has_function_privilege(r, 'retry_departure_notices()', 'EXECUTE'), r;
    END LOOP;
END $$;
