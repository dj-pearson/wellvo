-- TOP-024: an owner can invite someone who gets the alerts, within the plan's limit.

CREATE FUNCTION pg_temp.person(p_phone TEXT DEFAULT NULL) RETURNS UUID LANGUAGE plpgsql AS $$
DECLARE v UUID := gen_random_uuid();
BEGIN
    INSERT INTO auth.users (id, email, phone) VALUES (v, v || '@example.test', p_phone);
    RETURN v;
END $$;
CREATE FUNCTION pg_temp.as_user(p_user UUID, p_sql TEXT) RETURNS TEXT LANGUAGE plpgsql AS $$
DECLARE v_result TEXT := 'ok';
BEGIN
    PERFORM set_config('request.jwt.claim.sub', p_user::text, TRUE);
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
-- A family as an app creates it, asking for more viewers than it may have.
CREATE FUNCTION pg_temp.family(p_owner UUID) RETURNS UUID LANGUAGE plpgsql AS $$
DECLARE v UUID := gen_random_uuid();
BEGIN
    ASSERT pg_temp.as_user(p_owner, format(
        'INSERT INTO families (id, name, owner_id, max_viewers) VALUES (%L, ''Test'', %L, 9)', v, p_owner)) = 'ok';
    ASSERT pg_temp.as_user(p_owner, format(
        'INSERT INTO family_members (family_id, user_id, role, status) VALUES (%L, %L, ''owner'', ''active'')', v, p_owner)) = 'ok';
    RETURN v;
END $$;
CREATE FUNCTION pg_temp.go(p_owner UUID, p_family UUID, p_mode TEXT) RETURNS void LANGUAGE plpgsql AS $$
BEGIN
    ASSERT pg_temp.as_user(p_owner, format('SELECT set_family_mode(%L, %L)', p_family, p_mode)) = 'ok';
END $$;
CREATE SEQUENCE pg_temp.n;
-- As the edge function calls it. Returns the answer.
CREATE FUNCTION pg_temp.invite(p_family UUID, p_owner UUID, p_phone TEXT) RETURNS JSONB LANGUAGE sql AS $$
    SELECT create_viewer_invite(p_family, p_owner, 'Jo', p_phone, 'token-' || nextval('pg_temp.n'),
        (100000 + currval('pg_temp.n'))::text) $$;
CREATE FUNCTION pg_temp.join_as_viewer(p_family UUID, p_owner UUID, p_phone TEXT) RETURNS UUID LANGUAGE plpgsql AS $$
DECLARE v_user UUID := pg_temp.person(p_phone); v JSONB := pg_temp.invite(p_family, p_owner, p_phone);
BEGIN
    ASSERT v->>'status' = 'created', v::text;
    v := redeem_invite((v->>'invite_id')::uuid, v_user);
    ASSERT v->>'status' = 'joined' AND v->>'role' = 'viewer' AND v->'checkin_time' = 'null', v::text;
    RETURN v_user;
END $$;
-- Who escalation-tick alerts: this is its query.
CREATE FUNCTION pg_temp.alerted(p_family UUID) RETURNS UUID[] LANGUAGE sql AS $$
    SELECT COALESCE(array_agg(user_id ORDER BY joined_at, id), '{}') FROM family_members
    WHERE family_id = p_family AND role = 'viewer' AND status = 'active' $$;

-- Only the server may call these, and only for the family's owner.
DO $$
DECLARE
    v_owner UUID := pg_temp.person(); v_family UUID := pg_temp.family(v_owner); v_other UUID := pg_temp.person();
    v_invite UUID; v_friend UUID; f TEXT;
