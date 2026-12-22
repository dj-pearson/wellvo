-- TOP-021: which functions the apps may run, and which only the server may.
--
-- If this fails because of a function you added: when no app calls it, end your
-- migration with
--     REVOKE EXECUTE ON FUNCTION name(args) FROM PUBLIC, anon, authenticated;
--     GRANT EXECUTE ON FUNCTION name(args) TO service_role;
-- (all three names: Supabase grants anon and authenticated separately). When an
-- app, an RLS policy or a write trigger needs it, add it below with the reason.

CREATE TEMP TABLE client_function (sig TEXT PRIMARY KEY, anon BOOLEAN NOT NULL, why TEXT NOT NULL);
INSERT INTO client_function VALUES
    ('export_user_data(uuid)',                        TRUE,  'iOS, Android'),
    ('delete_user_account(uuid)',                     TRUE,  'iOS, Android'),
    ('has_apple_identity(uuid)',                      FALSE, 'iOS'),
    ('acknowledge_alert(uuid,boolean)',               TRUE,  'iOS'),
    ('snooze_checkin_request(uuid,integer)',          FALSE, 'iOS'),
    ('transfer_family_ownership(uuid,uuid)',          TRUE,  'iOS'),
    ('family_mode_status(uuid)',                      FALSE, 'solo mode, family owner'),
    ('set_family_mode(uuid,text,time without time zone,text)', FALSE, 'solo mode, family owner'),
    ('is_family_owner(uuid)',                         TRUE,  'RLS'),
    ('is_family_member(uuid)',                        TRUE,  'RLS'),
    ('user_family_ids()',                             TRUE,  'RLS'),
    ('is_system_admin()',                             TRUE,  'RLS'),
    ('is_client_role()',                              TRUE,  'write triggers'),
    ('auth_verified_phone()',                         TRUE,  'write trigger on users'),
    ('phones_match(text,text)',                       TRUE,  'write trigger on users'),
    ('is_valid_timezone(text)',                       TRUE,  'rule, no data access'),
    ('member_checks_in(user_role,uuid,uuid,text)',    TRUE,  'rule, no data access'),
    ('subscription_allows_checkins(subscription_status,timestamp with time zone)', TRUE, 'rule, no data access'),
    ('solo_free_viewers()',                           TRUE,  'rule, no data access'),
    ('family_viewer_limit(text,integer)',             TRUE,  'rule, no data access');

-- What 00068 limited. Everything else is covered by the comparison below.
CREATE TEMP TABLE server_function (sig TEXT PRIMARY KEY);
INSERT INTO server_function VALUES
    ('dispatch_scheduled_checkins()'), ('escalation_tick()'), ('expire_old_requests()'),
    ('enforce_subscription_grace_period()'), ('enforce_data_retention()'), ('detect_checkin_time_drift()'),
    ('cleanup_old_location_data()'), ('check_geofence_alerts()'), ('check_low_battery_alerts()'),
    ('check_stale_heartbeats()'), ('dispatch_caregiver_digests()'), ('cleanup_blog_post_revisions()'),
    ('blog_detect_content_decay()'), ('claim_next_blog_title()'),
    ('snapshot_blog_post_revision(uuid,uuid,text,uuid)');

-- Every function in public except an extension's own and trigger functions, which
-- cannot be called directly.
CREATE TEMP VIEW app_function AS
SELECT p.oid, p.oid::regprocedure::text AS sig, p.proname FROM pg_proc p
WHERE p.pronamespace = 'public'::regnamespace
  AND p.prorettype NOT IN ('trigger'::regtype, 'event_trigger'::regtype)
  AND NOT EXISTS (SELECT 1 FROM pg_depend d WHERE d.classid = 'pg_proc'::regclass AND d.objid = p.oid AND d.deptype = 'e');

-- Differences between the list and the database, in both directions.
CREATE FUNCTION pg_temp.differences() RETURNS TEXT LANGUAGE sql AS $$
    SELECT string_agg(format('%s %s %s', r, CASE WHEN has THEN 'can run unlisted' ELSE 'cannot run listed' END, sig), '; ' ORDER BY sig, r)
    FROM (
        SELECT r, COALESCE(f.sig, c.sig) AS sig,
               COALESCE(has_function_privilege(r, f.oid, 'EXECUTE'), FALSE) AS has,
               COALESCE(r = 'authenticated' OR c.anon, FALSE) AND c.sig IS NOT NULL AS listed
        FROM unnest(ARRAY['anon', 'authenticated']) r
        CROSS JOIN (app_function f FULL JOIN client_function c ON c.sig = f.sig)
    ) x WHERE has <> listed $$;

