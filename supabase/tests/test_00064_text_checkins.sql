-- TOP-015: someone without the app checks in by text, once they have agreed to.

CREATE FUNCTION pg_temp.noon_zone() RETURNS TEXT LANGUAGE sql AS $$
    SELECT 'Etc/GMT' || CASE WHEN h > 12 THEN '+' || (h - 12) WHEN h < 12 THEN '-' || (12 - h) ELSE '' END
    FROM (SELECT EXTRACT(HOUR FROM NOW() AT TIME ZONE 'UTC')::int AS h) x $$;
CREATE FUNCTION pg_temp.now_local() RETURNS TIME LANGUAGE sql AS
$$ SELECT date_trunc('minute', NOW() AT TIME ZONE pg_temp.noon_zone())::time $$;
CREATE FUNCTION pg_temp.person() RETURNS UUID LANGUAGE plpgsql AS $$
DECLARE v UUID := gen_random_uuid();
BEGIN
    INSERT INTO auth.users (id, email) VALUES (v, v || '@example.test');
    UPDATE users SET timezone = pg_temp.noon_zone() WHERE id = v;
    RETURN v;
END $$;
CREATE FUNCTION pg_temp.family(p_owner UUID, p_seats INT DEFAULT 2) RETURNS UUID LANGUAGE plpgsql AS $$
DECLARE v UUID;
BEGIN
    INSERT INTO families (name, owner_id, max_receivers) VALUES ('Test', p_owner, p_seats) RETURNING id INTO v;
    INSERT INTO family_members (family_id, user_id, role, status) VALUES (v, p_owner, 'owner', 'active');
    RETURN v;
END $$;
-- As the edge function makes one through GoTrue.
CREATE FUNCTION pg_temp.text_account(p_phone TEXT) RETURNS UUID LANGUAGE plpgsql AS $$
DECLARE v UUID;
BEGIN
    INSERT INTO auth.users (phone, raw_app_meta_data) VALUES (ltrim(p_phone, '+'), '{"created_for": "text_checkins"}')
    RETURNING id INTO v;
    RETURN v;
END $$;
CREATE FUNCTION pg_temp.ask(p_family UUID, p_phone TEXT, p_time TIME DEFAULT '08:00') RETURNS TEXT LANGUAGE sql AS $$
    SELECT request_text_receiver(p_family, (SELECT owner_id FROM families WHERE id = p_family), p_phone, 'Mom',
                                 p_time, pg_temp.noon_zone())->>'status' $$;
CREATE FUNCTION pg_temp.consent(p_family UUID, p_phone TEXT) RETURNS sms_consents LANGUAGE sql AS
$$ SELECT * FROM sms_consents WHERE family_id = p_family AND phone = p_phone $$;
CREATE FUNCTION pg_temp.yes(p_family UUID, p_phone TEXT, p_user UUID) RETURNS TEXT LANGUAGE sql AS
$$ SELECT accept_text_consent((pg_temp.consent(p_family, p_phone)).id, p_user, 'Yes')->>'status' $$;
CREATE FUNCTION pg_temp.settings(p_family UUID, p_user UUID) RETURNS receiver_settings LANGUAGE sql AS $$
    SELECT rs.* FROM receiver_settings rs JOIN family_members m ON m.id = rs.family_member_id
    WHERE m.family_id = p_family AND m.user_id = p_user $$;
CREATE FUNCTION pg_temp.prompts(p_user UUID) RETURNS BIGINT LANGUAGE sql AS
$$ SELECT COUNT(*) FROM checkin_requests WHERE receiver_id = p_user $$;
CREATE FUNCTION pg_temp.as_user(p_user UUID, p_sql TEXT) RETURNS TEXT LANGUAGE plpgsql AS $$
DECLARE v_result TEXT := 'ok';
BEGIN
    PERFORM set_config('request.jwt.claim.sub', COALESCE(p_user::text, ''), TRUE);
    SET LOCAL ROLE authenticated;
    BEGIN
        EXECUTE p_sql;
    EXCEPTION WHEN OTHERS THEN
        v_result := SQLSTATE;
    END;
    RESET ROLE;
    PERFORM set_config('request.jwt.claim.sub', '', TRUE);
    RETURN v_result;