BEGIN
    FOREACH f IN ARRAY ARRAY['create_viewer_invite(uuid,uuid,text,text,text,text)', 'list_family_viewers(uuid,uuid)',
        'revoke_viewer_invite(uuid,uuid,uuid)', 'remove_family_viewer(uuid,uuid,uuid)'] LOOP
        ASSERT NOT has_function_privilege('authenticated', f, 'EXECUTE') AND NOT has_function_privilege('anon', f, 'EXECUTE')
            AND has_function_privilege('service_role', f, 'EXECUTE'), f;
    END LOOP;
    UPDATE families SET max_viewers = 3 WHERE id = v_family;
    v_friend := pg_temp.join_as_viewer(v_family, v_owner, '+15005550101');
    v_invite := (pg_temp.invite(v_family, v_owner, '+15005550102')->>'invite_id')::uuid;
    FOREACH v_other IN ARRAY ARRAY[v_other, v_friend, NULL] LOOP
        ASSERT pg_temp.invite(v_family, v_other, '+15005550103')->>'status' = 'not_owner';
        ASSERT list_family_viewers(v_family, v_other) = '{"status": "not_owner"}';
        ASSERT revoke_viewer_invite(v_family, v_other, v_invite)->>'status' = 'not_owner';
        ASSERT remove_family_viewer(v_family, v_other, v_friend)->>'status' = 'not_owner';
        ASSERT list_family_viewers(gen_random_uuid(), v_other)->>'status' = 'not_owner', 'an unknown family looks the same';
    END LOOP;
    ASSERT jsonb_array_length(list_family_viewers(v_family, v_owner)->'invites') = 1
        AND pg_temp.alerted(v_family) = ARRAY[v_friend], 'none of that changed anything';
END $$;

-- Free family: none. Free solo family: one, open invites included.
DO $$
DECLARE
    v_owner UUID := pg_temp.person(); v_family UUID := pg_temp.family(v_owner); v JSONB; v_first UUID; v_friend UUID;
BEGIN
    ASSERT pg_temp.invite(v_family, v_owner, '+15005550111')
        = '{"status": "limit_reached", "max_viewers": 0, "viewer_count": 0, "pending_count": 0}', 'family mode is unchanged';
    PERFORM pg_temp.go(v_owner, v_family, 'solo');
    v := pg_temp.invite(v_family, v_owner, '+1 (500) 555-0111');
    ASSERT v->>'status' = 'created' AND v->>'mode' = 'solo', v::text;
    v_first := (v->>'invite_id')::uuid;
    ASSERT pg_temp.invite(v_family, v_owner, '+15005550112')
        = '{"status": "limit_reached", "max_viewers": 1, "viewer_count": 0, "pending_count": 1}', 'an open invite holds the place';

    -- The same number again replaces the invite, however it is typed.
    v := pg_temp.invite(v_family, v_owner, '5005550111');
    ASSERT v->>'status' = 'created', v::text;
    ASSERT redeem_invite(v_first, pg_temp.person())->>'status' = 'invalid', 'the replaced one no longer works';
    v := list_family_viewers(v_family, v_owner);
    ASSERT jsonb_array_length(v->'invites') = 1 AND v->'invites'->0->>'phone' = '5005550111'
        AND v->'invites'->0->>'name' = 'Jo' AND v->'viewers' = '[]' AND v->>'max_viewers' = '1', v::text;

    -- Revoking frees the place, once.
    v_first := (v->'invites'->0->>'id')::uuid;
    ASSERT revoke_viewer_invite(v_family, v_owner, v_first)->>'status' = 'revoked';
    ASSERT revoke_viewer_invite(v_family, v_owner, v_first)->>'status' = 'not_found';
    ASSERT redeem_invite(v_first, pg_temp.person())->>'status' = 'invalid';

    v_friend := pg_temp.join_as_viewer(v_family, v_owner, '+15005550112');
    v := list_family_viewers(v_family, v_owner);
    ASSERT v->'viewers'->0->>'user_id' = v_friend::text AND v->'viewers'->0->>'name' = 'Jo' AND v->'invites' = '[]', v::text;
    ASSERT (SELECT role FROM users WHERE id = v_friend) = 'viewer';
    ASSERT NOT EXISTS (SELECT 1 FROM receiver_settings rs JOIN family_members fm ON fm.id = rs.family_member_id
                       WHERE fm.user_id = v_friend), 'no schedule: a viewer is never prompted';
    ASSERT pg_temp.invite(v_family, v_owner, '+15005550113')->>'viewer_count' = '1';

    -- Removing one, and an invite to them that was still open.
    INSERT INTO invite_tokens (family_id, role, phone, token) VALUES (v_family, 'viewer', '5005550112', 'still-open') RETURNING id INTO v_first;
    ASSERT remove_family_viewer(v_family, v_owner, v_owner)->>'status' = 'not_found', 'never the owner';
    ASSERT remove_family_viewer(v_family, v_owner, v_friend)->>'status' = 'removed';
    ASSERT remove_family_viewer(v_family, v_owner, v_friend)->>'status' = 'not_found';
    ASSERT pg_temp.alerted(v_family) = '{}';
    ASSERT redeem_invite(v_first, v_friend)->>'status' = 'invalid', 'they cannot walk back in';
    ASSERT pg_temp.invite(v_family, v_owner, '+15005550113')->>'status' = 'created';
