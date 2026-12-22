-- Daily OK: Email as a backup alert channel.
-- Migration: 00062_email_alerts (story TOP-012)
--
-- WHY
-- Someone who turned push off, or whose phone is dead, had no other way to hear
-- about a missed check-in unless SMS was on.
--
-- WHAT CHANGES
--   * email_preferences: one switch per category. Safety alerts are opt in.
--     Lifecycle mail (setup reminders) is opt out. No row means the defaults.
--   * email_events: one row per email. A retry finds the row and does not send a
--     delivered email again. The address itself is not stored.
--   * email_address_for(): the only way the server gets an address. Reads
--     auth.users and returns confirmed addresses only: users.email can be set by
--     the app to anything.
--   * acknowledge_from_email(): the "I've got this" button in an alert email.
--     Writes the acknowledgement columns of 00039.
--   * export_user_data(): 00061's body plus the two new tables. Invites are also
--     attributed again, to the family's owner.
--     Erasure needs no change: both new tables cascade from users.
--
-- BACKWARD-COMPATIBLE (CLAUDE.md, section A): new tables and functions, one new
-- cron job, one body replaced with an identical signature. Works with edge
-- functions deployed before or after it. Safe to replay.

BEGIN;

CREATE TABLE IF NOT EXISTS email_preferences (
    user_id UUID PRIMARY KEY REFERENCES users(id) ON DELETE CASCADE,
    safety_alerts BOOLEAN NOT NULL DEFAULT FALSE,
    lifecycle BOOLEAN NOT NULL DEFAULT TRUE,
    updated_at TIMESTAMPTZ NOT NULL DEFAULT NOW()
);

ALTER TABLE email_preferences ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON TABLE email_preferences FROM PUBLIC, anon, authenticated;
GRANT SELECT, INSERT, UPDATE ON TABLE email_preferences TO authenticated;
GRANT ALL ON TABLE email_preferences TO service_role;

DROP POLICY IF EXISTS "Users read their email preferences" ON email_preferences;
CREATE POLICY "Users read their email preferences" ON email_preferences
    FOR SELECT TO authenticated USING (user_id = auth.uid());
DROP POLICY IF EXISTS "Users create their email preferences" ON email_preferences;
CREATE POLICY "Users create their email preferences" ON email_preferences
    FOR INSERT TO authenticated WITH CHECK (user_id = auth.uid());
DROP POLICY IF EXISTS "Users change their email preferences" ON email_preferences;
CREATE POLICY "Users change their email preferences" ON email_preferences
    FOR UPDATE TO authenticated USING (user_id = auth.uid()) WITH CHECK (user_id = auth.uid());

CREATE TABLE IF NOT EXISTS email_events (
    id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
    user_id UUID NOT NULL REFERENCES users(id) ON DELETE CASCADE,
    category TEXT NOT NULL CHECK (category IN ('safety_alerts', 'lifecycle')),
    kind TEXT NOT NULL,
    -- What makes two sends the same email. Also the provider's idempotency key.
    dedupe_key TEXT NOT NULL UNIQUE,
    -- sending: the provider's answer is not known (yet)
    -- sent:    the provider accepted it
    -- failed:  the provider refused it or could not be reached
    status TEXT NOT NULL DEFAULT 'sending' CHECK (status IN ('sending', 'sent', 'failed')),
    provider_message_id TEXT,
    error_message TEXT,
    -- What an acknowledgement link in it is about: an alert, or a check-in request.
    alert_id UUID REFERENCES alerts(id) ON DELETE SET NULL,
    checkin_request_id UUID REFERENCES checkin_requests(id) ON DELETE CASCADE,
    link_used_at TIMESTAMPTZ,
    created_at TIMESTAMPTZ NOT NULL DEFAULT NOW(),
    sent_at TIMESTAMPTZ
);

CREATE INDEX IF NOT EXISTS idx_email_events_user ON email_events(user_id, created_at);
CREATE INDEX IF NOT EXISTS idx_email_events_created ON email_events(created_at);
CREATE INDEX IF NOT EXISTS idx_email_events_alert ON email_events(alert_id) WHERE alert_id IS NOT NULL;
CREATE INDEX IF NOT EXISTS idx_email_events_request ON email_events(checkin_request_id)
    WHERE checkin_request_id IS NOT NULL;

-- RLS on with no policy, and no table grants either: server-side only.
ALTER TABLE email_events ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON TABLE email_events FROM PUBLIC, anon, authenticated;
GRANT SELECT, INSERT, UPDATE ON TABLE email_events TO service_role;

-- NULL: this person gets no email of this category.
CREATE OR REPLACE FUNCTION email_address_for(p_user_id UUID, p_category TEXT)
RETURNS TEXT
LANGUAGE plpgsql STABLE SECURITY DEFINER
SET search_path = public, pg_temp AS $$
DECLARE
    v_wanted BOOLEAN;
BEGIN
    IF p_category NOT IN ('safety_alerts', 'lifecycle') THEN
        RAISE EXCEPTION 'unknown email category %', p_category;
    END IF;
    SELECT CASE p_category WHEN 'safety_alerts' THEN safety_alerts ELSE lifecycle END
    INTO v_wanted FROM email_preferences WHERE user_id = p_user_id;
    IF NOT COALESCE(v_wanted, p_category = 'lifecycle') THEN
        RETURN NULL;
    END IF;
    RETURN (SELECT NULLIF(TRIM(email), '') FROM auth.users
            WHERE id = p_user_id AND email_confirmed_at IS NOT NULL);
END;
$$;