END $$;

-- Nobody who is here already is affected, and an app cannot switch anyone to texts.
DO $$
DECLARE
    v_owner UUID := pg_temp.person(); v_family UUID := pg_temp.family(v_owner);
    v_dad UUID := pg_temp.person(); v_member UUID; rs receiver_settings;
BEGIN
    INSERT INTO family_members (family_id, user_id, role, status) VALUES (v_family, v_dad, 'receiver', 'active')
    RETURNING id INTO v_member;
    ASSERT pg_temp.as_user(v_owner, format(
        'INSERT INTO receiver_settings (family_member_id, checkin_time, check_in_channel) VALUES (%L, %L, ''sms'')',
        v_member, pg_temp.now_local())) = 'ok';
    ASSERT pg_temp.as_user(v_owner, format(
        'UPDATE receiver_settings SET check_in_channel = ''sms'', grace_period_minutes = 45 WHERE family_member_id = %L',
        v_member)) = 'ok', 'an app that saves the whole row still can';
    rs := pg_temp.settings(v_family, v_dad);
    ASSERT rs.check_in_channel = 'app' AND rs.is_active AND rs.grace_period_minutes = 45;
    ASSERT text_channel_for(v_dad, v_family) IS NULL;
    PERFORM dispatch_scheduled_checkins();
    ASSERT pg_temp.prompts(v_dad) = 1, 'an app receiver is prompted as before';
END $$;

-- Asking: who may, and when there is room.
DO $$
DECLARE
    v_owner UUID := pg_temp.person(); v_family UUID := pg_temp.family(v_owner, 1);
    v_solo UUID := pg_temp.family(pg_temp.person());
    v_app UUID; v_full UUID := pg_temp.family(pg_temp.person(), 1);
BEGIN
    ASSERT request_text_receiver(v_family, pg_temp.person(), '+15005550101', 'Mom')->>'status' = 'forbidden';
    ASSERT request_text_receiver(v_family, NULL, '+15005550101', 'Mom')->>'status' = 'forbidden';
    ASSERT request_text_receiver(gen_random_uuid(), v_owner, '+15005550101', 'Mom')->>'status' = 'forbidden';
    ASSERT NOT EXISTS (SELECT 1 FROM sms_consents WHERE phone = '+15005550101');

    ASSERT pg_temp.ask(v_family, '+15005550101') = 'pending';
    ASSERT NOT EXISTS (SELECT 1 FROM family_members WHERE family_id = v_family AND role = 'receiver'),
        'no membership before they agree';
    ASSERT account_for_phone('+15005550101') IS NULL, 'and no account';
    ASSERT pg_temp.ask(v_family, '+15005550102') = 'limit_reached', 'the one they asked holds the seat';
    ASSERT pg_temp.ask(v_family, '+15005550101') = 'too_soon';
    UPDATE sms_consents SET consent_sent_at = NOW() - INTERVAL '2 hours' WHERE family_id = v_family;
    ASSERT pg_temp.ask(v_family, '+15005550101') = 'pending', 'asking the same person again is not another seat';
    UPDATE sms_consents SET consent_sent_at = NOW() - INTERVAL '2 hours', consent_send_count = 3 WHERE family_id = v_family;
    ASSERT pg_temp.ask(v_family, '+15005550101') = 'too_soon', 'three times a month';
    UPDATE sms_consents SET expires_at = NOW() WHERE family_id = v_family;
    ASSERT pg_temp.ask(v_family, '+15005550102') = 'pending', 'an unanswered one frees the seat';

    -- An app receiver takes the seat as well.
    v_app := pg_temp.person();
    INSERT INTO family_members (family_id, user_id, role, status) VALUES (v_full, v_app, 'receiver', 'active');
    ASSERT pg_temp.ask(v_full, '+15005550103') = 'limit_reached';
    UPDATE auth.users SET phone = '15005550104' WHERE id = v_app;
    ASSERT pg_temp.ask(v_full, '+15005550104') = 'already_member';

    UPDATE families SET mode = 'solo' WHERE id = v_solo;
    ASSERT pg_temp.ask(v_solo, '+15005550105') = 'solo_family';
    UPDATE families SET subscription_status = 'expired' WHERE id = v_full;
    ASSERT pg_temp.ask(v_full, '+15005550103') = 'subscription_inactive';
