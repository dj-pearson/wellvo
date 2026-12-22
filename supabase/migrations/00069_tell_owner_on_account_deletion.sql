-- Daily OK: Tell the owner when someone in the family deletes their account.
-- Migration: 00069_tell_owner_on_account_deletion (story TOP-026)
--
-- WHY
-- Deleting an account removes the person, their schedule and their open check-ins.
-- The owner saw nothing, and could read the silence as "no missed check-ins".
--
-- WHAT CHANGES
--   * departure_notices: one row per family the person was active in and did not own.
--     Holds their name, because the account is gone by the time the owner is told.
--     Deleted once the owner has been told, and after 3 days at the latest.
--   * delete_user_account(): 00049's body, plus
--       - writes the notices in the same transaction and sends them on commit, so it
--         does not matter which app asked, or whether it is still running;
--       - hands check-ins that this person started for others to the family's owner.
--         requested_by cascades, so a former owner who left took other people's open
--         check-ins along, and nobody was alerted about those.
--   * claim_departure_notice(): what the edge function may send, once at a time.
--   * retry-departure-notices: tries the ones that did not get through again.
--
-- WHAT ERASURE ALREADY DID, now covered by test_00069_departure_notices.sql
--   * Open check-in requests, their escalation, outbox rows and logged prompts cascade.
--   * A text receiver's consent cascades; the STOP list is kept (00064).
--   * An owner's family cascades, with every membership in it. Nobody is told then:
--     there is no owner left to tell.
--
-- BACKWARD-COMPATIBLE (CLAUDE.md, section A): one new table, two new functions and a
-- job, one body replaced with an identical signature. If it runs before the edge
-- functions are deployed, /member-left answers 404 and the job tries again. Safe to
-- replay.

BEGIN;

CREATE TABLE IF NOT EXISTS departure_notices (
    id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
    family_id UUID NOT NULL REFERENCES families(id) ON DELETE CASCADE,
    name TEXT NOT NULL,
    role user_role NOT NULL,
    -- The owner had text alerts on for this person.
    sms_enabled BOOLEAN NOT NULL DEFAULT FALSE,
    -- "Overdue" timers about this person on the owner's Lock Screen, to be ended.
    live_activity_tokens TEXT[] NOT NULL DEFAULT '{}',
    last_attempt_at TIMESTAMPTZ,
    created_at TIMESTAMPTZ NOT NULL DEFAULT NOW()
);
CREATE INDEX IF NOT EXISTS idx_departure_notices_family ON departure_notices(family_id);

-- RLS on with no policy, and no table grants either: server-side only.
ALTER TABLE departure_notices ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON TABLE departure_notices FROM PUBLIC, anon, authenticated;
GRANT SELECT, DELETE ON TABLE departure_notices TO service_role;

CREATE OR REPLACE FUNCTION delete_user_account(p_user_id UUID)
RETURNS BOOLEAN
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = public, pg_temp AS $$
DECLARE
    v_notices UUID[];
    v_notice UUID;
BEGIN
    IF auth.uid() IS NULL THEN
        RAISE EXCEPTION 'Not authenticated';
    END IF;
    IF auth.uid() != p_user_id THEN
        RAISE EXCEPTION 'Unauthorized';
    END IF;

    -- Before anything is deleted. A repeated call finds no membership, so the owner
    -- is told once.
    WITH notices AS (
        INSERT INTO departure_notices (family_id, name, role, sms_enabled, live_activity_tokens)
        SELECT m.family_id, u.display_name, m.role, COALESCE(rs.sms_escalation_enabled, FALSE),
               ARRAY(SELECT t.push_token FROM live_activity_push_tokens t
                     WHERE t.family_id = m.family_id AND t.receiver_id = m.user_id
                       AND t.token_type = 'update' AND t.is_active)
        FROM family_members m
        JOIN families f ON f.id = m.family_id
        JOIN users u ON u.id = m.user_id
        LEFT JOIN receiver_settings rs ON rs.family_member_id = m.id AND m.role = 'receiver'
        WHERE m.user_id = p_user_id AND m.status = 'active' AND f.owner_id <> p_user_id
        RETURNING id
    )
    SELECT array_agg(id) INTO v_notices FROM notices;

    UPDATE checkin_requests cr SET requested_by = f.owner_id
    FROM families f
    WHERE f.id = cr.family_id AND cr.requested_by = p_user_id
      AND cr.receiver_id <> p_user_id AND f.owner_id <> p_user_id;

    -- Explicit deletes for tables keyed off the public.users row.
    DELETE FROM push_tokens WHERE user_id = p_user_id;
    DELETE FROM checkins WHERE receiver_id = p_user_id;
    DELETE FROM notification_log WHERE user_id = p_user_id;
    DELETE FROM family_members WHERE user_id = p_user_id;
    DELETE FROM families WHERE owner_id = p_user_id;
    DELETE FROM users WHERE id = p_user_id;

    -- The Supabase Auth identity (00049). Also cascades away any residual
    -- public.users row.
    DELETE FROM auth.users WHERE id = p_user_id;

    FOREACH v_notice IN ARRAY COALESCE(v_notices, '{}') LOOP
        BEGIN
            PERFORM post_dispatch('/member-left', jsonb_build_object('notice_id', v_notice));
        EXCEPTION WHEN OTHERS THEN
            -- Never a reason to keep the account: the job sends it later.
            RAISE WARNING 'departure notice % not sent yet (%): %', v_notice, SQLSTATE, SQLERRM;
        END;
    END LOOP;

    RETURN TRUE;
