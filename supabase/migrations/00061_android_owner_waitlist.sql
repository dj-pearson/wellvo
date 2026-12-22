-- Daily OK: Who wants to start a family from an Android phone.
-- Migration: 00061_android_owner_waitlist (story TOP-011)
--
-- WHY
-- The first Android app is receiver-only: it accepts invites and cannot start a
-- family. Someone who tries is offered this list. Its size decides whether the
-- full Android app, with Play Billing, is worth finishing.
--
-- WHAT CHANGES
--   * android_owner_waitlist: one row per person. It holds no contact details; those
--     are on the account, and deleting the account deletes the row.
--   * export_user_data(): gains the key android_owner_waitlist, because clients
--     cannot read the table. It also works again. Since 00010 it has read
--     invite_tokens.created_by, a column no migration creates, so on this schema
--     every export failed. It now selects invites to families the person owns, and
--     ones they used. The rest of the body is 00049's.
--
-- Clients may only insert, and only their own user_id. They cannot read, so an app
-- learns that someone already joined from the unique violation. It must send a plain
-- INSERT: ON CONFLICT would need read access.
--
-- BACKWARD-COMPATIBLE (CLAUDE.md, section A): a new table and a function with
-- the same signature whose JSON gains a key. Safe to replay. An app released before this runs
-- shows "not on the waitlist yet" and can try again.

BEGIN;

CREATE TABLE IF NOT EXISTS android_owner_waitlist (
    id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
    user_id UUID NOT NULL UNIQUE REFERENCES users(id) ON DELETE CASCADE,
    created_at TIMESTAMPTZ NOT NULL DEFAULT NOW()
);

ALTER TABLE android_owner_waitlist ENABLE ROW LEVEL SECURITY;

DROP POLICY IF EXISTS "People can add themselves to the Android waitlist" ON android_owner_waitlist;
CREATE POLICY "People can add themselves to the Android waitlist" ON android_owner_waitlist
    FOR INSERT TO authenticated WITH CHECK (user_id = auth.uid());

-- Supabase grants everything on new tables by default. Only user_id, so the date is
-- always the server's.
REVOKE ALL ON TABLE android_owner_waitlist FROM PUBLIC, anon, authenticated;
GRANT INSERT (user_id) ON TABLE android_owner_waitlist TO authenticated;

CREATE OR REPLACE FUNCTION export_user_data(p_user_id UUID)
RETURNS JSONB AS $$
DECLARE
    result JSONB;
BEGIN
    IF auth.uid() IS NULL THEN
        RAISE EXCEPTION 'Not authenticated';
    END IF;
    IF auth.uid() != p_user_id THEN
        RAISE EXCEPTION 'Unauthorized';
    END IF;

    SELECT jsonb_build_object(
        'user', (SELECT row_to_json(u) FROM users u WHERE u.id = p_user_id),
        'family_memberships', (
            SELECT COALESCE(jsonb_agg(row_to_json(fm)), '[]'::jsonb)
            FROM family_members fm WHERE fm.user_id = p_user_id
        ),
        'checkins', (
            SELECT COALESCE(jsonb_agg(row_to_json(c)), '[]'::jsonb)
            FROM checkins c WHERE c.receiver_id = p_user_id
        ),
        'checkin_requests', (
            SELECT COALESCE(jsonb_agg(row_to_json(cr)), '[]'::jsonb)
            FROM checkin_requests cr
            WHERE cr.receiver_id = p_user_id OR cr.requested_by = p_user_id
        ),
        'notification_log', (
            SELECT COALESCE(jsonb_agg(row_to_json(nl)), '[]'::jsonb)
            FROM notification_log nl WHERE nl.user_id = p_user_id
        ),
        'invite_tokens', (
            SELECT COALESCE(jsonb_agg(jsonb_build_object(
                'id', it.id,
                'family_id', it.family_id,
                'token', '[REDACTED]',
                'role', it.role,
                'used_by', it.used_by,
                'expires_at', it.expires_at,
                'created_at', it.created_at
            )), '[]'::jsonb)
            FROM invite_tokens it
            WHERE it.used_by = p_user_id
               OR it.family_id IN (SELECT f.id FROM families f WHERE f.owner_id = p_user_id)
        ),
        'alerts', (
            SELECT COALESCE(jsonb_agg(row_to_json(a)), '[]'::jsonb)
            FROM alerts a
            JOIN families f ON f.id = a.family_id
            WHERE f.owner_id = p_user_id
        ),
        'receiver_settings', (
            SELECT COALESCE(jsonb_agg(row_to_json(rs)), '[]'::jsonb)
            FROM receiver_settings rs
            WHERE rs.family_member_id IN (
                SELECT fm.id FROM family_members fm WHERE fm.user_id = p_user_id
            )
        ),
        'push_tokens', (
            SELECT COALESCE(jsonb_agg(jsonb_build_object(
                'id', pt.id,
                'platform', pt.platform,
                'is_active', pt.is_active,
                'created_at', pt.created_at
            )), '[]'::jsonb)
            FROM push_tokens pt WHERE pt.user_id = p_user_id
        ),
        -- Location history (the subject's own coordinates; ~110 m coarsened).
        'location_updates', (
            SELECT COALESCE(jsonb_agg(row_to_json(lu)), '[]'::jsonb)
            FROM location_updates lu WHERE lu.receiver_id = p_user_id
        ),
        -- Care notes about the subject, and care notes the subject authored.
        'care_notes', (
            SELECT COALESCE(jsonb_agg(row_to_json(cn)), '[]'::jsonb)
            FROM care_notes cn
            WHERE cn.receiver_id = p_user_id OR cn.author_id = p_user_id
        ),
        -- Derived wellness signals (activity booleans, never raw health values).
        'wellness_signals', (
            SELECT COALESCE(jsonb_agg(row_to_json(ws)), '[]'::jsonb)
            FROM wellness_signals ws WHERE ws.receiver_id = p_user_id
        ),
        'android_owner_waitlist', (
            SELECT COALESCE(jsonb_agg(row_to_json(w)), '[]'::jsonb)
            FROM android_owner_waitlist w WHERE w.user_id = p_user_id
        ),
        'exported_at', NOW()
    ) INTO result;

    RETURN result;
END;
$$ LANGUAGE plpgsql SECURITY DEFINER;

-- PostgREST finds a new table only after reloading its schema.
NOTIFY pgrst, 'reload schema';

COMMIT;