END $$;

-- One number cannot be asked by any number of families, nor one family ask everyone.
DO $$
DECLARE v_family UUID := pg_temp.family(pg_temp.person(), 100); i INT;
BEGIN
    FOR i IN 1..3 LOOP
        ASSERT pg_temp.ask(pg_temp.family(pg_temp.person()), '+15005550110') = 'pending';
    END LOOP;
    ASSERT pg_temp.ask(pg_temp.family(pg_temp.person()), '+15005550110') = 'too_soon';
    FOR i IN 1..5 LOOP
        ASSERT pg_temp.ask(v_family, '+1500555012' || i) = 'pending';
    END LOOP;
    ASSERT pg_temp.ask(v_family, '+15005550126') = 'too_soon';
END $$;

-- YES, then prompts. STOP, then nothing can bring them back but START.
DO $$
DECLARE
    v_phone TEXT := '+15005550130';
    v_owner UUID := pg_temp.person(); v_family UUID := pg_temp.family(v_owner);
    v_mom UUID; rs receiver_settings; v JSONB; c sms_consents; v_request UUID;
BEGIN
    ASSERT pg_temp.ask(v_family, v_phone, pg_temp.now_local()) = 'pending';
    PERFORM dispatch_scheduled_checkins();
    ASSERT text_context(v_phone)->'families'->0->>'status' = 'pending';
    v_mom := pg_temp.text_account(v_phone);
    ASSERT pg_temp.yes(v_family, v_phone, pg_temp.person()) = 'invalid', 'only the account that has the number';
    ASSERT pg_temp.yes(v_family, v_phone, v_mom) = 'joined';
    ASSERT pg_temp.yes(v_family, v_phone, v_mom) = 'joined', 'a repeat is the same answer';
    rs := pg_temp.settings(v_family, v_mom);
    ASSERT rs.check_in_channel = 'sms' AND rs.is_active AND rs.checkin_time = pg_temp.now_local()
        AND rs.timezone = pg_temp.noon_zone(), row_to_json(rs)::text;
    ASSERT (SELECT role = 'receiver' AND display_name = 'Mom' AND phone = v_phone AND timezone = pg_temp.noon_zone()
            FROM users WHERE id = v_mom);
    c := pg_temp.consent(v_family, v_phone);
    ASSERT c.status = 'active' AND c.consent_reply = 'Yes' AND c.consented_at IS NOT NULL;
    ASSERT (SELECT COUNT(*) FROM invite_tokens WHERE family_id = v_family AND used_by IS NULL) = 0;
    ASSERT pg_temp.ask(v_family, v_phone) = 'already_member';

    ASSERT undispatched_checkins() >= 1;
    PERFORM dispatch_scheduled_checkins();
    ASSERT pg_temp.prompts(v_mom) = 1;
    v := text_channel_for(v_mom, v_family);
    ASSERT v->>'phone' = v_phone AND (v->>'active')::boolean;
    v := text_context(v_phone)->'families'->0;
    SELECT id INTO v_request FROM checkin_requests WHERE receiver_id = v_mom;
    ASSERT v->'open_requests'->0->>'id' = v_request::text AND v->>'owner_id' = v_owner::text;

    -- STOP
    v := record_sms_opt_out(v_phone);
    ASSERT jsonb_array_length(v) = 1 AND v->0->>'family_id' = v_family::text;
    ASSERT is_sms_opted_out(v_phone);
    ASSERT NOT (pg_temp.settings(v_family, v_mom)).is_active;
    ASSERT NOT (text_channel_for(v_mom, v_family)->>'active')::boolean;
    ASSERT jsonb_array_length(record_sms_opt_out(v_phone)) = 1, 'until the owner has been told';
    UPDATE sms_consents SET owner_told_at = NOW() WHERE family_id = v_family;
    ASSERT record_sms_opt_out(v_phone) = '[]', 'and then once';
    ASSERT text_context(v_phone)->'families'->0->>'status' = 'stopped', 'a call for help still finds the family';

    -- The owner's app, and paying again, leave them off.
    ASSERT pg_temp.as_user(v_owner, format('UPDATE receiver_settings SET is_active = TRUE WHERE family_member_id = %L',
        c.family_member_id)) = 'ok';
    ASSERT NOT (pg_temp.settings(v_family, v_mom)).is_active;
    UPDATE receiver_settings SET deactivated_reason = 'subscription_expired' WHERE family_member_id = c.family_member_id;
    UPDATE families SET subscription_status = 'expired' WHERE id = v_family;
    UPDATE families SET subscription_status = 'active' WHERE id = v_family;
    ASSERT NOT (pg_temp.settings(v_family, v_mom)).is_active, 'nor does a renewal';
    DELETE FROM checkin_requests WHERE receiver_id = v_mom;
    PERFORM dispatch_scheduled_checkins();
    ASSERT pg_temp.prompts(v_mom) = 0;
    ASSERT pg_temp.ask(v_family, v_phone) = 'opted_out';

    -- START
    v := record_sms_opt_in(v_phone);
    ASSERT jsonb_array_length(v) = 1;
    ASSERT NOT is_sms_opted_out(v_phone);
    ASSERT (pg_temp.settings(v_family, v_mom)).is_active;
    PERFORM dispatch_scheduled_checkins();
    ASSERT pg_temp.prompts(v_mom) = 1;
    PERFORM record_sms_opt_out(v_phone);
    ASSERT is_sms_opted_out(v_phone), 'STOP works a second time';