END $$;

-- Someone who checks in to one family and gets alerts about another is still, first of
-- all, someone who checks in, under the name their own family knows them by.
DO $$
DECLARE
    v_owner UUID := pg_temp.person(); v_family UUID := pg_temp.family(v_owner);
    v_friend UUID := pg_temp.person(); v_solo UUID := pg_temp.family(v_friend);
    v_mom UUID := pg_temp.person('+15005550161'); v_invite UUID;
BEGIN
    INSERT INTO invite_tokens (family_id, role, name, token) VALUES (v_family, 'receiver', 'Mom', 'mom') RETURNING id INTO v_invite;
    ASSERT redeem_invite(v_invite, v_mom)->>'status' = 'joined';
    PERFORM pg_temp.go(v_friend, v_solo, 'solo');
    v_invite := (pg_temp.invite(v_solo, v_friend, '+15005550161')->>'invite_id')::uuid;
    ASSERT redeem_invite(v_invite, v_mom)->>'role' = 'viewer';
    ASSERT pg_temp.alerted(v_solo) = ARRAY[v_mom];
    ASSERT (SELECT role = 'receiver' AND display_name = 'Mom' FROM users WHERE id = v_mom), 'still a receiver called Mom';
END $$;

-- The limit is checked again on joining: the plan may have changed since.
DO $$
DECLARE v_owner UUID := pg_temp.person(); v_family UUID := pg_temp.family(v_owner); v_invite UUID; v_late UUID := pg_temp.person();
BEGIN
    UPDATE families SET max_viewers = 2 WHERE id = v_family;
    PERFORM pg_temp.join_as_viewer(v_family, v_owner, '+15005550121');
    v_invite := (pg_temp.invite(v_family, v_owner, '+15005550122')->>'invite_id')::uuid;
    UPDATE families SET max_viewers = 1 WHERE id = v_family;
    ASSERT redeem_invite(v_invite, v_late)->>'status' = 'limit_reached';
    ASSERT (SELECT used_by FROM invite_tokens WHERE id = v_invite) IS NULL, 'the invite is not used up';
    UPDATE families SET max_viewers = 2 WHERE id = v_family;
    ASSERT redeem_invite(v_invite, v_late)->>'status' = 'joined';
    -- An invite to check in is not touched by revoke, and an owner cannot join their own family.
    INSERT INTO invite_tokens (family_id, role, token) VALUES (v_family, 'receiver', 'a-receiver') RETURNING id INTO v_invite;
    ASSERT revoke_viewer_invite(v_family, v_owner, v_invite)->>'status' = 'not_found';
    DELETE FROM family_members WHERE user_id = v_owner;
    INSERT INTO invite_tokens (family_id, role, token) VALUES (v_family, 'viewer', 'own-family') RETURNING id INTO v_invite;
    ASSERT redeem_invite(v_invite, v_owner)->>'role' = 'owner';
    ASSERT NOT EXISTS (SELECT 1 FROM family_members WHERE user_id = v_owner);
