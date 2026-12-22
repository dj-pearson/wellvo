-- Daily OK: Internal database jobs run only as the server.
-- Migration: 00068_server_only_functions (story TOP-021)
--
-- WHAT CHANGES
-- EXECUTE on each function below is limited to its owner, service_role and the
-- role that owns its cron job. No function body, signature or schedule changes.
--
-- HOW THE LIST WAS MADE
-- Every function in public after migration 00066, with its callers in ios/,
-- android/, website/ and edge-functions/, in RLS policies, column defaults, CHECK
-- constraints, views, triggers and other functions. iOS calls were also read at
-- the 1.0.8 and 1.0.9 commits.
--
-- LEFT AS THEY WERE
--   * Called by an app: export_user_data, delete_user_account, has_apple_identity,
--     acknowledge_alert, snooze_checkin_request, transfer_family_ownership.
--   * For the signed-in owner (00065): family_mode_status, set_family_mode.
--   * Used in RLS policies, which run them as the querying role: is_family_owner,
--     is_family_member, user_family_ids, is_system_admin.
--   * Used by the triggers that check client writes, as the writing role:
--     is_client_role, auth_verified_phone, phones_match (and is_family_member).
--   * Rules with no data access that client-started work shares with the jobs:
--     is_valid_timezone, member_checks_in, subscription_allows_checkins,
--     solo_free_viewers, family_viewer_limit.
--   * Trigger functions. Postgres does not let them be called directly.
--   * Functions already limited by an earlier migration.
--
-- DEFAULT PRIVILEGES ARE NOT CHANGED, on purpose. New functions get EXECUTE for
-- PUBLIC from a built-in default that can only be turned off for a role in all
-- schemas at once, not for public alone. That would also reach extensions and
-- Supabase objects this role creates later. Instead,
-- supabase/tests/test_client_function_access.sql fails on any function that anon
-- or authenticated can run and that is not on its list.
--
-- BACKWARD-COMPATIBLE (CLAUDE.md, section A): no released app calls any of these.
-- Safe to replay.

BEGIN;

DO $$
DECLARE
    v_functions CONSTANT TEXT[] := ARRAY[
        -- Run by pg_cron, directly or through a run_ wrapper (00060).
        'public.dispatch_scheduled_checkins()',
        'public.escalation_tick()',
        'public.expire_old_requests()',
        'public.enforce_subscription_grace_period()',
        'public.enforce_data_retention()',
        'public.detect_checkin_time_drift()',
        'public.cleanup_old_location_data()',
        'public.check_geofence_alerts()',
        'public.check_low_battery_alerts()',
        'public.check_stale_heartbeats()',
        'public.dispatch_caregiver_digests()',
        'public.cleanup_blog_post_revisions()',
        'public.blog_detect_content_decay()',
        -- Called by the edge server, as service_role.
        'public.claim_next_blog_title()',
        'public.snapshot_blog_post_revision(uuid, uuid, text, uuid)'
    ];
    v_name TEXT;
    v_function REGPROCEDURE;
    v_role TEXT;
BEGIN
    FOREACH v_name IN ARRAY v_functions LOOP
        v_function := v_name::regprocedure;
        EXECUTE format('REVOKE EXECUTE ON FUNCTION %s FROM PUBLIC, anon, authenticated', v_function);
        EXECUTE format('GRANT EXECUTE ON FUNCTION %s TO service_role', v_function);

        -- A job runs as the role that scheduled it. That is normally the owner of
        -- the function, which needs no grant; if it is not, the job must keep running.
        FOR v_role IN
            SELECT DISTINCT r.rolname
            FROM cron.job j
            JOIN pg_roles r ON r.rolname = j.username
            JOIN pg_proc p ON p.oid = v_function
            WHERE j.command ~ ('\m(run_)?' || p.proname || '\s*\(')
              AND NOT has_function_privilege(r.oid, p.oid, 'EXECUTE')
        LOOP
            EXECUTE format('GRANT EXECUTE ON FUNCTION %s TO %I', v_function, v_role);
        END LOOP;

        -- REVOKE by a role that does not own the function only warns.
        IF has_function_privilege('anon', v_function, 'EXECUTE')
           OR has_function_privilege('authenticated', v_function, 'EXECUTE') THEN
            RAISE EXCEPTION 'EXECUTE on % was not limited', v_function
                USING HINT = format('Run this migration as %s or a superuser.',
                                    (SELECT proowner::regrole FROM pg_proc WHERE oid = v_function));
        END IF;
    END LOOP;
END $$;

COMMIT;