END $$;

-- STOP while the subscription had lapsed: START brings them back.
DO $$
DECLARE v_phone TEXT := '+15005550131'; v_family UUID := pg_temp.family(pg_temp.person()); v_mom UUID;
BEGIN
    PERFORM pg_temp.ask(v_family, v_phone);
    v_mom := pg_temp.text_account(v_phone);
    PERFORM pg_temp.yes(v_family, v_phone, v_mom);
    UPDATE receiver_settings SET is_active = FALSE, deactivated_reason = 'subscription_expired'
    WHERE id = (pg_temp.settings(v_family, v_mom)).id;
    PERFORM record_sms_opt_out(v_phone);
    ASSERT (pg_temp.settings(v_family, v_mom)).deactivated_reason IS NULL;
    PERFORM record_sms_opt_in(v_phone);
    ASSERT (pg_temp.settings(v_family, v_mom)).is_active;
END $$;

-- A STOP the owner has not heard of is tried again for a day. START leaves a pause alone.
DO $$
DECLARE
    v_phone TEXT := '+15005550135'; v_family UUID := pg_temp.family(pg_temp.person()); v_mom UUID; v_posts BIGINT; v JSONB;
BEGIN
    PERFORM pg_temp.ask(v_family, v_phone);
    v_mom := pg_temp.text_account(v_phone);
    PERFORM pg_temp.yes(v_family, v_phone, v_mom);
    UPDATE receiver_settings SET is_active = FALSE WHERE id = (pg_temp.settings(v_family, v_mom)).id;
    UPDATE sms_consents SET owner_told_at = NOW();
    PERFORM record_sms_opt_out(v_phone);
    SELECT COUNT(*) INTO v_posts FROM net.sent;
    PERFORM retry_text_stop_notices();
    ASSERT (SELECT COUNT(*) FROM net.sent) = v_posts, 'the first attempt may still be running';
    UPDATE sms_consents SET stopped_at = NOW() - INTERVAL '5 minutes' WHERE phone = v_phone;
    PERFORM retry_text_stop_notices();
    ASSERT (SELECT COUNT(*) FROM net.sent WHERE url LIKE '%/text-receiver'
              AND body = '{"action": "retry_stop_notices"}') = 1;
    ASSERT untold_text_consents(NULL, 'stopped')->0->>'family_id' = v_family::text;
    UPDATE sms_consents SET owner_told_at = NOW() WHERE phone = v_phone;
    PERFORM retry_text_stop_notices();
    UPDATE sms_consents SET owner_told_at = NULL, stopped_at = NOW() - INTERVAL '25 hours' WHERE phone = v_phone;
    PERFORM retry_text_stop_notices();
    ASSERT (SELECT COUNT(*) FROM net.sent) = v_posts + 1, 'not once told, and not for ever';

    v := record_sms_opt_in(v_phone);
    ASSERT NOT (v->0->>'checkins_on')::boolean AND NOT (pg_temp.settings(v_family, v_mom)).is_active;
    UPDATE receiver_settings SET is_active = TRUE WHERE id = (pg_temp.settings(v_family, v_mom)).id;
    PERFORM record_sms_opt_out(v_phone);
    ASSERT (record_sms_opt_in(v_phone)->0->>'checkins_on')::boolean;