END $$;

-- The free friend through plan changes, the end of a grace period, and leaving solo mode.
DO $$
DECLARE
    v_owner UUID := pg_temp.person(); v_family UUID := pg_temp.family(v_owner); v_friend UUID; v_second UUID; v_third UUID;
BEGIN
    PERFORM pg_temp.go(v_owner, v_family, 'solo');
    v_friend := pg_temp.join_as_viewer(v_family, v_owner, '+15005550131');
    UPDATE family_members SET joined_at = NOW() - INTERVAL '2 days' WHERE user_id = v_friend;
    -- Bought Caregiver, as subscription-webhook writes it.
    UPDATE families SET subscription_tier = 'caregiver', subscription_expires_at = NOW() + INTERVAL '1 day', max_viewers = 3 WHERE id = v_family;
    v_second := pg_temp.join_as_viewer(v_family, v_owner, '+15005550132');
    UPDATE family_members SET joined_at = NOW() - INTERVAL '1 day' WHERE user_id = v_second;
    ASSERT list_family_viewers(v_family, v_owner)->>'max_viewers' = '3', 'the free one is not added to paid ones';

    -- Not renewed: grace, then expired. Nobody is removed.
    UPDATE families SET subscription_expires_at = NOW() - INTERVAL '1 hour' WHERE id = v_family;
    PERFORM enforce_subscription_grace_period();
    ASSERT (SELECT subscription_status FROM families WHERE id = v_family) = 'grace_period';
    UPDATE families SET subscription_expires_at = NOW() - INTERVAL '8 days' WHERE id = v_family;
    PERFORM enforce_subscription_grace_period();
    ASSERT (SELECT subscription_status FROM families WHERE id = v_family) = 'expired';
    ASSERT pg_temp.alerted(v_family) = ARRAY[v_friend, v_second];
    UPDATE families SET subscription_status = 'active', subscription_expires_at = NOW() + INTERVAL '1 day' WHERE id = v_family;
    ASSERT pg_temp.alerted(v_family) = ARRAY[v_friend, v_second], 'nor by paying again';

    -- No plan: the first stays, the second does not.
    UPDATE families SET subscription_tier = 'free', max_viewers = 0 WHERE id = v_family;
    ASSERT pg_temp.alerted(v_family) = ARRAY[v_friend];

    -- Leaving solo mode with a paid plan keeps them. Without one, family mode has none.
    UPDATE families SET max_viewers = 1 WHERE id = v_family;
    PERFORM pg_temp.go(v_owner, v_family, 'family');
    ASSERT pg_temp.alerted(v_family) = ARRAY[v_friend];
    PERFORM pg_temp.go(v_owner, v_family, 'solo');
    UPDATE families SET max_viewers = 0 WHERE id = v_family;
    ASSERT pg_temp.alerted(v_family) = ARRAY[v_friend];
    PERFORM pg_temp.go(v_owner, v_family, 'family');
    ASSERT pg_temp.alerted(v_family) = '{}';
    ASSERT pg_temp.invite(v_family, v_owner, '+15005550131')->>'max_viewers' = '0';

    -- Back to solo: a new invite brings the friend back.
    PERFORM pg_temp.go(v_owner, v_family, 'solo');
    ASSERT redeem_invite((pg_temp.invite(v_family, v_owner, '+15005550131')->>'invite_id')::uuid, v_friend)->>'status' = 'joined';
    ASSERT pg_temp.alerted(v_family) = ARRAY[v_friend];

    -- In family mode a smaller plan still removes viewers down to zero.
    v_owner := pg_temp.person(); v_family := pg_temp.family(v_owner);
    UPDATE families SET max_viewers = 3 WHERE id = v_family;
    v_third := pg_temp.join_as_viewer(v_family, v_owner, '+15005550133');
    UPDATE families SET max_viewers = 0 WHERE id = v_family;
    ASSERT pg_temp.alerted(v_family) = '{}';
