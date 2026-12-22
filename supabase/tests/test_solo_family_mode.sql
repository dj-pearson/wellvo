-- TOP-016: an owner can check in for themselves in a solo family, and only there.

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
-- A family as the apps create one: the owner has a membership row.
CREATE FUNCTION pg_temp.family(p_owner UUID, p_max_viewers INT DEFAULT 3) RETURNS UUID LANGUAGE plpgsql AS $$
DECLARE v UUID;
BEGIN
    INSERT INTO families (name, owner_id, max_viewers) VALUES ('Test', p_owner, p_max_viewers) RETURNING id INTO v;
    INSERT INTO family_members (family_id, user_id, role, status) VALUES (v, p_owner, 'owner', 'active');
    RETURN v;
END $$;
CREATE FUNCTION pg_temp.join_family(p_family UUID, p_role user_role) RETURNS UUID LANGUAGE plpgsql AS $$
DECLARE v UUID := pg_temp.person();
BEGIN
    INSERT INTO family_members (family_id, user_id, role, status) VALUES (p_family, v, p_role, 'active');
    RETURN v;
END $$;
-- Runs a statement as the app would for that user. Returns the SQLSTATE, or 'ok'.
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
CREATE FUNCTION pg_temp.set_mode(p_user UUID, p_family UUID, p_mode TEXT, p_time TIME DEFAULT NULL, p_tz TEXT DEFAULT NULL)
RETURNS JSONB LANGUAGE plpgsql AS $$
DECLARE v JSONB;
BEGIN
    PERFORM set_config('request.jwt.claim.sub', p_user::text, TRUE);
    SET LOCAL ROLE authenticated;
    v := set_family_mode(p_family, p_mode, p_time, p_tz);
    RESET ROLE;
    PERFORM set_config('request.jwt.claim.sub', '', TRUE);
    RETURN v;
END $$;
CREATE FUNCTION pg_temp.mode_of(p_family UUID) RETURNS TEXT LANGUAGE sql AS
$$ SELECT mode FROM families WHERE id = p_family $$;

-- Every family starts in family mode, also one whose creator asks for solo.
DO $$
DECLARE v_owner UUID := pg_temp.person(); v_family UUID;
BEGIN
    ASSERT pg_temp.mode_of(pg_temp.family(pg_temp.person())) = 'family';
    v_family := gen_random_uuid();
    ASSERT pg_temp.as_user(v_owner, format(
        'INSERT INTO families (id, name, owner_id, mode) VALUES (%L, ''x'', %L, ''solo'')', v_family, v_owner)) = 'ok';
    ASSERT pg_temp.mode_of(v_family) = 'family', 'a client cannot create a solo family directly';
END $$;

-- Who may change the mode, and how.
DO $$
DECLARE
    v_owner UUID := pg_temp.person();
    v_family UUID := pg_temp.family(v_owner);
    v_friend UUID := pg_temp.join_family(v_family, 'viewer');
    v_stranger UUID := pg_temp.person();
    v_call TEXT := format('SELECT set_family_mode(%L, ''solo'')', v_family);
    v_status TEXT := format('SELECT family_mode_status(%L)', v_family);
BEGIN
    ASSERT pg_temp.as_user(v_owner, format('UPDATE families SET mode = ''solo'' WHERE id = %L', v_family)) = '42501',
        'not by writing the column';
    ASSERT pg_temp.as_user(v_friend, v_call) = '42501', 'not a viewer';
    ASSERT pg_temp.as_user(v_stranger, v_call) = '42501', 'not a stranger';
    ASSERT pg_temp.as_user(NULL, v_call) = '42501', 'not without a user';
    ASSERT pg_temp.as_user(v_stranger, v_status) = '42501';
    ASSERT pg_temp.as_user(v_stranger, 'SELECT set_family_mode(gen_random_uuid(), ''solo'')') = '42501',
        'an unknown family looks the same';
    ASSERT NOT has_function_privilege('anon', 'set_family_mode(uuid, text, time, text)', 'EXECUTE');
    ASSERT NOT has_function_privilege('anon', 'family_mode_status(uuid)', 'EXECUTE');
    ASSERT pg_temp.as_user(v_owner, format('SELECT set_family_mode(%L, ''other'')', v_family)) = '22023';
    ASSERT pg_temp.as_user(v_owner, format('SELECT set_family_mode(%L, NULL)', v_family)) = '22023';
    ASSERT pg_temp.mode_of(v_family) = 'family', 'none of that changed it';
    ASSERT pg_temp.as_user(v_owner, v_call) = 'ok';
    ASSERT pg_temp.mode_of(v_family) = 'solo';
    -- The ordinary writes an app makes to its family still work.
    ASSERT pg_temp.as_user(v_owner, format('UPDATE families SET data_retention_days = 90 WHERE id = %L', v_family)) = 'ok';
    ASSERT (SELECT data_retention_days FROM families WHERE id = v_family) = 90;