END $$;

-- STOP to the consent text is a no, for everyone who asked. So is START alone not a yes.
DO $$
DECLARE v_phone TEXT := '+15005550132'; v_family UUID := pg_temp.family(pg_temp.person());
BEGIN
    PERFORM pg_temp.ask(v_family, v_phone);
    ASSERT record_sms_opt_out(v_phone) = '[]';
    ASSERT (pg_temp.consent(v_family, v_phone)).status = 'declined';
    ASSERT pg_temp.yes(v_family, v_phone, pg_temp.text_account(v_phone)) = 'invalid';
    ASSERT record_sms_opt_in(v_phone) = '[]';
    ASSERT (pg_temp.consent(v_family, v_phone)).status = 'declined';
    ASSERT pg_temp.ask(v_family, v_phone) = 'declined';
    -- A number we know nothing about can opt out as well.
    ASSERT record_sms_opt_out('+15005550133') = '[]';
    ASSERT is_sms_opted_out('+15005550133');
    ASSERT record_sms_opt_in('+15005550134') = '[]';
    ASSERT NOT is_sms_opted_out('+15005550134');
END $$;

-- One number, two families: one account, both schedules, and leaving one keeps the other.
DO $$
DECLARE
    v_phone TEXT := '+15005550140';
    v_a UUID := pg_temp.family(pg_temp.person()); v_b UUID := pg_temp.family(pg_temp.person()); v_mom UUID;
BEGIN
    PERFORM pg_temp.ask(v_a, v_phone);
    v_mom := pg_temp.text_account(v_phone);
    ASSERT pg_temp.yes(v_a, v_phone, v_mom) = 'joined';
    ASSERT request_text_receiver(v_b, (SELECT owner_id FROM families WHERE id = v_b), v_phone, 'Grandma', '10:00', 'Asia/Tokyo')
        ->>'status' = 'pending';
    ASSERT (SELECT jsonb_agg(f->>'status' ORDER BY f->>'status') FROM jsonb_array_elements(text_context(v_phone)->'families') f)
        = '["active", "pending"]', 'agreeing to one family is not agreeing to the other';
    ASSERT pg_temp.yes(v_b, v_phone, v_mom) = 'joined';
    ASSERT (pg_temp.settings(v_a, v_mom)).timezone = pg_temp.noon_zone(), 'the first schedule did not move';
    ASSERT jsonb_array_length(record_sms_opt_out(v_phone)) = 2, 'STOP is for the number';
    ASSERT jsonb_array_length(record_sms_opt_in(v_phone)) = 2;

    UPDATE family_members SET status = 'deactivated' WHERE family_id = v_a AND user_id = v_mom;
    ASSERT (pg_temp.consent(v_a, v_phone)).status = 'ended';
    ASSERT (pg_temp.settings(v_a, v_mom)).check_in_channel = 'app', 'an app invite would not leave them on texts';
    ASSERT jsonb_array_length(text_context(v_phone)->'families') = 1;
    -- Asked again by the family they left: another YES, and the same person.
    UPDATE sms_consents SET consent_sent_at = NOW() - INTERVAL '2 hours' WHERE family_id = v_a;
    ASSERT pg_temp.ask(v_a, v_phone) = 'pending';
    ASSERT pg_temp.yes(v_a, v_phone, v_mom) = 'joined';
    ASSERT (pg_temp.settings(v_a, v_mom)).check_in_channel = 'sms';
    DELETE FROM family_members WHERE family_id = v_b AND user_id = v_mom;
    ASSERT (pg_temp.consent(v_b, v_phone)).status = 'ended';
END $$;

