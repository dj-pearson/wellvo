-- TOP-012: who gets email, what one link can do, and that categories are independent.

CREATE FUNCTION pg_temp.add_user(p_name TEXT, p_confirmed BOOLEAN DEFAULT TRUE) RETURNS UUID LANGUAGE plpgsql AS $$
DECLARE v_id UUID := gen_random_uuid();
BEGIN
    INSERT INTO auth.users (id, email, email_confirmed_at, raw_user_meta_data)
    VALUES (v_id, p_name || '@example.test', CASE WHEN p_confirmed THEN NOW() END,
            jsonb_build_object('display_name', p_name));
    RETURN v_id;
END $$;

CREATE FUNCTION pg_temp.add_event(p_user UUID, p_alert UUID, p_request UUID) RETURNS UUID LANGUAGE sql AS $$
    INSERT INTO email_events (user_id, category, kind, dedupe_key, alert_id, checkin_request_id)
    VALUES (p_user, 'safety_alerts', 'test', gen_random_uuid()::text, p_alert, p_request) RETURNING id $$;

CREATE FUNCTION pg_temp.expect(p_label TEXT, p_event UUID, p_confirm BOOLEAN, p_outcome TEXT) RETURNS JSONB LANGUAGE plpgsql AS $$
DECLARE v JSONB := acknowledge_from_email(p_event, p_confirm);
BEGIN
    IF v->>'outcome' <> p_outcome THEN RAISE EXCEPTION '%: expected %, got %', p_label, p_outcome, v; END IF;
    RETURN v;
END $$;

CREATE FUNCTION pg_temp.as_user(p_user UUID) RETURNS VOID LANGUAGE plpgsql AS $$
BEGIN
    PERFORM set_config('request.jwt.claim.sub', p_user::text, TRUE);
    SET LOCAL ROLE authenticated;
END $$;

-- Addresses and preferences.
DO $$
DECLARE
    v_user UUID := pg_temp.add_user('ann');
    v_unconfirmed UUID := pg_temp.add_user('ben', FALSE);
    v_stranger UUID := pg_temp.add_user('eve');
    v_seen INT;
BEGIN
    ASSERT email_address_for(v_user, 'safety_alerts') IS NULL, 'alert email is opt in';
    ASSERT email_address_for(v_user, 'lifecycle') = 'ann@example.test', 'lifecycle is opt out';

    PERFORM pg_temp.as_user(v_user);
    INSERT INTO email_preferences (user_id, safety_alerts) VALUES (v_user, TRUE);
    RESET ROLE;
    ASSERT email_address_for(v_user, 'safety_alerts') = 'ann@example.test', 'opted in';

    -- What the switch in the app sends, a first time and again. It names one category.
    UPDATE email_preferences SET lifecycle = FALSE WHERE user_id = v_user;
    PERFORM pg_temp.as_user(v_user);
    INSERT INTO email_preferences (user_id, safety_alerts, updated_at) VALUES (v_user, FALSE, NOW())
    ON CONFLICT (user_id) DO UPDATE SET user_id = EXCLUDED.user_id,
        safety_alerts = EXCLUDED.safety_alerts, updated_at = EXCLUDED.updated_at;
    ASSERT (SELECT NOT safety_alerts AND NOT lifecycle FROM email_preferences), 'off, the other one kept';
    INSERT INTO email_preferences (user_id, safety_alerts, updated_at) VALUES (v_user, TRUE, NOW())
    ON CONFLICT (user_id) DO UPDATE SET user_id = EXCLUDED.user_id,
        safety_alerts = EXCLUDED.safety_alerts, updated_at = EXCLUDED.updated_at;
    RESET ROLE;
    ASSERT email_address_for(v_user, 'safety_alerts') = 'ann@example.test', 'on again';
    UPDATE email_preferences SET lifecycle = TRUE WHERE user_id = v_user;

    -- The app can write anything here; it is not the address used.
    UPDATE users SET email = 'someone-else@example.test' WHERE id = v_user;
    ASSERT email_address_for(v_user, 'safety_alerts') = 'ann@example.test', 'the confirmed address is used';

    INSERT INTO email_preferences (user_id, safety_alerts) VALUES (v_unconfirmed, TRUE);
    ASSERT email_address_for(v_unconfirmed, 'safety_alerts') IS NULL, 'unconfirmed';
    ASSERT email_address_for(v_unconfirmed, 'lifecycle') IS NULL, 'unconfirmed, lifecycle';
    ASSERT email_address_for(gen_random_uuid(), 'lifecycle') IS NULL, 'no such user';
    BEGIN
        PERFORM email_address_for(v_user, 'typo');
        ASSERT FALSE, 'unknown category must raise';
    EXCEPTION WHEN raise_exception THEN NULL;
    END;

    -- What the unsubscribe page sends.
    INSERT INTO email_preferences (user_id, lifecycle) VALUES (v_user, FALSE)
    ON CONFLICT (user_id) DO UPDATE SET lifecycle = EXCLUDED.lifecycle;
    ASSERT email_address_for(v_user, 'lifecycle') IS NULL, 'left lifecycle mail';
    ASSERT email_address_for(v_user, 'safety_alerts') IS NOT NULL, 'still gets safety alerts';
    UPDATE email_preferences SET lifecycle = TRUE, safety_alerts = FALSE WHERE user_id = v_user;
    ASSERT email_address_for(v_user, 'safety_alerts') IS NULL AND email_address_for(v_user, 'lifecycle') IS NOT NULL,
        'and the other way round';

    -- Nobody reads or changes another person's choice.
    PERFORM pg_temp.as_user(v_stranger);
    SELECT COUNT(*) INTO v_seen FROM email_preferences;
    ASSERT v_seen = 0, 'not visible to others';
    UPDATE email_preferences SET safety_alerts = TRUE WHERE user_id = v_user;
    ASSERT NOT FOUND, 'not writable by others';
    BEGIN
        INSERT INTO email_preferences (user_id) VALUES (v_user);
        ASSERT FALSE, 'must not insert for others';
    EXCEPTION WHEN insufficient_privilege THEN NULL;
    END;
    RESET ROLE;