END $$;

-- A family with someone else checking in cannot become solo.
DO $$
DECLARE v_owner UUID := pg_temp.person(); v_family UUID := pg_temp.family(v_owner);
BEGIN
    PERFORM pg_temp.join_family(v_family, 'receiver');
    ASSERT pg_temp.as_user(v_owner, format('SELECT set_family_mode(%L, ''solo'')', v_family)) = '23514';
    ASSERT NOT EXISTS (SELECT 1 FROM receiver_settings rs JOIN family_members fm ON fm.id = rs.family_member_id
                       WHERE fm.user_id = v_owner);
END $$;

-- What the owner is told, and the schedule that is stored.
DO $$
DECLARE
    v_owner UUID := pg_temp.person(); v_family UUID; v_friend UUID; v JSONB; rs receiver_settings;
BEGIN
    -- An owner without a membership row, as some have.
    INSERT INTO families (name, owner_id) VALUES ('Test', v_owner) RETURNING id INTO v_family;
    v := pg_temp.set_mode(v_owner, v_family, 'solo', '09:15', 'Europe/Paris');
    ASSERT v = jsonb_build_object('family_id', v_family, 'mode', 'solo', 'viewer_count', 0,
        'nobody_to_alert', TRUE, 'checkins_running', TRUE), v::text;
    ASSERT (SELECT role::text || status FROM family_members WHERE user_id = v_owner) = 'owneractive';
    SELECT s.* INTO rs FROM receiver_settings s JOIN family_members fm ON fm.id = s.family_member_id WHERE fm.user_id = v_owner;
    ASSERT rs.checkin_time = '09:15' AND rs.timezone = 'Europe/Paris' AND rs.is_active, rs::text;

    v_friend := pg_temp.join_family(v_family, 'viewer');
    v := pg_temp.set_mode(v_owner, v_family, 'solo');
    ASSERT v->>'viewer_count' = '1' AND v->'nobody_to_alert' = 'false', v::text;
    SELECT s.* INTO rs FROM receiver_settings s JOIN family_members fm ON fm.id = s.family_member_id WHERE fm.user_id = v_owner;
    ASSERT rs.checkin_time = '09:15' AND rs.timezone = 'Europe/Paris', 'a repeat call keeps the schedule';

    UPDATE family_members SET status = 'deactivated' WHERE user_id = v_friend;
    ASSERT pg_temp.set_mode(v_owner, v_family, 'solo')->'nobody_to_alert' = 'true', 'a removed friend does not count';

    -- A pause the user chose is not undone by saving the time again.
    UPDATE receiver_settings SET schedule_paused = TRUE WHERE id = rs.id;
    v := pg_temp.set_mode(v_owner, v_family, 'solo', '10:00');
    ASSERT v->'checkins_running' = 'false', v::text;
    UPDATE receiver_settings SET schedule_paused = FALSE WHERE id = rs.id;
    UPDATE families SET subscription_status = 'expired' WHERE id = v_family;
    ASSERT pg_temp.set_mode(v_owner, v_family, 'solo')->'checkins_running' = 'false', 'an ended subscription sends nothing';

    -- The schedule follows the owner's phone from now on.
    UPDATE users SET timezone = 'Asia/Tokyo' WHERE id = v_owner;
    ASSERT (SELECT timezone FROM receiver_settings WHERE id = rs.id) = 'Asia/Tokyo';
    ASSERT pg_temp.set_mode(v_owner, v_family, 'family')->'nobody_to_alert' = 'false';
    UPDATE users SET timezone = 'Europe/Paris' WHERE id = v_owner;
    ASSERT (SELECT timezone FROM receiver_settings WHERE id = rs.id) = 'Asia/Tokyo', 'not in family mode';
END $$;

-- The time and zone asked for are what is stored, whatever was there before.
DO $$
DECLARE
    v_owner UUID := pg_temp.person(); v_family UUID := pg_temp.family(v_owner); v JSONB; rs receiver_settings;
    v_member UUID := (SELECT id FROM family_members WHERE user_id = v_owner);