-- The seat went to someone else between the question and the YES.
DO $$
DECLARE v_phone TEXT := '+15005550141'; v_family UUID := pg_temp.family(pg_temp.person(), 1); v_mom UUID;
BEGIN
    PERFORM pg_temp.ask(v_family, v_phone);
    INSERT INTO family_members (family_id, user_id, role, status) VALUES (v_family, pg_temp.person(), 'receiver', 'active');
    v_mom := pg_temp.text_account(v_phone);
    ASSERT pg_temp.yes(v_family, v_phone, v_mom) = 'limit_reached';
    ASSERT NOT EXISTS (SELECT 1 FROM family_members WHERE user_id = v_mom);
    ASSERT NOT EXISTS (SELECT 1 FROM invite_tokens WHERE family_id = v_family);
    ASSERT (pg_temp.consent(v_family, v_phone)).status = 'pending';
END $$;

-- They get a smartphone: the same account, on prompts again, even after STOP.
DO $$
DECLARE v_phone TEXT := '+15005550142'; v_family UUID := pg_temp.family(pg_temp.person()); v_mom UUID; v_export JSONB;
BEGIN
    PERFORM pg_temp.ask(v_family, v_phone);
    v_mom := pg_temp.text_account(v_phone);
    PERFORM pg_temp.yes(v_family, v_phone, v_mom);
    PERFORM record_sms_opt_out(v_phone);
    UPDATE auth.users SET phone_confirmed_at = NOW() WHERE id = v_mom;
    ASSERT move_text_receiver_to_app(v_family, v_mom);
    ASSERT (pg_temp.settings(v_family, v_mom)).check_in_channel = 'app' AND (pg_temp.settings(v_family, v_mom)).is_active;
    ASSERT NOT move_text_receiver_to_app(v_family, v_mom);
    ASSERT text_context(v_phone)->'families'->0->>'status' = 'ended', 'a call for help from the old thread is heard';
    UPDATE family_members SET status = 'deactivated' WHERE family_id = v_family AND user_id = v_mom;
    ASSERT text_context(v_phone)->'families' = '[]', 'but not once they have left the family';
    UPDATE family_members SET status = 'active' WHERE family_id = v_family AND user_id = v_mom;
    ASSERT is_sms_opted_out(v_phone), 'the number is still not to be texted';

    PERFORM claim_sms_inbound('SMexport', v_phone, 'stop');
    PERFORM set_config('request.jwt.claim.sub', v_mom::text, TRUE);
    v_export := export_user_data(v_mom);
    ASSERT jsonb_array_length(v_export->'sms_consents') = 1 AND v_export->'sms_opt_out'->>'phone' = v_phone
        AND jsonb_array_length(v_export->'sms_inbound') = 1 AND v_export ? 'email_preferences';
    PERFORM delete_user_account(v_mom);
    PERFORM set_config('request.jwt.claim.sub', '', TRUE);
    ASSERT NOT EXISTS (SELECT 1 FROM sms_consents WHERE phone = v_phone);
    ASSERT is_sms_opted_out(v_phone), 'an opt-out outlives the account';
END $$;

-- A redelivered text.
DO $$
BEGIN
    ASSERT claim_sms_inbound('SM1', '+15005550150', 'ok')->>'state' = 'new';
    ASSERT claim_sms_inbound('SM1', '+15005550150', 'ok')->>'state' = 'busy';
    UPDATE sms_inbound SET status = 'failed', received_at = NOW() - INTERVAL '1 hour' WHERE message_sid = 'SM1';
    ASSERT (claim_sms_inbound('SM1', '+15005550150', 'ok')->>'received_at')::timestamptz = NOW() - INTERVAL '1 hour';
    UPDATE sms_inbound SET updated_at = NOW() - INTERVAL '2 minutes' WHERE message_sid = 'SM1';
    ASSERT claim_sms_inbound('SM1', '+15005550150', 'ok')->>'state' = 'retry', 'an attempt that never finished';
    UPDATE sms_inbound SET status = 'done' WHERE message_sid = 'SM1';
    ASSERT claim_sms_inbound('SM1', '+15005550150', 'ok') = '{"state": "duplicate"}';
END $$;

-- Clean-up takes what nobody needs, and nobody who is still in a family.
DO $$
DECLARE
    v_family UUID := pg_temp.family(pg_temp.person()); v_mom UUID; v_gone UUID; v_signed_in UUID; v_owner UUID;