END $$;

-- Server-side only.
DO $$
DECLARE r TEXT;
BEGIN
    FOREACH r IN ARRAY ARRAY['anon', 'authenticated'] LOOP
        ASSERT NOT has_table_privilege(r, 'email_events', 'SELECT, INSERT, UPDATE, DELETE'), r || ' email_events';
        ASSERT NOT has_function_privilege(r, 'email_address_for(uuid, text)', 'EXECUTE'), r || ' address';
        ASSERT NOT has_function_privilege(r, 'acknowledge_from_email(uuid, boolean)', 'EXECUTE'), r || ' acknowledge';
    END LOOP;
    ASSERT NOT has_table_privilege('anon', 'email_preferences', 'SELECT, INSERT, UPDATE, DELETE'), 'anon preferences';
    ASSERT has_function_privilege('service_role', 'acknowledge_from_email(uuid, boolean)', 'EXECUTE'), 'server';
    ASSERT has_table_privilege('service_role', 'email_events', 'INSERT'), 'server log';
END $$;

-- "I've got this".
DO $$
DECLARE
    v_owner UUID := pg_temp.add_user('olive');
    v_viewer UUID := pg_temp.add_user('vic');
    v_rae UUID := pg_temp.add_user('rae');
    v_family UUID; v_req UUID; v_alert UUID; v_e1 UUID; v_e2 UUID; a alerts; r JSONB;
