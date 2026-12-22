-- TOP-027: someone with a home of their own joins another family to get its alerts. They
-- keep that home, and may read what the apps' "Who you watch over" list shows. The
-- policies already allowed it; this holds them to it.

CREATE FUNCTION pg_temp.person(p_name TEXT, p_phone TEXT DEFAULT NULL) RETURNS UUID LANGUAGE plpgsql AS $$
DECLARE v UUID := gen_random_uuid();
BEGIN
    INSERT INTO auth.users (id, email) VALUES (v, v || '@example.test');
    UPDATE users SET display_name = p_name, phone = p_phone WHERE id = v;
    RETURN v;
END $$;
CREATE FUNCTION pg_temp.family(p_owner UUID, p_name TEXT) RETURNS UUID LANGUAGE plpgsql AS $$
DECLARE v UUID;
BEGIN
    INSERT INTO families (name, owner_id, max_viewers) VALUES (p_name, p_owner, 3) RETURNING id INTO v;
    INSERT INTO family_members (family_id, user_id, role, status) VALUES (v, p_owner, 'owner', 'active');
    RETURN v;
END $$;
-- The first value a query gives this person, or NULL.
CREATE FUNCTION pg_temp.sees(p_user UUID, p_sql TEXT) RETURNS TEXT LANGUAGE plpgsql AS $$
DECLARE v TEXT;
BEGIN
    PERFORM set_config('request.jwt.claim.sub', p_user::text, TRUE);
    SET LOCAL ROLE authenticated;
    EXECUTE p_sql INTO v;
    RESET ROLE;
    PERFORM set_config('request.jwt.claim.sub', '', TRUE);
    RETURN v;
END $$;
CREATE FUNCTION pg_temp.join_with(p_family UUID, p_role TEXT, p_user UUID) RETURNS JSONB LANGUAGE plpgsql AS $$
DECLARE v UUID;
BEGIN
    INSERT INTO invite_tokens (family_id, role, token, name)
    VALUES (p_family, p_role::user_role, gen_random_uuid()::text, 'Nickname') RETURNING id INTO v;
    RETURN redeem_invite(v, p_user);
END $$;
-- Every row about this person's own place in the app, except in one family.
CREATE FUNCTION pg_temp.home(p_user UUID, p_except UUID) RETURNS TEXT LANGUAGE sql AS $$
    SELECT concat_ws(' | ',
        (SELECT concat(role, display_name, timezone) FROM users WHERE id = p_user),
        (SELECT string_agg(f::text, ',' ORDER BY id) FROM families f WHERE owner_id = p_user),
        (SELECT string_agg(m::text || COALESCE(s::text, ''), ',' ORDER BY m.id) FROM family_members m
            LEFT JOIN receiver_settings s ON s.family_member_id = m.id
            WHERE m.user_id = p_user AND m.family_id <> p_except)) $$;

DO $$
DECLARE
    v_owner UUID := pg_temp.person('Olive'); v_family UUID := pg_temp.family(v_owner, 'Watched');
    v_mom UUID := pg_temp.person('Mom', '+15005550120');
    v_solo UUID := pg_temp.person('Sol', '+15005550121'); v_solo_family UUID := pg_temp.family(v_solo, 'Just Sol');
    v_receiver UUID := pg_temp.person('Rae'); v_other UUID := pg_temp.family(pg_temp.person('Pat'), 'Rae''s');
    v_stranger UUID := pg_temp.person('Stranger');
    v_me UUID; v_before TEXT; v JSONB; q_family TEXT; q_people TEXT; q_phone TEXT; q_checkin TEXT;
BEGIN
    ASSERT pg_temp.join_with(v_family, 'receiver', v_mom)->>'status' = 'joined';
    ASSERT pg_temp.join_with(v_other, 'receiver', v_receiver)->>'status' = 'joined';
    ASSERT pg_temp.sees(v_solo, format('SELECT set_family_mode(%L, ''solo'')', v_solo_family)) IS NOT NULL;
    INSERT INTO checkins (receiver_id, family_id, source) VALUES (v_mom, v_family, 'app');

    q_family := format('SELECT name FROM families WHERE id = %L', v_family);
    q_people := format('SELECT string_agg(user_id::text, '','') FROM family_members WHERE family_id = %L AND role = ''receiver''', v_family);
    q_phone := format('SELECT phone FROM users WHERE id = %L', v_mom);
    q_checkin := format('SELECT count(*) FROM checkins WHERE family_id = %L AND receiver_id = %L', v_family, v_mom);

    FOREACH v_me IN ARRAY ARRAY[v_solo, v_receiver] LOOP
        ASSERT pg_temp.sees(v_me, q_family) IS NULL AND pg_temp.sees(v_me, q_people) IS NULL
            AND pg_temp.sees(v_me, q_phone) IS NULL AND pg_temp.sees(v_me, q_checkin) = '0', 'nothing before joining';

        v_before := pg_temp.home(v_me, v_family);
        v := pg_temp.join_with(v_family, 'viewer', v_me);
        ASSERT v->>'status' = 'joined' AND v->>'role' = 'viewer', v::text;
        ASSERT pg_temp.home(v_me, v_family) = v_before, 'their own home, role, name and schedule stay';
        ASSERT (SELECT role = 'viewer' AND status = 'active' FROM family_members WHERE family_id = v_family AND user_id = v_me);

        ASSERT pg_temp.sees(v_me, q_family) = 'Watched';
        ASSERT pg_temp.sees(v_me, q_people) = v_mom::text;
        ASSERT pg_temp.sees(v_me, q_phone) = '+15005550120', 'the number to call';
        ASSERT pg_temp.sees(v_me, q_checkin) = '1';

        UPDATE family_members SET status = 'deactivated' WHERE family_id = v_family AND user_id = v_me;
        ASSERT pg_temp.sees(v_me, q_phone) IS NULL AND pg_temp.sees(v_me, q_checkin) = '0', 'nothing once removed';
    END LOOP;
    ASSERT pg_temp.sees(v_stranger, q_family) IS NULL AND pg_temp.sees(v_stranger, q_phone) IS NULL;

    -- A solo owner is watched too: found by the family's mode and owner_id.
    ASSERT pg_temp.join_with(v_solo_family, 'viewer', v_receiver)->>'status' = 'joined';
    ASSERT pg_temp.sees(v_receiver, format('SELECT mode || owner_id FROM families WHERE id = %L', v_solo_family)) = 'solo' || v_solo;
    ASSERT pg_temp.sees(v_receiver, format('SELECT phone FROM users WHERE id = %L', v_solo)) = '+15005550121';
END $$;