DO $$
BEGIN
    ASSERT pg_temp.differences() IS NULL, pg_temp.differences();

    -- The comparison notices a new function, whichever way it was half closed.
    CREATE FUNCTION public.top021_new(INT) RETURNS INT LANGUAGE sql AS 'SELECT 1';
    ASSERT pg_temp.differences() = 'anon can run unlisted top021_new(integer); authenticated can run unlisted top021_new(integer)',
        'new: ' || COALESCE(pg_temp.differences(), 'not noticed');
    REVOKE EXECUTE ON FUNCTION public.top021_new(INT) FROM PUBLIC;
    ASSERT pg_temp.differences() IS NOT NULL, 'closed for PUBLIC only';
    REVOKE EXECUTE ON FUNCTION public.top021_new(INT) FROM anon, authenticated;
    ASSERT pg_temp.differences() IS NULL, 'closed: ' || pg_temp.differences();
    -- An overload of a listed name is a different function.
    CREATE FUNCTION public.is_family_owner(INT) RETURNS INT LANGUAGE sql AS 'SELECT 1';
    ASSERT pg_temp.differences() LIKE '%unlisted is_family_owner(integer)%', 'overload';
    DROP FUNCTION public.is_family_owner(INT), public.top021_new(INT);
    -- And one an app needs that was closed or dropped.
    REVOKE EXECUTE ON FUNCTION acknowledge_alert(UUID, BOOLEAN) FROM PUBLIC, authenticated;
    ASSERT pg_temp.differences() = 'authenticated cannot run listed acknowledge_alert(uuid,boolean)', 'closed by mistake';
    GRANT EXECUTE ON FUNCTION acknowledge_alert(UUID, BOOLEAN) TO PUBLIC, authenticated;
    ASSERT pg_temp.differences() IS NULL;
END $$;

-- Anything pg_cron runs is the server's, also when a later migration adds the job.
DO $$
DECLARE v TEXT; n INT;
BEGIN
    SELECT string_agg(j.jobname || ': ' || f.sig, ', ') FILTER (WHERE c.sig IS NOT NULL), COUNT(*) INTO v, n
    FROM cron.job j JOIN app_function f ON j.command ~ ('\m' || f.proname || '\s*\(')
    LEFT JOIN client_function c ON c.sig = f.sig;
    ASSERT n >= 18, 'jobs matched to functions: ' || n;
    ASSERT v IS NULL, 'a cron function is listed for clients: ' || v;
END $$;

-- -----------------------------------------------------------------------------
-- What the apps call still works as a signed-in user, with the parameter names
-- they send (PostgREST calls by name).
-- -----------------------------------------------------------------------------
CREATE FUNCTION pg_temp.person() RETURNS UUID LANGUAGE plpgsql AS $$
DECLARE v UUID := gen_random_uuid();
BEGIN
    INSERT INTO auth.users (id, email) VALUES (v, v || '@example.test');
    RETURN v;
END $$;
-- Runs a query as that role and user. Returns its first column, or the SQLSTATE and message.
CREATE FUNCTION pg_temp.run_as(p_role TEXT, p_user UUID, p_sql TEXT) RETURNS TEXT LANGUAGE plpgsql AS $$
DECLARE v TEXT;
BEGIN
    PERFORM set_config('request.jwt.claim.sub', COALESCE(p_user::text, ''), TRUE);
    EXECUTE format('SET LOCAL ROLE %I', p_role);
    BEGIN
        EXECUTE p_sql INTO v;
    EXCEPTION WHEN OTHERS THEN
        v := 'error ' || SQLSTATE || ' ' || SQLERRM;
    END;
    RESET ROLE;
    PERFORM set_config('request.jwt.claim.sub', '', TRUE);
    RETURN v;
END $$;

DO $$
DECLARE
    v_owner UUID := pg_temp.person(); v_friend UUID := pg_temp.person(); v_mum UUID := pg_temp.person();
    v_family UUID; v_solo UUID; v_request UUID; v_alert UUID; v TEXT; t RECORD; n INT := 0;