-- The link's signature and expiry are checked by the edge function; that it is
-- used once, and by someone still in the family, is checked here.
--
-- Without p_confirm nothing is written. Outcomes:
--   ready         confirming would acknowledge
--   acknowledged  this person has it
--   handled       someone else already has it (handled_by)
--   resolved      the person has checked in since
--   used          the link was confirmed before
--   gone          the alert was withdrawn, or this person left the family
CREATE OR REPLACE FUNCTION acknowledge_from_email(p_event_id UUID, p_confirm BOOLEAN)
RETURNS JSONB
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = public, pg_temp AS $$
DECLARE
    v_event email_events;
    v_alert alerts;
    v_request checkin_requests;
    v_family UUID;
    v_receiver UUID;
    v_receiver_name TEXT;
    v_name TEXT;
BEGIN
    SELECT * INTO v_event FROM email_events WHERE id = p_event_id FOR UPDATE;
    IF v_event.id IS NULL THEN
        RETURN jsonb_build_object('outcome', 'gone');
    END IF;
    IF v_event.link_used_at IS NOT NULL THEN
        RETURN jsonb_build_object('outcome', 'used');
    END IF;

    IF v_event.alert_id IS NOT NULL THEN
        SELECT * INTO v_alert FROM alerts WHERE id = v_event.alert_id FOR UPDATE;
        v_family := v_alert.family_id;
        v_receiver := v_alert.receiver_id;
    ELSIF v_event.checkin_request_id IS NOT NULL THEN
        SELECT * INTO v_request FROM checkin_requests WHERE id = v_event.checkin_request_id;
        v_family := v_request.family_id;
        v_receiver := v_request.receiver_id;
        -- Two people confirming at once must end up on one alert.
        PERFORM pg_advisory_xact_lock(hashtextextended('missed_checkin:' || v_request.id, 0));
        SELECT * INTO v_alert FROM alerts
        WHERE family_id = v_family AND type = 'missed_checkin'
          AND data->>'checkin_request_id' = v_request.id::text
        LIMIT 1 FOR UPDATE;
    END IF;

    -- Same rule as acknowledge_alert (00039).
    IF NOT EXISTS (
        SELECT 1 FROM family_members
        WHERE family_id = v_family AND user_id = v_event.user_id
          AND role IN ('owner', 'viewer') AND status = 'active'
    ) THEN
        RETURN jsonb_build_object('outcome', 'gone');
    END IF;

    SELECT display_name INTO v_receiver_name FROM users WHERE id = v_receiver;

    IF v_request.status = 'checked_in' THEN
        RETURN jsonb_build_object('outcome', 'resolved', 'receiver_name', v_receiver_name);
    END IF;
    IF v_alert.acknowledged_at IS NOT NULL THEN
        RETURN jsonb_build_object(
            'outcome', CASE WHEN v_alert.acknowledged_by = v_event.user_id THEN 'acknowledged' ELSE 'handled' END,
            'receiver_name', v_receiver_name, 'handled_by', v_alert.acknowledged_by_name);
    END IF;
    IF NOT COALESCE(p_confirm, FALSE) THEN
        RETURN jsonb_build_object('outcome', 'ready', 'receiver_name', v_receiver_name);
    END IF;

    SELECT COALESCE(display_name, 'A caregiver') INTO v_name FROM users WHERE id = v_event.user_id;
    IF v_alert.id IS NULL THEN
        -- A missed check-in has no alert row of its own. It gets one now, so the
        -- family sees in the app who is looking after it.
        INSERT INTO alerts (family_id, receiver_id, type, title, message, data,
                            acknowledged_by, acknowledged_at, acknowledged_by_name)
        VALUES (v_family, v_receiver, 'missed_checkin', 'Missed Check-In',
                COALESCE(v_receiver_name, 'A family member') || ' had not answered a check-in request.',
                jsonb_build_object('checkin_request_id', v_request.id),
                v_event.user_id, NOW(), v_name);
    ELSE
        UPDATE alerts
        SET acknowledged_by = v_event.user_id, acknowledged_at = NOW(), acknowledged_by_name = v_name
        WHERE id = v_alert.id;
    END IF;
    UPDATE email_events SET link_used_at = NOW() WHERE id = v_event.id;
    RETURN jsonb_build_object('outcome', 'acknowledged', 'receiver_name', v_receiver_name, 'handled_by', v_name);
END;
$$;

REVOKE EXECUTE ON FUNCTION email_address_for(UUID, TEXT) FROM PUBLIC, anon, authenticated;
REVOKE EXECUTE ON FUNCTION acknowledge_from_email(UUID, BOOLEAN) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION email_address_for(UUID, TEXT) TO service_role;
GRANT EXECUTE ON FUNCTION acknowledge_from_email(UUID, BOOLEAN) TO service_role;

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
                'created_by', f.owner_id,
                'used_by', it.used_by,
                'expires_at', it.expires_at,
                'created_at', it.created_at
            )), '[]'::jsonb)
            FROM invite_tokens it JOIN families f ON f.id = it.family_id
            WHERE f.owner_id = p_user_id OR it.used_by = p_user_id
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
        'email_preferences', (
            SELECT row_to_json(ep) FROM email_preferences ep WHERE ep.user_id = p_user_id
        ),
        'email_events', (
            SELECT COALESCE(jsonb_agg(row_to_json(ee)), '[]'::jsonb)
            FROM email_events ee WHERE ee.user_id = p_user_id
        ),
        'exported_at', NOW()
    ) INTO result;

    RETURN result;
END;
$$ LANGUAGE plpgsql SECURITY DEFINER;

SELECT cron.schedule(
    'purge-email-events',
    '47 3 * * *',
    $$DELETE FROM email_events WHERE created_at < NOW() - INTERVAL '90 days'$$
);

-- PostgREST finds a new table or function only after reloading its schema.
NOTIFY pgrst, 'reload schema';

COMMIT;