BEGIN
    UPDATE users SET timezone = 'Europe/London' WHERE id = v_owner;
    v := pg_temp.set_mode(v_owner, v_family, 'solo', '09:00', 'America/New_York');
    SELECT * INTO rs FROM receiver_settings WHERE family_member_id = v_member;
    ASSERT rs.timezone = 'America/New_York', 'New York is not the default when it was asked for: ' || rs.timezone;

    -- Left from when this person was somebody's receiver: Mondays only, quiet at
    -- nine, alerts off.
    v := pg_temp.set_mode(v_owner, v_family, 'family');
    UPDATE receiver_settings SET schedule_type = 'custom', custom_schedule = '{"mon": "10:00"}', receiver_mode = 'kid',
        escalation_enabled = FALSE, quiet_hours_start = '08:00', quiet_hours_end = '10:00' WHERE id = rs.id;
    v := pg_temp.set_mode(v_owner, v_family, 'solo', '09:00');
    SELECT * INTO rs FROM receiver_settings WHERE id = rs.id;
    ASSERT rs.schedule_type = 'daily' AND rs.checkin_time = '09:00' AND rs.quiet_hours_start IS NULL
        AND rs.quiet_hours_end IS NULL AND rs.escalation_enabled AND rs.receiver_mode = 'standard', rs::text;

    -- What the solo user sets later survives another call.
    UPDATE receiver_settings SET schedule_type = 'weekday_weekend', escalation_enabled = FALSE,
        quiet_hours_start = '22:00', quiet_hours_end = '06:00' WHERE id = rs.id;
    v := pg_temp.set_mode(v_owner, v_family, 'solo', '09:30');
    SELECT * INTO rs FROM receiver_settings WHERE id = rs.id;
    ASSERT rs.schedule_type = 'weekday_weekend' AND rs.checkin_time = '09:30' AND NOT rs.escalation_enabled
        AND rs.quiet_hours_start = '22:00', rs::text;
END $$;

-- A smaller plan takes friends away down to the free one (00066), and never says that
-- someone is alerted when nobody is.
DO $$
DECLARE v_owner UUID := pg_temp.person(); v_family UUID := pg_temp.family(v_owner); v JSONB;
BEGIN
    PERFORM pg_temp.join_family(v_family, 'viewer');
    PERFORM pg_temp.join_family(v_family, 'viewer');
    ASSERT pg_temp.set_mode(v_owner, v_family, 'solo')->>'viewer_count' = '2';
    UPDATE families SET max_viewers = 0 WHERE id = v_family;
    v := pg_temp.set_mode(v_owner, v_family, 'solo');
    ASSERT v->>'viewer_count' = '1' AND v->'nobody_to_alert' = 'false', v::text;
    UPDATE family_members SET status = 'deactivated' WHERE family_id = v_family AND role = 'viewer';
    ASSERT pg_temp.set_mode(v_owner, v_family, 'solo')->'nobody_to_alert' = 'true';
END $$;

-- Prompt and escalation, solo beside family.
DO $$
DECLARE
    v_solo UUID := pg_temp.person(); v_solo_family UUID := pg_temp.family(v_solo);
    v_owner UUID := pg_temp.person(); v_family UUID := pg_temp.family(v_owner);
    v_receiver UUID := pg_temp.join_family(v_family, 'receiver');
    v_request checkin_requests; v_body JSONB; h dispatch_heartbeats;