BEGIN
    INSERT INTO families (name, owner_id, max_viewers) VALUES ('Test', v_owner, 3) RETURNING id INTO v_family;
    INSERT INTO family_members (family_id, user_id, role, status) VALUES
        (v_family, v_owner, 'owner', 'active'), (v_family, v_friend, 'viewer', 'active'), (v_family, v_mum, 'receiver', 'active');
    INSERT INTO checkin_requests (family_id, receiver_id, requested_by, next_escalation_at)
        VALUES (v_family, v_mum, v_owner, NOW()) RETURNING id INTO v_request;
    INSERT INTO alerts (family_id, receiver_id, type, title, message)
        VALUES (v_family, v_mum, 'missed_checkin', 'x', 'x') RETURNING id INTO v_alert;
    INSERT INTO auth.identities (user_id, provider, provider_id) VALUES (v_owner, 'apple', 'x');

    -- Nobody signed in: no app RPC does anything. A snooze would put off an alert.
    FOREACH v IN ARRAY ARRAY[
        format('SELECT snooze_checkin_request(%L, 60)', v_request),
        format('SELECT has_apple_identity(%L)', v_owner),
        format('SELECT acknowledge_alert(%L, false)', v_alert),
        format('SELECT export_user_data(%L)', v_mum),
        format('SELECT delete_user_account(%L)', v_mum),
        format('SELECT transfer_family_ownership(%L, %L)', v_family, v_friend)] LOOP
        ASSERT pg_temp.run_as('anon', NULL, v) LIKE 'error %', 'anon: ' || v;
    END LOOP;
    ASSERT (SELECT snooze_count = 0 AND snoozed_until IS NULL FROM checkin_requests WHERE id = v_request), 'snoozed by nobody';

    v := pg_temp.run_as('authenticated', v_mum, format(
        'SELECT snooze_count FROM snooze_checkin_request(p_request_id => %L, p_minutes => 15)', v_request));
    ASSERT v = '1', 'snooze: ' || v;
    v := pg_temp.run_as('authenticated', v_owner, format(
        'SELECT acknowledged_by FROM acknowledge_alert(p_alert_id => %L, p_release => false)', v_alert));
    ASSERT v = v_owner::text, 'acknowledge: ' || v;
    v := pg_temp.run_as('authenticated', v_owner, format('SELECT has_apple_identity(p_user_id => %L)', v_owner));
    ASSERT v = 'true', 'apple: ' || v;
    v := pg_temp.run_as('authenticated', v_mum, format(
        'SELECT export_user_data(p_user_id => %L)->''user''->>''id''', v_mum));
    ASSERT v = v_mum::text, 'export: ' || v;
    v := pg_temp.run_as('authenticated', v_owner, 'SELECT is_system_admin()');
    ASSERT v = 'false', 'admin: ' || v;

    INSERT INTO families (name, owner_id) VALUES ('Solo', v_friend) RETURNING id INTO v_solo;
    INSERT INTO family_members (family_id, user_id, role, status) VALUES (v_solo, v_friend, 'owner', 'active');
    v := pg_temp.run_as('authenticated', v_friend, format(
        'SELECT set_family_mode(%L, ''solo'', ''09:00'', ''America/New_York'')->>''mode''', v_solo));
    ASSERT v = 'solo', 'set mode: ' || v;
    v := pg_temp.run_as('authenticated', v_friend, format('SELECT family_mode_status(%L)->>''mode''', v_solo));
    ASSERT v = 'solo', 'mode: ' || v;

    -- The writes the apps make directly go through RLS and the guard triggers.
    v := pg_temp.run_as('authenticated', v_mum, format(
        'INSERT INTO checkins (receiver_id, family_id) VALUES (%L, %L) RETURNING family_id', v_mum, v_family));
    ASSERT v = v_family::text, 'check-in: ' || v;
    v := pg_temp.run_as('authenticated', v_mum, format(
        'UPDATE users SET timezone = ''Europe/Paris'', phone = ''+15555550100'' WHERE id = %L RETURNING timezone', v_mum));
    ASSERT v = 'Europe/Paris', 'profile: ' || v;
    v := pg_temp.run_as('authenticated', v_owner, format(
        'UPDATE families SET name = ''New'' WHERE id = %L RETURNING name', v_family));
    ASSERT v = 'New', 'family: ' || v;
    v := pg_temp.run_as('authenticated', v_owner, format(
        'INSERT INTO checkin_requests (family_id, receiver_id, requested_by, type) '
        'VALUES (%L, %L, %L, ''on_demand'') RETURNING type', v_family, v_mum, v_owner));
    ASSERT v = 'on_demand', 'request: ' || v;

    -- Every policy can be evaluated by the role that reads the table.
    FOR t IN SELECT c.oid::regclass AS name, r FROM pg_class c, unnest(ARRAY['anon', 'authenticated']) r
             WHERE c.relnamespace = 'public'::regnamespace AND c.relkind = 'r'
               AND has_table_privilege(r, c.oid, 'SELECT') LOOP
        v := pg_temp.run_as(t.r, CASE WHEN t.r = 'authenticated' THEN v_owner END,
                            format('SELECT COUNT(*) FROM %s', t.name));
        ASSERT v NOT LIKE 'error%', format('%s reading %s: %s', t.r, t.name, v);
        n := n + 1;
    END LOOP;
    ASSERT n > 40, 'tables read: ' || n;

    -- Last, because they change who is in the family.
    v := pg_temp.run_as('authenticated', v_owner, format(
        'SELECT transfer_family_ownership(p_family_id => %L, p_new_owner_user_id => %L)', v_family, v_friend));
    ASSERT v NOT LIKE 'error%' AND (SELECT owner_id FROM families WHERE id = v_family) = v_friend, 'transfer: ' || v;
    v := pg_temp.run_as('authenticated', v_mum, format('SELECT delete_user_account(p_user_id => %L)', v_mum));
    ASSERT v = 'true' AND NOT EXISTS (SELECT 1 FROM auth.users WHERE id = v_mum), 'delete: ' || v;