BEGIN
    PERFORM pg_temp.ask(v_family, '+15005550160');
    v_mom := pg_temp.text_account('+15005550160');
    PERFORM pg_temp.yes(v_family, '+15005550160', v_mom);
    -- Joined, then removed: a used invite still names them.
    PERFORM pg_temp.ask(v_family, '+15005550161');
    v_gone := pg_temp.text_account('+15005550161');
    PERFORM pg_temp.yes(v_family, '+15005550161', v_gone);
    DELETE FROM family_members WHERE user_id = v_gone;
    v_signed_in := pg_temp.text_account('+15005550162');
    UPDATE auth.users SET phone_confirmed_at = NOW() WHERE id = v_signed_in;
    v_owner := pg_temp.person();
    PERFORM pg_temp.ask(v_family, '+15005550163');
    UPDATE sms_consents SET expires_at = NOW() - INTERVAL '31 days', updated_at = NOW() - INTERVAL '31 days'
    WHERE phone = '+15005550163';
    UPDATE auth.users SET created_at = NOW() - INTERVAL '2 days';
    PERFORM claim_sms_inbound('SMold', '+15005550160', 'ok'), claim_sms_inbound('SMnew', '+15005550160', 'ok');
    UPDATE sms_inbound SET received_at = NOW() - INTERVAL '31 days' WHERE message_sid = 'SMold';
    PERFORM purge_text_checkins();
    ASSERT (SELECT array_agg(id ORDER BY id) FROM auth.users WHERE id IN (v_mom, v_gone, v_signed_in, v_owner))
         = (SELECT array_agg(x ORDER BY x) FROM unnest(ARRAY[v_mom, v_signed_in, v_owner]) x);
    ASSERT NOT EXISTS (SELECT 1 FROM users WHERE id = v_gone);
    ASSERT NOT EXISTS (SELECT 1 FROM sms_consents WHERE phone = '+15005550163');
    ASSERT (pg_temp.consent(v_family, '+15005550160')).status = 'active';
    ASSERT (SELECT array_agg(message_sid) FROM sms_inbound WHERE message_sid IN ('SMold', 'SMnew')) = '{SMnew}';
END $$;

-- The setup reminder (00063) honours the same STOP, however the owner typed the number.
DO $$
BEGIN
    ASSERT NOT phone_opted_out_of_texts('(500) 555-0170');
    PERFORM record_sms_opt_out('+15005550170');
    ASSERT phone_opted_out_of_texts('(500) 555-0170') AND NOT phone_opted_out_of_texts('+15005550171');
    PERFORM record_sms_opt_in('+15005550170');
    ASSERT NOT phone_opted_out_of_texts('+15005550170');
END $$;

-- Server-side only.
DO $$
DECLARE v_owner UUID := pg_temp.person(); t TEXT; f REGPROCEDURE;
BEGIN
    FOREACH t IN ARRAY ARRAY['sms_opt_outs', 'sms_consents', 'sms_inbound'] LOOP
        ASSERT pg_temp.as_user(v_owner, 'SELECT 1 FROM ' || t) = '42501', t;
        ASSERT (SELECT relrowsecurity FROM pg_class WHERE oid = t::regclass), t;
    END LOOP;
    FOREACH f IN ARRAY ARRAY[
        'is_sms_opted_out(text)', 'account_for_phone(text)', 'request_text_receiver(uuid,uuid,text,text,time,text)',
        'accept_text_consent(uuid,uuid,text)', 'move_text_receiver_to_app(uuid,uuid)', 'claim_sms_inbound(text,text,text)',
        'text_context(text)', 'untold_text_consents(text,text)', 'record_sms_opt_out(text)', 'record_sms_opt_in(text)',
        'text_channel_for(uuid,uuid)', 'purge_text_checkins()', 'retry_text_stop_notices()']::regprocedure[] LOOP
        ASSERT NOT has_function_privilege('authenticated', f, 'EXECUTE') AND NOT has_function_privilege('anon', f, 'EXECUTE'), f::text;
    END LOOP;
    ASSERT has_function_privilege('service_role', 'text_context(text)', 'EXECUTE');
    ASSERT EXISTS (SELECT 1 FROM cron.job WHERE jobname = 'purge-text-checkins');
END $$;