BEGIN
    PERFORM pg_temp.join_family(v_solo_family, 'viewer');
    INSERT INTO receiver_settings (family_member_id, checkin_time, timezone)
    SELECT id, pg_temp.now_local(), pg_temp.noon_zone() FROM family_members WHERE user_id = v_receiver;
    -- An owner may write any receiver_settings row in their family, their own
    -- included. In family mode that must not make them someone who checks in.
    ASSERT pg_temp.as_user(v_owner, format(
        'INSERT INTO receiver_settings (family_member_id, checkin_time, timezone) SELECT id, %L, %L FROM family_members WHERE user_id = %L',
        pg_temp.now_local(), pg_temp.noon_zone(), v_owner)) = 'ok';
    PERFORM pg_temp.set_mode(v_solo, v_solo_family, 'solo', pg_temp.now_local());

    ASSERT undispatched_checkins() = 2, 'the solo owner and the receiver';
    PERFORM run_dispatch_scheduled_checkins();
    SELECT * INTO h FROM dispatch_heartbeats WHERE job = 'dispatch' ORDER BY id DESC LIMIT 1;
    ASSERT h.due = 2 AND h.enqueued = 2, h::text;
    ASSERT (SELECT array_agg(receiver_id ORDER BY receiver_id) FROM checkin_requests)
         = (SELECT array_agg(x ORDER BY x) FROM unnest(ARRAY[v_solo, v_receiver]) x), 'and not the family-mode owner';

    SELECT * INTO v_request FROM checkin_requests WHERE receiver_id = v_solo;
    ASSERT v_request.requested_by = v_solo, 'send-checkin-notification recognises a solo prompt by this';

    -- The solo owner's own escalation settings count.
    UPDATE receiver_settings SET escalation_enabled = FALSE, reminder_interval_minutes = 7
    WHERE family_member_id = (SELECT id FROM family_members WHERE user_id = v_solo);
    UPDATE checkin_requests SET next_escalation_at = NOW();
    PERFORM run_escalation_tick();
    SELECT * INTO h FROM dispatch_heartbeats WHERE job = 'escalation' ORDER BY id DESC LIMIT 1;
    ASSERT h.due = 1 AND h.enqueued = 1, 'only the family one: ' || h::text;
    UPDATE receiver_settings SET escalation_enabled = TRUE
    WHERE family_member_id = (SELECT id FROM family_members WHERE user_id = v_solo);
    PERFORM run_escalation_tick();
    SELECT * INTO v_request FROM checkin_requests WHERE receiver_id = v_solo;
    ASSERT v_request.escalation_step = 1 AND v_request.next_escalation_at = NOW() + INTERVAL '7 minutes', v_request::text;
    UPDATE checkin_requests SET next_escalation_at = NOW() WHERE id = v_request.id;
    PERFORM run_escalation_tick();
    SELECT body INTO v_body FROM dispatch_outbox
    WHERE checkin_request_id = v_request.id AND path = '/escalation-tick' ORDER BY id DESC LIMIT 1;
    ASSERT v_body->>'escalation_step' = '2' AND v_body->>'owner_id' = v_body->>'receiver_id',
        'escalation-tick recognises a solo step by this: ' || v_body::text;

    -- Snoozing works for the solo owner as for any receiver.
    ASSERT pg_temp.as_user(v_solo, format('SELECT snooze_checkin_request(%L)', v_request.id)) = 'ok';

    -- Switching off calls the open one off, for good.
    PERFORM pg_temp.set_mode(v_solo, v_solo_family, 'family');
    ASSERT (SELECT status FROM checkin_requests WHERE id = v_request.id) = 'expired';
    DELETE FROM checkin_requests;
    ASSERT undispatched_checkins() = 1, 'only the receiver again';
    UPDATE families SET subscription_status = 'expired' WHERE id = v_solo_family;
    UPDATE families SET subscription_status = 'active' WHERE id = v_solo_family;
    ASSERT NOT (SELECT is_active FROM receiver_settings WHERE family_member_id =
        (SELECT id FROM family_members WHERE user_id = v_solo)), 'renewing does not switch it back on';
    -- And on again.
    ASSERT pg_temp.set_mode(v_solo, v_solo_family, 'solo')->'checkins_running' = 'true';
    ASSERT undispatched_checkins() = 2;
END $$;

-- An expired solo family stops, and paying again starts it.
DO $$
DECLARE v_owner UUID := pg_temp.person(); v_family UUID := pg_temp.family(v_owner); v_member UUID;
BEGIN
    PERFORM pg_temp.set_mode(v_owner, v_family, 'solo');
    SELECT id INTO v_member FROM family_members WHERE user_id = v_owner;
    UPDATE families SET subscription_status = 'grace_period', subscription_expires_at = NOW() - INTERVAL '8 days' WHERE id = v_family;
    PERFORM enforce_subscription_grace_period();
    ASSERT NOT (SELECT is_active FROM receiver_settings WHERE family_member_id = v_member);
    UPDATE families SET subscription_status = 'active', subscription_expires_at = NOW() + INTERVAL '30 days' WHERE id = v_family;
    ASSERT (SELECT is_active FROM receiver_settings WHERE family_member_id = v_member);
    -- A smaller plan turns off receivers beyond it, never the solo owner.
    UPDATE families SET max_receivers = 0 WHERE id = v_family;
    ASSERT (SELECT status FROM family_members WHERE id = v_member) = 'active';
END $$;