END $$;

-- -----------------------------------------------------------------------------
-- The server functions, called for real. The test runs as a superuser, which
-- skips privilege checks, so the job owner here is an ordinary role.
-- -----------------------------------------------------------------------------
CREATE FUNCTION pg_temp.call(p_sig TEXT) RETURNS TEXT LANGUAGE sql AS $$
    SELECT CASE WHEN p_sig LIKE '%()' THEN 'SELECT ' || p_sig
                ELSE 'SELECT snapshot_blog_post_revision(NULL, NULL, NULL, NULL)' END $$;
DO $$
DECLARE f RECORD; r TEXT; v TEXT;
BEGIN
    FOR f IN SELECT sig FROM server_function LOOP
        ASSERT f.sig::regprocedure::text = f.sig, f.sig;
        FOREACH r IN ARRAY ARRAY['anon', 'authenticated'] LOOP
            v := pg_temp.run_as(r, NULL, pg_temp.call(f.sig));
            ASSERT v LIKE 'error 42501 permission denied for function%', format('%s %s: %s', r, f.sig, v);
        END LOOP;
        v := pg_temp.run_as('service_role', NULL, pg_temp.call(f.sig));
        ASSERT v IS NULL OR v NOT LIKE '%permission denied%', format('service_role %s: %s', f.sig, v);
        ASSERT f.sig LIKE 'snapshot%' OR v IS NULL OR v NOT LIKE 'error%', format('service_role %s: %s', f.sig, v);
    END LOOP;
    -- Every other function the edge server calls by name.
    FOREACH r IN ARRAY ARRAY['admin_dashboard_metrics', 'admin_daily_timeseries', 'apply_app_store_notification',
        'dispatch_health', 'acknowledge_from_email', 'create_viewer_invite', 'list_family_viewers', 'revoke_viewer_invite',
        'remove_family_viewer', 'start_invite_nudge', 'link_apple_identity', 'pairing_code_retry_after',
        'record_app_store_transaction', 'active_app_store_addons', 'increment_max_receivers', 'increment_max_viewers',
        'request_text_receiver', 'untold_text_consents', 'email_address_for', 'redeem_invite', 'text_channel_for',
        'move_text_receiver_to_app', 'accept_text_consent', 'claim_sms_inbound', 'text_context', 'account_for_phone', 'record_sms_opt_out',
        'record_sms_opt_in', 'claim_departure_notice'] LOOP
        ASSERT (SELECT bool_and(has_function_privilege('service_role', oid, 'EXECUTE')) FROM app_function WHERE proname = r),
            'service_role ' || r;
    END LOOP;
END $$;