END $$;

-- Apps see invites to check in, as before, and no viewer invites.
DO $$
DECLARE v_owner UUID := pg_temp.person(); v_family UUID := pg_temp.family(v_owner); v_viewer UUID;
BEGIN
    UPDATE families SET max_viewers = 1 WHERE id = v_family;
    v_viewer := (pg_temp.invite(v_family, v_owner, '+15005550141')->>'invite_id')::uuid;
    INSERT INTO invite_tokens (family_id, role, phone, token) VALUES (v_family, 'receiver', '+15005550142', 'visible');
    ASSERT pg_temp.as_user(v_owner, format(
        $q$ DO $i$ BEGIN ASSERT (SELECT array_agg(token) FROM invite_tokens WHERE family_id = %L) = '{visible}'; END $i$ $q$, v_family)) = 'ok';
    -- What the iOS app does to cancel an invite.
    ASSERT pg_temp.as_user(v_owner, format('UPDATE invite_tokens SET expires_at = NOW() WHERE family_id = %L', v_family)) = 'ok';
    ASSERT (SELECT array_agg(token) FROM invite_tokens WHERE family_id = v_family AND expires_at <= NOW()) = '{visible}';
    ASSERT pg_temp.as_user(v_owner, format(
        'INSERT INTO invite_tokens (family_id, role, token) VALUES (%L, ''viewer'', ''direct'')', v_family)) = '42501';
    ASSERT (SELECT expires_at > NOW() FROM invite_tokens WHERE id = v_viewer);
END $$;

-- From the invite to the alert: a missed check-in reaches the step whose recipients
-- are the viewers. What escalation-tick then sends is in functions/family-viewers/index_test.ts.
DO $$
DECLARE
    v_owner UUID; v_family UUID; v_friend UUID; v_who UUID; v_request UUID; v_mode TEXT; v_step INT; v_body JSONB;
BEGIN
    FOREACH v_mode IN ARRAY ARRAY['family', 'solo'] LOOP
        v_owner := pg_temp.person(); v_family := pg_temp.family(v_owner);
        IF v_mode = 'solo' THEN
            PERFORM pg_temp.go(v_owner, v_family, 'solo');
            v_who := v_owner;
        ELSE
            UPDATE families SET max_viewers = 3 WHERE id = v_family;
            v_who := pg_temp.person();
            INSERT INTO invite_tokens (family_id, role, token) VALUES (v_family, 'receiver', 'e2e-receiver') RETURNING id INTO v_request;
            ASSERT redeem_invite(v_request, v_who)->>'status' = 'joined';
        END IF;
        v_friend := pg_temp.join_as_viewer(v_family, v_owner, CASE v_mode WHEN 'solo' THEN '+15005550151' ELSE '+15005550152' END);
        INSERT INTO checkin_requests (family_id, receiver_id, requested_by, type, status, escalation_step, next_escalation_at)
        VALUES (v_family, v_who, v_owner, 'scheduled', 'pending', 0, NOW()) RETURNING id INTO v_request;
        FOR v_step IN 1..3 LOOP
            UPDATE checkin_requests SET next_escalation_at = NOW() WHERE id = v_request;
            PERFORM run_escalation_tick();
            SELECT body INTO v_body FROM dispatch_outbox
            WHERE checkin_request_id = v_request AND path = '/escalation-tick' ORDER BY id DESC LIMIT 1;
            ASSERT v_body->>'escalation_step' = v_step::text AND v_body->>'family_id' = v_family::text, v_body::text;
            ASSERT (v_body->>'owner_id' = v_body->>'receiver_id') = (v_mode = 'solo'), 'what makes step 2 go to the friends';
        END LOOP;
        ASSERT pg_temp.alerted((v_body->>'family_id')::uuid) = ARRAY[v_friend], v_mode;
    END LOOP;
END $$;