-- Someone who was a receiver and became the owner is no longer prompted.
DO $$
DECLARE v_owner UUID := pg_temp.person(); v_family UUID := pg_temp.family(v_owner); v_next UUID; v_before INT;
BEGIN
    v_next := pg_temp.join_family(v_family, 'receiver');
    v_before := undispatched_checkins();
    INSERT INTO receiver_settings (family_member_id, checkin_time, timezone)
    SELECT id, pg_temp.now_local(), pg_temp.noon_zone() FROM family_members WHERE user_id = v_next;
    ASSERT undispatched_checkins() = v_before + 1;
    ASSERT pg_temp.as_user(v_owner, format('SELECT transfer_family_ownership(%L, %L)', v_family, v_next)) = 'ok',
        'a family-mode transfer works as before';
    ASSERT undispatched_checkins() = v_before;
END $$;

-- Who may be what in a solo family. The writes are those of installed apps.
DO $$
DECLARE
    v_owner UUID := pg_temp.person(); v_family UUID := pg_temp.family(v_owner);
    v_friend UUID := pg_temp.join_family(v_family, 'viewer');
    v_other UUID := pg_temp.person(); v_invite UUID; v JSONB;
    v_role TEXT := 'UPDATE family_members SET role = %L WHERE family_id = %L AND user_id = %L';
BEGIN
    PERFORM pg_temp.set_mode(v_owner, v_family, 'solo');
    ASSERT pg_temp.as_user(v_owner, format('SELECT transfer_family_ownership(%L, %L)', v_family, v_friend)) = '23514';
    -- The three separate writes of the Android app.
    ASSERT pg_temp.as_user(v_owner, format(v_role, 'owner', v_family, v_friend)) = '23514';
    ASSERT pg_temp.as_user(v_owner, format(v_role, 'viewer', v_family, v_owner)) = '23514';
    ASSERT pg_temp.as_user(v_owner, format(v_role, 'receiver', v_family, v_owner)) = '23514';
    ASSERT pg_temp.as_user(v_owner, format(v_role, 'receiver', v_family, v_friend)) = '23514';
    ASSERT (SELECT array_agg(role ORDER BY role) FROM family_members WHERE family_id = v_family)
        = ARRAY['owner', 'viewer']::user_role[], 'nothing moved';

    INSERT INTO invite_tokens (family_id, role, token) VALUES (v_family, 'receiver', 'solo-receiver') RETURNING id INTO v_invite;
    v := redeem_invite(v_invite, v_other);
    ASSERT v->>'status' = 'limit_reached', v::text;
    ASSERT (SELECT used_by FROM invite_tokens WHERE id = v_invite) IS NULL;
    INSERT INTO invite_tokens (family_id, role, token) VALUES (v_family, 'viewer', 'solo-viewer') RETURNING id INTO v_invite;
    v := redeem_invite(v_invite, v_other);
    ASSERT v->>'status' = 'joined' AND v->>'role' = 'viewer', v::text;
    ASSERT pg_temp.set_mode(v_owner, v_family, 'solo')->>'viewer_count' = '2';

    -- Removing a friend, and deleting the account, still work.
    ASSERT pg_temp.as_user(v_owner, format('DELETE FROM family_members WHERE user_id = %L', v_friend)) = 'ok';
    ASSERT NOT EXISTS (SELECT 1 FROM family_members WHERE user_id = v_friend);
    ASSERT pg_temp.as_user(v_owner, format('SELECT delete_user_account(%L)', v_owner)) = 'ok';
    ASSERT NOT EXISTS (SELECT 1 FROM families WHERE id = v_family);
END $$;

-- A receiver still joins a family as before.
DO $$
DECLARE v_family UUID := pg_temp.family(pg_temp.person()); v_other UUID := pg_temp.person(); v_invite UUID;
BEGIN
    INSERT INTO invite_tokens (family_id, role, token) VALUES (v_family, 'receiver', 'family-receiver') RETURNING id INTO v_invite;
    ASSERT redeem_invite(v_invite, v_other)->>'status' = 'joined';
END $$;

-- The client guards of 00051 are all still on.
DO $$
BEGIN
    ASSERT (SELECT COUNT(*) FROM pg_trigger WHERE tgenabled = 'O' AND tgname IN
        ('families_guard_client_write', 'family_members_guard_client_write', 'checkins_guard_client_write',
         'checkin_requests_guard_client_write', 'users_guard_client_write')) = 5;
END $$;