-- A job whose role does not own the function keeps running after the migration.
\set body `sed -n '/^DO \$\$/,/^END \$\$;/p' supabase/migrations/00068_server_only_functions.sql`
CREATE TEMP TABLE migration AS SELECT :'body'::text AS body;
CREATE FUNCTION public.top021_migrate(p TEXT) RETURNS TEXT LANGUAGE plpgsql AS $$ BEGIN EXECUTE p; RETURN NULL; END $$;
REVOKE EXECUTE ON FUNCTION public.top021_migrate(TEXT) FROM PUBLIC, anon, authenticated;
CREATE ROLE test_other_cron NOSUPERUSER;
CREATE ROLE test_cron_owner NOSUPERUSER BYPASSRLS;
DO $$
BEGIN
    ASSERT (SELECT body FROM migration) LIKE 'DO %END %;', 'block not found in the migration';
    ASSERT NOT has_function_privilege('test_other_cron', 'escalation_tick()', 'EXECUTE');
    UPDATE cron.job SET username = 'test_other_cron' WHERE jobname IN ('escalation-tick', 'expire-old-requests');
    EXECUTE (SELECT body FROM migration);
    ASSERT has_function_privilege('test_other_cron', 'escalation_tick()', 'EXECUTE'), 'through its wrapper';
    ASSERT has_function_privilege('test_other_cron', 'expire_old_requests()', 'EXECUTE'), 'direct';
    ASSERT NOT has_function_privilege('test_other_cron', 'enforce_data_retention()', 'EXECUTE'), 'only its own jobs';
    ASSERT pg_temp.differences() IS NULL, pg_temp.differences();
END $$;

-- The usual case: one role owns the functions and the jobs. Every job runs.
GRANT USAGE, CREATE ON SCHEMA public TO test_cron_owner;
GRANT USAGE ON SCHEMA auth, net TO test_cron_owner;
GRANT ALL ON ALL TABLES IN SCHEMA public, auth, net TO test_cron_owner;
GRANT ALL ON ALL SEQUENCES IN SCHEMA public, net TO test_cron_owner;
DO $$
DECLARE f RECORD; j RECORD; v TEXT; n INT := 0;
BEGIN
    FOR f IN SELECT sig FROM app_function LOOP
        EXECUTE format('ALTER FUNCTION %s OWNER TO test_cron_owner', f.sig);
    END LOOP;
    UPDATE cron.job SET username = 'test_cron_owner';
    ASSERT pg_temp.differences() IS NULL, 'a new owner opens nothing: ' || pg_temp.differences();

    -- The migration as an ordinary role that owns the functions, not a superuser.
    -- It needs to see each job; one that belongs to another role stops it. A role
    -- that bypasses row security sees them all.
    ALTER ROLE test_cron_owner NOBYPASSRLS;
    GRANT USAGE ON SCHEMA cron TO test_cron_owner;
    GRANT SELECT ON cron.job TO test_cron_owner;
    GRANT EXECUTE ON FUNCTION escalation_tick(), claim_next_blog_title() TO PUBLIC, authenticated;
    UPDATE cron.job SET username = 'test_other_cron' WHERE jobname = 'check-stale-heartbeats';
    v := pg_temp.run_as('test_cron_owner', NULL, format('SELECT public.top021_migrate(%L)', (SELECT body FROM migration)));
    ASSERT v LIKE 'error P0001 test_cron_owner cannot see a cron job that runs check_stale_heartbeats()', 'hidden job: ' || COALESCE(v, 'not noticed');
    ASSERT has_function_privilege('authenticated', 'escalation_tick()', 'EXECUTE'), 'refused whole';
    UPDATE cron.job SET username = 'test_cron_owner';
    v := pg_temp.run_as('test_cron_owner', NULL, format('SELECT public.top021_migrate(%L)', (SELECT body FROM migration)));
    ASSERT v IS NULL AND pg_temp.differences() IS NULL, format('as the owner: %s %s', v, pg_temp.differences());
    ALTER ROLE test_cron_owner BYPASSRLS;

    DELETE FROM dispatch_heartbeats;
    FOR j IN SELECT jobname, username, command FROM cron.job LOOP
        -- run_as reads a result, so the plain DELETE jobs need something to return.
        v := pg_temp.run_as(j.username, NULL,
                            j.command || CASE WHEN j.command LIKE 'DELETE%' THEN ' RETURNING NULL' ELSE '' END);
        ASSERT v IS NULL OR v NOT LIKE 'error%', j.jobname || ': ' || v;
        n := n + 1;
    END LOOP;
    ASSERT n >= 21, 'jobs run: ' || n;
    ASSERT (SELECT COUNT(DISTINCT job) FROM dispatch_heartbeats) = 2, 'dispatch and escalation ran';
END $$;