END;
$$;

-- send:  tell owner_id now
-- busy:  another attempt started less than 2 minutes ago
-- gone:  told already, or the family no longer exists
-- The owner is read now, not stored: the family may have a new one.
CREATE OR REPLACE FUNCTION claim_departure_notice(p_notice_id UUID)
RETURNS JSONB
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = public, pg_temp AS $$
DECLARE
    v_notice departure_notices;
BEGIN
    UPDATE departure_notices SET last_attempt_at = NOW()
    WHERE id = p_notice_id
      AND (last_attempt_at IS NULL OR last_attempt_at < NOW() - INTERVAL '2 minutes')
    RETURNING * INTO v_notice;
    IF NOT FOUND THEN
        RETURN jsonb_build_object('status', CASE
            WHEN EXISTS (SELECT 1 FROM departure_notices WHERE id = p_notice_id) THEN 'busy' ELSE 'gone' END);
    END IF;
    RETURN (
        SELECT jsonb_build_object(
            'status', 'send', 'owner_id', f.owner_id, 'name', v_notice.name, 'role', v_notice.role,
            'solo', f.mode = 'solo', 'sms_enabled', v_notice.sms_enabled,
            'live_activity_tokens', to_jsonb(v_notice.live_activity_tokens))
        FROM families f WHERE f.id = v_notice.family_id
    );
END;
$$;

-- Every 5 minutes at first, then further apart: an owner without a working phone or
-- a confirmed email may have one again tomorrow.
CREATE OR REPLACE FUNCTION retry_departure_notices()
RETURNS void
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = public, pg_temp AS $$
DECLARE
    v_notice UUID;
    v_lost INT;
BEGIN
    DELETE FROM departure_notices WHERE created_at < NOW() - INTERVAL '3 days';
    GET DIAGNOSTICS v_lost = ROW_COUNT;
    IF v_lost > 0 THEN
        RAISE WARNING '% owner(s) could not be told that someone left', v_lost;
    END IF;

    FOR v_notice IN
        SELECT id FROM departure_notices
        WHERE COALESCE(last_attempt_at, created_at)
              < NOW() - GREATEST(INTERVAL '4 minutes', (NOW() - created_at) / 4)
    LOOP
        BEGIN
            PERFORM post_dispatch('/member-left', jsonb_build_object('notice_id', v_notice));
        EXCEPTION WHEN OTHERS THEN
            -- Uncaught, it would also undo the DELETE above, and keep names for longer.
            RAISE WARNING 'departure notice % not sent yet (%): %', v_notice, SQLSTATE, SQLERRM;
        END;
    END LOOP;
END;
$$;

REVOKE EXECUTE ON FUNCTION claim_departure_notice(UUID) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION claim_departure_notice(UUID) TO service_role;
REVOKE EXECUTE ON FUNCTION retry_departure_notices() FROM PUBLIC, anon, authenticated;

SELECT cron.schedule('retry-departure-notices', '*/5 * * * *', $$SELECT retry_departure_notices()$$);

-- PostgREST finds a new table or function only after reloading its schema.
NOTIFY pgrst, 'reload schema';

COMMIT;
