-- TOP-024: two requests at once cannot both take the last viewer place.
--
-- Needs two sessions, so the data is committed through dblink and deleted at the end.
-- The database is a throwaway one (run-migration-tests.sh).
CREATE EXTENSION dblink;

DO $$
DECLARE
    v_db TEXT := format('dbname=%L options=%L', current_database(), '-c lock_timeout=10s');
    v_owner UUID := gen_random_uuid(); v_a UUID := gen_random_uuid(); v_b UUID := gen_random_uuid();
    v_family UUID := gen_random_uuid(); v_invite_a UUID := gen_random_uuid(); v_invite_b UUID := gen_random_uuid();
    v JSONB; v_count INT; r RECORD;
BEGIN
    PERFORM dblink_connect('a', v_db), dblink_connect('b', v_db);
    PERFORM dblink_exec('a', format($q$
        INSERT INTO auth.users (id, email) VALUES (%1$L, 'o@example.test'), (%2$L, 'a@example.test'), (%3$L, 'b@example.test');
        INSERT INTO families (id, name, owner_id, mode) VALUES (%4$L, 'Test', %1$L, 'solo');
        INSERT INTO invite_tokens (id, family_id, role, token) VALUES (%5$L, %4$L, 'viewer', 'race-a'), (%6$L, %4$L, 'viewer', 'race-b')
        $q$, v_owner, v_a, v_b, v_family, v_invite_a, v_invite_b));

    -- 1. Two friends accept at the same moment.
    PERFORM dblink_exec('a', 'BEGIN');
    SELECT * INTO v FROM dblink('a', format('SELECT redeem_invite(%L, %L)', v_invite_a, v_a)) AS t(x JSONB);
    ASSERT v->>'status' = 'joined', v::text;
    PERFORM dblink_send_query('b', format('SELECT redeem_invite(%L, %L)', v_invite_b, v_b));
    PERFORM pg_sleep(0.3);
    ASSERT dblink_is_busy('b') = 1, 'the second waits for the first';
    PERFORM dblink_exec('a', 'COMMIT');
    SELECT * INTO v FROM dblink_get_result('b') AS t(x JSONB);
    ASSERT v->>'status' = 'limit_reached', v::text;
    PERFORM * FROM dblink_get_result('b') AS t(x JSONB);
    SELECT * INTO v_count FROM dblink('a', format(
        'SELECT count(*)::int FROM family_members WHERE family_id = %L AND role = ''viewer'' AND status = ''active''', v_family)) AS t(x INT);
    ASSERT v_count = 1, v_count::text;

    -- 2. Two invites are sent at the same moment.
    PERFORM dblink_exec('a', format('DELETE FROM family_members WHERE family_id = %1$L; DELETE FROM invite_tokens WHERE family_id = %1$L', v_family));
    PERFORM dblink_exec('a', 'BEGIN');
    SELECT * INTO v FROM dblink('a', format(
        'SELECT create_viewer_invite(%L, %L, ''A'', ''+15005550161'', ''race-c'', ''200001'')', v_family, v_owner)) AS t(x JSONB);
    ASSERT v->>'status' = 'created', v::text;
    PERFORM dblink_send_query('b', format(
        'SELECT create_viewer_invite(%L, %L, ''B'', ''+15005550162'', ''race-d'', ''200002'')', v_family, v_owner));
    PERFORM pg_sleep(0.3);
    ASSERT dblink_is_busy('b') = 1;
    PERFORM dblink_exec('a', 'COMMIT');
    SELECT * INTO v FROM dblink_get_result('b') AS t(x JSONB);
    ASSERT v->>'status' = 'limit_reached' AND v->>'pending_count' = '1', v::text;
    PERFORM * FROM dblink_get_result('b') AS t(x JSONB);

    -- 3. A friend accepts while the owner sends them a new invite: no deadlock, and the
    -- place is taken once. The accepting side holds the invite and waits for the family.
    SELECT * INTO v_invite_a FROM dblink('a', format('SELECT id FROM invite_tokens WHERE family_id = %L', v_family)) AS t(x UUID);
    PERFORM dblink_exec('a', 'BEGIN');
    PERFORM * FROM dblink('a', format('SELECT 1 FROM families WHERE id = %L FOR UPDATE', v_family)) AS t(x INT);
    PERFORM dblink_send_query('b', format('SELECT redeem_invite(%L, %L)', v_invite_a, v_a));
    PERFORM pg_sleep(0.3);
    ASSERT dblink_is_busy('b') = 1;
    SELECT * INTO v FROM dblink('a', format(
        'SELECT create_viewer_invite(%L, %L, ''A'', ''+15005550161'', ''race-e'', ''200003'')', v_family, v_owner)) AS t(x JSONB);
    ASSERT v->>'status' = 'created', v::text;
    PERFORM dblink_exec('a', 'COMMIT');
    SELECT * INTO v FROM dblink_get_result('b') AS t(x JSONB);
    ASSERT v->>'status' = 'joined', v::text;
    PERFORM * FROM dblink_get_result('b') AS t(x JSONB);
    SELECT * INTO v_count FROM dblink('a', format(
        'SELECT count(*)::int FROM invite_tokens WHERE family_id = %L AND used_by IS NULL AND expires_at > NOW()', v_family)) AS t(x INT);
    ASSERT v_count = 0, 'the new invite is moot once they joined';

    PERFORM dblink_exec('a', format('DELETE FROM auth.users WHERE id IN (%L, %L, %L)', v_owner, v_a, v_b));
    PERFORM dblink_disconnect('a'), dblink_disconnect('b');
END $$;