BEGIN
    INSERT INTO families (name, owner_id) VALUES ('Test', v_owner) RETURNING id INTO v_family;
    INSERT INTO family_members (family_id, user_id, role, status)
    VALUES (v_family, v_owner, 'owner', 'active'), (v_family, v_viewer, 'viewer', 'active'),
           (v_family, v_rae, 'receiver', 'active')
    ON CONFLICT DO NOTHING;

    -- A missed check-in has no alert row until someone confirms.
    INSERT INTO checkin_requests (family_id, receiver_id, requested_by, type, status)
    VALUES (v_family, v_rae, v_owner, 'scheduled', 'pending') RETURNING id INTO v_req;
    v_e1 := pg_temp.add_event(v_owner, NULL, v_req);
    v_e2 := pg_temp.add_event(v_viewer, NULL, v_req);

    FOR i IN 1..3 LOOP
        r := pg_temp.expect('opening the link', v_e1, FALSE, 'ready');
    END LOOP;
    ASSERT r->>'receiver_name' = 'rae', r::text;
    ASSERT NOT EXISTS (SELECT 1 FROM alerts WHERE family_id = v_family), 'opening the link writes nothing';

    PERFORM pg_temp.expect('confirm', v_e1, TRUE, 'acknowledged');
    SELECT * INTO STRICT a FROM alerts WHERE family_id = v_family;
    ASSERT a.type = 'missed_checkin' AND a.receiver_id = v_rae AND a.acknowledged_by = v_owner
        AND a.acknowledged_by_name = 'olive' AND a.acknowledged_at IS NOT NULL, a::text;
    ASSERT (SELECT status = 'pending' FROM checkin_requests WHERE id = v_req), 'escalation goes on';

    r := pg_temp.expect('someone else has it', v_e2, TRUE, 'handled');
    ASSERT r->>'handled_by' = 'olive', r::text;
    ASSERT (SELECT acknowledged_by = v_owner FROM alerts WHERE id = a.id), 'not taken over';

    -- Released in the app: the used link must not claim it again.
    PERFORM set_config('request.jwt.claim.sub', v_owner::text, TRUE);
    PERFORM acknowledge_alert(a.id, TRUE);
    PERFORM pg_temp.expect('replay', v_e1, TRUE, 'used');
    ASSERT (SELECT acknowledged_at IS NULL FROM alerts WHERE id = a.id), 'replay wrote nothing';
    PERFORM pg_temp.expect('the unused link still works', v_e2, TRUE, 'acknowledged');
    ASSERT (SELECT COUNT(*) = 1 FROM alerts WHERE family_id = v_family), 'on the same alert';
    ASSERT (SELECT acknowledged_by = v_viewer FROM alerts WHERE id = a.id), 'by the viewer';

    -- Checked in since.
    INSERT INTO checkin_requests (family_id, receiver_id, requested_by, type, status)
    VALUES (v_family, v_rae, v_owner, 'scheduled', 'checked_in') RETURNING id INTO v_req;
    PERFORM pg_temp.expect('checked in', pg_temp.add_event(v_owner, NULL, v_req), TRUE, 'resolved');
    ASSERT (SELECT COUNT(*) = 1 FROM alerts WHERE family_id = v_family), 'no alert for it';

    -- An urgent alert has its row already.
    INSERT INTO alerts (family_id, receiver_id, type, title, message)
    VALUES (v_family, v_rae, 'need_help', 'Help Requested', 'x') RETURNING id INTO v_alert;
    v_e1 := pg_temp.add_event(v_viewer, v_alert, NULL);
    PERFORM pg_temp.expect('urgent', v_e1, TRUE, 'acknowledged');
    ASSERT (SELECT acknowledged_by_name = 'vic' FROM alerts WHERE id = v_alert), 'urgent alert acknowledged';

    -- Withdrawn by Undo, left the family, never existed.
    v_e1 := pg_temp.add_event(v_owner, v_alert, NULL);
    DELETE FROM alerts WHERE id = v_alert;
    PERFORM pg_temp.expect('alert deleted', v_e1, TRUE, 'gone');
    INSERT INTO alerts (family_id, receiver_id, type, title, message)
    VALUES (v_family, v_rae, 'need_help', 'Help Requested', 'x') RETURNING id INTO v_alert;
    v_e1 := pg_temp.add_event(v_viewer, v_alert, NULL);
    UPDATE family_members SET status = 'deactivated' WHERE user_id = v_viewer;
    PERFORM pg_temp.expect('no longer in the family', v_e1, TRUE, 'gone');
    PERFORM pg_temp.expect('the receiver', pg_temp.add_event(v_rae, v_alert, NULL), TRUE, 'gone');
    ASSERT (SELECT acknowledged_at IS NULL FROM alerts WHERE id = v_alert), 'neither acknowledged it';
    PERFORM pg_temp.expect('unknown event', gen_random_uuid(), TRUE, 'gone');

    INSERT INTO invite_tokens (family_id, token) VALUES (v_family, 'secret-token');
    -- Export includes both tables; erasure clears them.
    INSERT INTO email_preferences (user_id, safety_alerts) VALUES (v_owner, TRUE);
    r := export_user_data(v_owner);
    ASSERT (r->'email_preferences'->>'safety_alerts')::boolean AND jsonb_array_length(r->'email_events') = 3, r::text;
    ASSERT jsonb_array_length(r->'invite_tokens') = 1 AND r::text NOT LIKE '%secret-token%', 'invites, without the token';
    ASSERT r ? 'checkins' AND r ? 'care_notes' AND r ? 'exported_at', 'earlier keys kept';
    PERFORM delete_user_account(v_owner);
    ASSERT NOT EXISTS (SELECT 1 FROM email_events WHERE user_id = v_owner)
        AND NOT EXISTS (SELECT 1 FROM email_preferences WHERE user_id = v_owner), 'erased';
END $$;

-- One email per key.
DO $$
DECLARE v_user UUID := pg_temp.add_user('dot');
BEGIN
    INSERT INTO email_events (user_id, category, kind, dedupe_key) VALUES (v_user, 'lifecycle', 'x', 'k');
    BEGIN
        INSERT INTO email_events (user_id, category, kind, dedupe_key) VALUES (v_user, 'lifecycle', 'x', 'k');
        ASSERT FALSE, 'second row for one key';
    EXCEPTION WHEN unique_violation THEN NULL;
    END;
END $$;
