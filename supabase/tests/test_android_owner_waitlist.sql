-- 00061: a signed-in person can add themselves to the waitlist once, and clients can
-- do nothing else with it.
INSERT INTO auth.users (id, email) VALUES
    ('00000000-0000-0000-0000-0000000000a1', 'one@example.test'),
    ('00000000-0000-0000-0000-0000000000a2', 'two@example.test');
INSERT INTO users (id, display_name) VALUES
    ('00000000-0000-0000-0000-0000000000a1', 'One'),
    ('00000000-0000-0000-0000-0000000000a2', 'Two')
ON CONFLICT (id) DO NOTHING;
INSERT INTO families (id, name, owner_id) VALUES
    ('00000000-0000-0000-0000-0000000000f1', 'Test', '00000000-0000-0000-0000-0000000000a1');
INSERT INTO invite_tokens (family_id, token, role) VALUES
    ('00000000-0000-0000-0000-0000000000f1', 'abc123', 'receiver');

-- 'ok', or the SQLSTATE the statement was refused with.
CREATE FUNCTION pg_temp.attempt(p_sql TEXT) RETURNS TEXT LANGUAGE plpgsql AS $$
BEGIN
    EXECUTE p_sql;
    RETURN 'ok';
EXCEPTION WHEN OTHERS THEN
    RETURN SQLSTATE;
END $$;
GRANT EXECUTE ON FUNCTION pg_temp.attempt(TEXT) TO PUBLIC;

SET LOCAL ROLE authenticated;
SELECT set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-0000000000a1', TRUE);
DO $$
BEGIN
    -- RETURNING 1 is what PostgREST adds to an insert that asks for no rows back.
    ASSERT pg_temp.attempt($q$WITH i AS (INSERT INTO android_owner_waitlist (user_id)
        VALUES ('00000000-0000-0000-0000-0000000000a1') RETURNING 1) SELECT COUNT(*) FROM i$q$) = 'ok', 'joins';
    ASSERT pg_temp.attempt($q$INSERT INTO android_owner_waitlist (user_id)
        VALUES ('00000000-0000-0000-0000-0000000000a1')$q$) = '23505', 'joining twice is one row';
    ASSERT pg_temp.attempt($q$INSERT INTO android_owner_waitlist (user_id)
        VALUES ('00000000-0000-0000-0000-0000000000a2')$q$) = '42501', 'cannot add someone else';
    ASSERT pg_temp.attempt($q$INSERT INTO android_owner_waitlist (user_id, created_at)
        VALUES ('00000000-0000-0000-0000-0000000000a1', '2020-01-01')$q$) = '42501', 'cannot choose the date';
    ASSERT pg_temp.attempt('SELECT * FROM android_owner_waitlist') = '42501', 'cannot read';
    ASSERT pg_temp.attempt('UPDATE android_owner_waitlist SET user_id = user_id') = '42501', 'cannot change';
    ASSERT pg_temp.attempt('DELETE FROM android_owner_waitlist') = '42501', 'cannot delete';
    ASSERT jsonb_array_length(export_user_data('00000000-0000-0000-0000-0000000000a1')->'android_owner_waitlist') = 1,
        'the data export has it';
    ASSERT export_user_data('00000000-0000-0000-0000-0000000000a1')->'invite_tokens'->0->>'token' = '[REDACTED]',
        'and the invites to their family, without the tokens';
END $$;

SELECT set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-0000000000a2', TRUE);
DO $$
BEGIN
    ASSERT export_user_data('00000000-0000-0000-0000-0000000000a2')->'android_owner_waitlist' = '[]',
        'and only for the person it is about';
    ASSERT pg_temp.attempt($q$INSERT INTO android_owner_waitlist (user_id)
        VALUES ('00000000-0000-0000-0000-0000000000a2')$q$) = 'ok', 'a second person joins';
END $$;

SET LOCAL ROLE anon;
SELECT set_config('request.jwt.claim.sub', '', TRUE);
DO $$
BEGIN
    ASSERT pg_temp.attempt($q$INSERT INTO android_owner_waitlist (user_id)
        VALUES ('00000000-0000-0000-0000-0000000000a2')$q$) = '42501', 'signed out: cannot add';
    ASSERT pg_temp.attempt('SELECT * FROM android_owner_waitlist') = '42501', 'signed out: cannot read';
END $$;

SET LOCAL ROLE service_role;
DO $$ BEGIN ASSERT (SELECT COUNT(*) FROM android_owner_waitlist) = 2, 'the server counts two people'; END $$;

RESET ROLE;
SELECT set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-0000000000a1', TRUE);
DO $$
BEGIN
    PERFORM delete_user_account('00000000-0000-0000-0000-0000000000a1');
    ASSERT (SELECT array_agg(user_id::text) FROM android_owner_waitlist)
        = ARRAY['00000000-0000-0000-0000-0000000000a2'], 'deleting the account deletes the row';
END $$;
