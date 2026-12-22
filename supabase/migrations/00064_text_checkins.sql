-- Daily OK: Check in by replying to a text.
-- Migration: 00064_text_checkins (story TOP-015)
--
-- WHY
-- A parent with a flip phone cannot run the app, so nobody could watch over them.
--
-- WHAT CHANGES
--   * receiver_settings.check_in_channel: 'app' (default) or 'sms'. Server-written:
--     an app that writes it is ignored.
--   * sms_consents: who asked whom, the text that was sent, and the answer. One row
--     per family and number. A person has no account and no membership until they
--     reply YES.
--   * sms_opt_outs: numbers that replied STOP. Keyed by number, not by person or
--     family, so that every text this server sends can check it.
--   * sms_inbound: one row per incoming text, so a redelivered one is not handled
--     twice. Holds what kind of text it was, never its words.
--   * An 'sms' receiver cannot be active without consent, whoever writes the row.
--   * purge-text-checkins: nightly clean-up, including accounts of text receivers
--     who are in no family any more. They cannot sign in to delete them.
--   * retry-text-stop-notices: a STOP the owner's phone could not be told about is
--     tried again for a day. Nothing else would ever tell them.
--   * export_user_data(): 00062's body plus the three tables.
--     Erasure needs no change: sms_consents cascades from users. An opt-out is kept,
--     because it must go on being honoured.
--
-- ACCOUNTS
-- users.id references auth.users, so a text receiver gets an auth account with an
-- unconfirmed phone number when they agree. Signing in to the app with that number
-- later confirms the same account, with its history.
--
-- BACKWARD-COMPATIBLE (CLAUDE.md, section A): one new column with a default, new
-- tables, functions, triggers and a job, one body replaced with an identical
-- signature. The triggers only act on 'sms' receivers. Works with edge functions
-- deployed before or after it, and applied before or after 00065. Safe to replay.

BEGIN;

ALTER TABLE receiver_settings ADD COLUMN IF NOT EXISTS check_in_channel TEXT NOT NULL DEFAULT 'app'
    CHECK (check_in_channel IN ('app', 'sms'));

CREATE TABLE IF NOT EXISTS sms_opt_outs (
    phone TEXT PRIMARY KEY CHECK (phone ~ '^\+[1-9][0-9]{6,14}$'),
    opted_out_at TIMESTAMPTZ NOT NULL DEFAULT NOW(),
    -- Set by START. While it is NULL the number must not be texted.
    opted_in_at TIMESTAMPTZ
);

CREATE TABLE IF NOT EXISTS sms_consents (
    id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
    family_id UUID NOT NULL REFERENCES families(id) ON DELETE CASCADE,
    phone TEXT NOT NULL CHECK (phone ~ '^\+[1-9][0-9]{6,14}$'),
    name TEXT NOT NULL,
    checkin_time TIME NOT NULL DEFAULT '08:00',
    timezone TEXT NOT NULL DEFAULT 'America/New_York',
    requested_by UUID REFERENCES users(id) ON DELETE SET NULL,
    -- Both NULL until they agree.
    user_id UUID REFERENCES users(id) ON DELETE CASCADE,
    family_member_id UUID REFERENCES family_members(id) ON DELETE SET NULL,
    -- pending:  asked, no answer yet
    -- active:   agreed
    -- stopped:  agreed, then replied STOP; START brings it back
    -- declined: said no, or STOP before agreeing
    -- ended:    withdrawn by the owner, left the family, or moved to the app
    status TEXT NOT NULL DEFAULT 'pending'
        CHECK (status IN ('pending', 'active', 'stopped', 'declined', 'ended')),
    -- The evidence: what was sent, and what came back.
    consent_text TEXT,
    consent_sent_at TIMESTAMPTZ,
    consent_send_count INT NOT NULL DEFAULT 0,
    consent_reply TEXT,
    consented_at TIMESTAMPTZ,
    stopped_at TIMESTAMPTZ,
    resume_on_start BOOLEAN NOT NULL DEFAULT TRUE,
    -- NULL while the owner has not been told about the latest change.
    owner_told_at TIMESTAMPTZ,
    expires_at TIMESTAMPTZ NOT NULL DEFAULT NOW() + INTERVAL '7 days',
    created_at TIMESTAMPTZ NOT NULL DEFAULT NOW(),
    updated_at TIMESTAMPTZ NOT NULL DEFAULT NOW(),
    UNIQUE (family_id, phone)
);
CREATE INDEX IF NOT EXISTS idx_sms_consents_phone ON sms_consents(phone);
CREATE INDEX IF NOT EXISTS idx_sms_consents_user ON sms_consents(user_id);
CREATE INDEX IF NOT EXISTS idx_sms_consents_member ON sms_consents(family_member_id);

CREATE TABLE IF NOT EXISTS sms_inbound (
    message_sid TEXT PRIMARY KEY,
    phone TEXT NOT NULL,
    kind TEXT NOT NULL,
    status TEXT NOT NULL DEFAULT 'processing' CHECK (status IN ('processing', 'done', 'failed')),
    attempts INT NOT NULL DEFAULT 1,
    received_at TIMESTAMPTZ NOT NULL DEFAULT NOW(),
    updated_at TIMESTAMPTZ NOT NULL DEFAULT NOW()
);
CREATE INDEX IF NOT EXISTS idx_sms_inbound_phone ON sms_inbound(phone, received_at);
CREATE INDEX IF NOT EXISTS idx_sms_inbound_received ON sms_inbound(received_at);

-- RLS on with no policy, and no table grants either: server-side only.
ALTER TABLE sms_opt_outs ENABLE ROW LEVEL SECURITY;
ALTER TABLE sms_consents ENABLE ROW LEVEL SECURITY;
ALTER TABLE sms_inbound ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON TABLE sms_opt_outs, sms_consents, sms_inbound FROM PUBLIC, anon, authenticated;
GRANT SELECT, INSERT, UPDATE ON TABLE sms_opt_outs, sms_consents, sms_inbound TO service_role;

-- -----------------------------------------------------------------------------
-- 1. Guards
-- -----------------------------------------------------------------------------
-- An owner may write their receivers' settings. Texting someone is not theirs to
-- decide alone, so the channel stays what it was. Quietly: an app that saves the
-- whole row must still be able to.
CREATE OR REPLACE FUNCTION guard_check_in_channel()
RETURNS TRIGGER
LANGUAGE plpgsql AS $$
BEGIN
    IF is_client_role() THEN
        NEW.check_in_channel := CASE WHEN TG_OP = 'INSERT' THEN 'app' ELSE OLD.check_in_channel END;
    END IF;
    RETURN NEW;
END;
$$;

DROP TRIGGER IF EXISTS receiver_settings_guard_channel ON receiver_settings;
CREATE TRIGGER receiver_settings_guard_channel
    BEFORE INSERT OR UPDATE ON receiver_settings
    FOR EACH ROW EXECUTE FUNCTION guard_check_in_channel();

-- After STOP nothing may turn the prompts back on but START: not an owner's app, and
-- not a renewed subscription (00059). The family would be told they missed a
-- check-in they were never asked for.
CREATE OR REPLACE FUNCTION require_text_consent()
RETURNS TRIGGER
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = public, pg_temp AS $$
BEGIN
    IF NOT EXISTS (
        SELECT 1 FROM sms_consents
        WHERE family_member_id = NEW.family_member_id AND status = 'active'
    ) THEN
        NEW.is_active := FALSE;
        NEW.deactivated_reason := NULL;
    END IF;
    RETURN NEW;
END;
$$;

-- "zz": after the other BEFORE triggers, which run in name order.
DROP TRIGGER IF EXISTS receiver_settings_zz_require_text_consent ON receiver_settings;
CREATE TRIGGER receiver_settings_zz_require_text_consent
    BEFORE INSERT OR UPDATE ON receiver_settings
    FOR EACH ROW
    WHEN (NEW.check_in_channel = 'sms' AND NEW.is_active)
    EXECUTE FUNCTION require_text_consent();

-- Leaving the family ends the consent. Coming back by text takes a new YES, and
-- coming back through an app invite must not leave them on texts.
CREATE OR REPLACE FUNCTION end_text_consent_on_leaving()
RETURNS TRIGGER
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = public, pg_temp AS $$
BEGIN
    UPDATE sms_consents SET status = 'ended', updated_at = NOW()
    WHERE family_id = OLD.family_id AND user_id = OLD.user_id AND status IN ('active', 'stopped');
    IF FOUND AND TG_OP = 'UPDATE' THEN
        UPDATE receiver_settings SET check_in_channel = 'app' WHERE family_member_id = OLD.id;
    END IF;
    RETURN NULL;
END;
$$;

DROP TRIGGER IF EXISTS family_members_end_text_consent ON family_members;
CREATE TRIGGER family_members_end_text_consent
    AFTER UPDATE OF status, role ON family_members
    FOR EACH ROW
    WHEN (OLD.role = 'receiver' AND OLD.status = 'active'
          AND (NEW.role <> 'receiver' OR NEW.status <> 'active'))
    EXECUTE FUNCTION end_text_consent_on_leaving();
DROP TRIGGER IF EXISTS family_members_end_text_consent_delete ON family_members;
CREATE TRIGGER family_members_end_text_consent_delete
    AFTER DELETE ON family_members
    FOR EACH ROW WHEN (OLD.role = 'receiver')
    EXECUTE FUNCTION end_text_consent_on_leaving();

-- -----------------------------------------------------------------------------
-- 2. Asking for consent, and getting it
-- -----------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION is_sms_opted_out(p_phone TEXT)
RETURNS BOOLEAN
LANGUAGE sql STABLE SECURITY DEFINER
SET search_path = public, pg_temp AS $$
    SELECT EXISTS (SELECT 1 FROM sms_opt_outs WHERE phone = p_phone AND opted_in_at IS NULL);
$$;

-- The setup reminder (00063) has its own STOP check. It reads this record too.
CREATE OR REPLACE FUNCTION phone_opted_out_of_texts(p_phone TEXT)
RETURNS BOOLEAN
LANGUAGE sql STABLE SECURITY DEFINER
SET search_path = public, pg_temp AS $$
    SELECT EXISTS (
        SELECT 1 FROM invite_reminder_texts t
        WHERE t.phone_hash = reminder_phone_hash(p_phone) AND t.outcome = 'opted_out'
    ) OR EXISTS (
        SELECT 1 FROM users u JOIN notification_log nl ON nl.user_id = u.id
        WHERE phones_match(u.phone, p_phone)
          AND nl.error_message ILIKE '%unsubscribed recipient%'
    ) OR EXISTS (
        SELECT 1 FROM sms_opt_outs o
        WHERE phones_match(o.phone, p_phone) AND o.opted_in_at IS NULL
    );
$$;

-- GoTrue stores numbers without the plus.
CREATE OR REPLACE FUNCTION account_for_phone(p_phone TEXT)
RETURNS UUID
LANGUAGE sql STABLE SECURITY DEFINER
SET search_path = public, pg_temp AS $$
    SELECT id FROM auth.users WHERE phone = ltrim(p_phone, '+') LIMIT 1;
$$;

-- Records the request and reserves the seat. 'pending' means: send the text now.
-- Everything else is a refusal:
--   forbidden              not the owner of this family
--   solo_family            only the owner checks in to it
--   subscription_inactive  no prompts would go out
--   already_member         they are in the family already
--   opted_out / declined   they said no
--   limit_reached          no free receiver seat
--   too_soon               asked a short while ago, or too often
CREATE OR REPLACE FUNCTION request_text_receiver(
    p_family_id UUID, p_owner_id UUID, p_phone TEXT, p_name TEXT,
    p_checkin_time TIME DEFAULT NULL, p_timezone TEXT DEFAULT NULL
)
RETURNS JSONB
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = public, pg_temp AS $$
DECLARE
    v_family families;
    v_old sms_consents;
    v_id UUID;
    v_owner users;
    v_time TIME := COALESCE(p_checkin_time, '08:00');
    v_taken INT;
BEGIN
    -- The lock makes requests, joins and YES replies for one family take turns.
    SELECT * INTO v_family FROM families WHERE id = p_family_id FOR UPDATE;
    IF v_family.owner_id IS DISTINCT FROM p_owner_id OR p_owner_id IS NULL THEN
        RETURN jsonb_build_object('status', 'forbidden');
    END IF;
    -- Read this way because the column comes from 00065, which runs after this.
    IF to_jsonb(v_family)->>'mode' = 'solo' THEN
        RETURN jsonb_build_object('status', 'solo_family');
    END IF;
    IF NOT subscription_allows_checkins(v_family.subscription_status, v_family.subscription_expires_at) THEN
        RETURN jsonb_build_object('status', 'subscription_inactive');
    END IF;
    IF account_for_phone(p_phone) = p_owner_id OR EXISTS (
        SELECT 1 FROM family_members
        WHERE family_id = p_family_id AND status = 'active' AND user_id = account_for_phone(p_phone)
    ) OR EXISTS (
        SELECT 1 FROM sms_consents
        WHERE family_id = p_family_id AND phone = p_phone AND status IN ('active', 'stopped')
    ) THEN
        RETURN jsonb_build_object('status', CASE WHEN is_sms_opted_out(p_phone) THEN 'opted_out' ELSE 'already_member' END);
    END IF;
    IF is_sms_opted_out(p_phone) THEN
        RETURN jsonb_build_object('status', 'opted_out');
    END IF;

    SELECT * INTO v_old FROM sms_consents WHERE family_id = p_family_id AND phone = p_phone FOR UPDATE;
    IF v_old.status = 'declined' AND v_old.updated_at > NOW() - INTERVAL '30 days' THEN
        RETURN jsonb_build_object('status', 'declined');
    END IF;

    SELECT (SELECT COUNT(*) FROM family_members
            WHERE family_id = p_family_id AND role = 'receiver' AND status IN ('active', 'invited'))
         + (SELECT COUNT(*) FROM sms_consents
            WHERE family_id = p_family_id AND phone <> p_phone AND status = 'pending' AND expires_at > NOW())
    INTO v_taken;
    IF v_taken >= COALESCE(v_family.max_receivers, 0) THEN
        RETURN jsonb_build_object('status', 'limit_reached');
    END IF;

    -- The person being texted has not agreed to anything yet. At most: once an hour
    -- and three times a month from one family, three families a day, and five
    -- different people a day for one family.
    IF v_old.consent_sent_at > NOW() - INTERVAL '1 hour'
       OR (v_old.consent_send_count >= 3 AND v_old.consent_sent_at > NOW() - INTERVAL '30 days')
       OR (SELECT COUNT(*) FROM sms_consents WHERE phone = p_phone AND family_id <> p_family_id
             AND consent_sent_at > NOW() - INTERVAL '1 day') >= 3
       OR (SELECT COUNT(*) FROM sms_consents WHERE phone <> p_phone AND family_id = p_family_id
             AND consent_sent_at > NOW() - INTERVAL '1 day') >= 5 THEN
        RETURN jsonb_build_object('status', 'too_soon');
    END IF;

    SELECT * INTO v_owner FROM users WHERE id = p_owner_id;
    INSERT INTO sms_consents (family_id, phone, name, checkin_time, timezone, requested_by,
                              consent_sent_at, consent_send_count)
    VALUES (p_family_id, p_phone, p_name, v_time,
            CASE WHEN is_valid_timezone(p_timezone) THEN p_timezone
                 WHEN is_valid_timezone(v_owner.timezone) THEN v_owner.timezone
                 ELSE 'America/New_York' END,
            p_owner_id, NOW(), 1)
    ON CONFLICT (family_id, phone) DO UPDATE
        SET name = EXCLUDED.name, checkin_time = EXCLUDED.checkin_time, timezone = EXCLUDED.timezone,
            requested_by = EXCLUDED.requested_by, user_id = NULL, family_member_id = NULL,
            status = 'pending', consent_text = NULL, consent_sent_at = NOW(),
            consent_send_count = CASE WHEN sms_consents.consent_sent_at > NOW() - INTERVAL '30 days'
                                      THEN sms_consents.consent_send_count + 1 ELSE 1 END,
            consent_reply = NULL, consented_at = NULL, stopped_at = NULL, owner_told_at = NULL,
            expires_at = NOW() + INTERVAL '7 days', updated_at = NOW()
    RETURNING id INTO v_id;
    RETURN jsonb_build_object('status', 'pending', 'consent_id', v_id,
        'owner_name', v_owner.display_name, 'checkin_time', to_char(v_time, 'HH24:MI'));
END;
$$;

-- They replied YES. p_user_id is the account that holds the number. The join itself
-- is redeem_invite(), so the seat limit and every other rule for joining are the
-- same as for the app. Outcomes: joined, already_member, limit_reached, invalid.
CREATE OR REPLACE FUNCTION accept_text_consent(p_consent_id UUID, p_user_id UUID, p_reply TEXT)
RETURNS JSONB
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = public, pg_temp AS $$
DECLARE
    v_consent sms_consents;
    v_invite UUID;
    v_result JSONB;
    v_member UUID;
BEGIN
    -- Family first, then the consent: the order request_text_receiver takes them in.
    PERFORM 1 FROM families WHERE id = (SELECT family_id FROM sms_consents WHERE id = p_consent_id) FOR UPDATE;
    SELECT * INTO v_consent FROM sms_consents WHERE id = p_consent_id FOR UPDATE;
    IF v_consent.status = 'active' AND v_consent.user_id = p_user_id THEN
        -- A repeat of a YES that got this far.
        RETURN jsonb_build_object('status', 'joined', 'member_id', v_consent.family_member_id);
    END IF;
    IF v_consent.status IS DISTINCT FROM 'pending' OR v_consent.expires_at <= NOW()
       OR is_sms_opted_out(v_consent.phone)
       OR account_for_phone(v_consent.phone) IS DISTINCT FROM p_user_id THEN
        RETURN jsonb_build_object('status', 'invalid');
    END IF;

    -- A check-in belongs to a day in users.timezone. Nothing sets it for someone
    -- without the app, so take the owner's word, unless their app or another
    -- family's schedule already depends on it.
    UPDATE users u SET timezone = v_consent.timezone
    WHERE u.id = p_user_id
      AND EXISTS (SELECT 1 FROM auth.users a WHERE a.id = u.id AND a.phone_confirmed_at IS NULL
                    AND a.raw_app_meta_data->>'created_for' = 'text_checkins')
      AND NOT EXISTS (SELECT 1 FROM family_members m WHERE m.user_id = u.id AND m.status = 'active');

    INSERT INTO invite_tokens (family_id, role, phone, name, checkin_time, token)
    VALUES (v_consent.family_id, 'receiver', v_consent.phone, v_consent.name, v_consent.checkin_time,
            replace(gen_random_uuid()::text || gen_random_uuid()::text, '-', ''))
    RETURNING id INTO v_invite;
    v_result := redeem_invite(v_invite, p_user_id, NULL);
    IF v_result->>'status' <> 'joined' THEN
        DELETE FROM invite_tokens WHERE id = v_invite;
        IF v_result->>'status' = 'already_member' THEN
            -- They joined with the app in the meantime.
            UPDATE sms_consents SET status = 'ended', updated_at = NOW() WHERE id = p_consent_id;
        END IF;
        RETURN jsonb_build_object('status', v_result->>'status');
    END IF;

    v_member := (v_result->>'member_id')::uuid;
    UPDATE sms_consents
    SET status = 'active', user_id = p_user_id, family_member_id = v_member,
        consent_reply = left(p_reply, 160), consented_at = NOW(), stopped_at = NULL,
        owner_told_at = NULL, updated_at = NOW()
    WHERE id = p_consent_id;
    -- They agreed to one time a day. A row from an earlier membership may say more.
    UPDATE receiver_settings
    SET check_in_channel = 'sms', is_active = TRUE, schedule_paused = FALSE, schedule_type = 'daily',
        quiet_hours_start = NULL, quiet_hours_end = NULL
    WHERE family_member_id = v_member;
    -- "Call" in the owner's alert uses this. Texting from it proves it is theirs.
    UPDATE users SET phone = v_consent.phone WHERE id = p_user_id AND phone IS NULL;
    RETURN jsonb_build_object('status', 'joined', 'member_id', v_member);
END;
$$;

-- They have the app now, so prompts go there. False when they were not on texts.
CREATE OR REPLACE FUNCTION move_text_receiver_to_app(p_family_id UUID, p_user_id UUID)
RETURNS BOOLEAN
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = public, pg_temp AS $$
DECLARE
    v_consent sms_consents;
BEGIN
    SELECT * INTO v_consent FROM sms_consents
    WHERE family_id = p_family_id AND user_id = p_user_id AND status IN ('active', 'stopped')
    FOR UPDATE;
    IF NOT FOUND THEN
        RETURN FALSE;
    END IF;
    UPDATE sms_consents SET status = 'ended', updated_at = NOW() WHERE id = v_consent.id;
    -- STOP was about texts, not about the app.
    UPDATE receiver_settings
    SET check_in_channel = 'app',
        is_active = is_active OR (v_consent.status = 'stopped' AND v_consent.resume_on_start)
    WHERE family_member_id = v_consent.family_member_id;
    RETURN TRUE;
END;
$$;

-- -----------------------------------------------------------------------------
-- 3. Incoming texts
-- -----------------------------------------------------------------------------
-- new:       handle it
-- retry:     handle it again; the first attempt failed or never finished
-- duplicate: handled already
-- busy:      another delivery of it is being handled right now
CREATE OR REPLACE FUNCTION claim_sms_inbound(p_sid TEXT, p_phone TEXT, p_kind TEXT)
RETURNS JSONB
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = public, pg_temp AS $$
DECLARE
    v_row sms_inbound;
BEGIN
    INSERT INTO sms_inbound (message_sid, phone, kind) VALUES (p_sid, p_phone, p_kind)
    ON CONFLICT (message_sid) DO NOTHING
    RETURNING * INTO v_row;
    IF FOUND THEN
        RETURN jsonb_build_object('state', 'new', 'received_at', v_row.received_at);
    END IF;
    SELECT * INTO v_row FROM sms_inbound WHERE message_sid = p_sid FOR UPDATE;
    IF v_row.status = 'done' THEN
        RETURN jsonb_build_object('state', 'duplicate');
    ELSIF v_row.status = 'processing' AND v_row.updated_at > NOW() - INTERVAL '90 seconds' THEN
        RETURN jsonb_build_object('state', 'busy');
    END IF;
    UPDATE sms_inbound SET status = 'processing', attempts = attempts + 1, updated_at = NOW()
    WHERE message_sid = p_sid;
    RETURN jsonb_build_object('state', 'retry', 'received_at', v_row.received_at);
END;
$$;

-- What a number is to us: every family it checks in to by text, and every one that
-- has asked and not been answered. Empty for a number nobody knows. 'ended' is someone
-- who moved to the app and is still in the family: a call for help from the old thread
-- must not go unheard.
CREATE OR REPLACE FUNCTION text_context(p_phone TEXT)
RETURNS JSONB
LANGUAGE sql STABLE SECURITY DEFINER
SET search_path = public, pg_temp AS $$
    SELECT jsonb_build_object(
        'opted_out', is_sms_opted_out(p_phone),
        -- Not understood in the last hour, not counting one that is only now arriving.
        'recent_unclear', (SELECT COUNT(*) FROM sms_inbound
            WHERE phone = p_phone AND kind IN ('unclear', 'no') AND received_at > NOW() - INTERVAL '1 hour'),
        'families', COALESCE((
            SELECT jsonb_agg(jsonb_build_object(
                'consent_id', c.id, 'status', c.status, 'family_id', c.family_id, 'user_id', c.user_id,
                'name', c.name, 'owner_id', f.owner_id, 'owner_name', o.display_name,
                'asked_time', to_char(c.checkin_time, 'HH24:MI'), 'consent_sent_at', c.consent_sent_at,
                'timezone', rs.timezone, 'schedule_type', rs.schedule_type,
                'custom_schedule', rs.custom_schedule,
                'open_requests', COALESCE((
                    SELECT jsonb_agg(jsonb_build_object('id', r.id, 'slot_key', r.slot_key, 'created_at', r.created_at)
                                     ORDER BY r.created_at DESC)
                    FROM checkin_requests r
                    WHERE r.receiver_id = c.user_id AND r.family_id = c.family_id AND r.status = 'pending'
                ), '[]')
            ) ORDER BY c.consent_sent_at DESC NULLS LAST, c.id)
            FROM sms_consents c
            JOIN families f ON f.id = c.family_id
            LEFT JOIN users o ON o.id = f.owner_id
            LEFT JOIN family_members m ON m.id = c.family_member_id
            LEFT JOIN receiver_settings rs ON rs.family_member_id = m.id
            WHERE c.phone = p_phone
              AND ((c.status = 'pending' AND c.expires_at > NOW())
                   OR (c.status IN ('active', 'stopped', 'ended') AND m.status = 'active' AND m.role = 'receiver'
                       AND m.user_id = c.user_id))
        ), '[]'));
$$;

-- The families to tell about a STOP or START: those not told yet, so a repeat after a
-- failure tells the ones it missed. NULL as the number is every one that is overdue.
CREATE OR REPLACE FUNCTION untold_text_consents(p_phone TEXT, p_status TEXT)
RETURNS JSONB
LANGUAGE sql STABLE SECURITY DEFINER
SET search_path = public, pg_temp AS $$
    SELECT COALESCE(jsonb_agg(jsonb_build_object(
        'consent_id', c.id, 'family_id', c.family_id, 'user_id', c.user_id, 'name', c.name,
        'owner_id', f.owner_id, 'owner_name', o.display_name,
        'sms_enabled', COALESCE(rs.sms_escalation_enabled, FALSE), 'stopped_at', c.stopped_at,
        -- START does not undo an owner's pause or a lapsed subscription.
        'checkins_on', COALESCE(rs.is_active, FALSE)
            AND subscription_allows_checkins(f.subscription_status, f.subscription_expires_at)) ORDER BY c.id), '[]')
    FROM sms_consents c JOIN families f ON f.id = c.family_id LEFT JOIN users o ON o.id = f.owner_id
    LEFT JOIN receiver_settings rs ON rs.family_member_id = c.family_member_id
    WHERE c.status = p_status AND c.owner_told_at IS NULL
      AND (c.phone = p_phone
           OR (p_phone IS NULL AND c.stopped_at BETWEEN NOW() - INTERVAL '1 day' AND NOW() - INTERVAL '2 minutes'));
$$;

CREATE OR REPLACE FUNCTION retry_text_stop_notices()
RETURNS void
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = public, pg_temp AS $$
BEGIN
    IF untold_text_consents(NULL, 'stopped') <> '[]' THEN
        PERFORM post_dispatch('/text-receiver', '{"action": "retry_stop_notices"}');
    END IF;
END;
$$;
REVOKE EXECUTE ON FUNCTION retry_text_stop_notices() FROM PUBLIC, anon, authenticated;

SELECT cron.schedule('retry-text-stop-notices', '*/15 * * * *', $$SELECT retry_text_stop_notices()$$);

CREATE OR REPLACE FUNCTION record_sms_opt_out(p_phone TEXT)
RETURNS JSONB
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = public, pg_temp AS $$
BEGIN
    INSERT INTO sms_opt_outs (phone) VALUES (p_phone)
    ON CONFLICT (phone) DO UPDATE SET opted_out_at = NOW(), opted_in_at = NULL
    WHERE sms_opt_outs.opted_in_at IS NOT NULL;

    UPDATE sms_consents SET status = 'declined', updated_at = NOW()
    WHERE phone = p_phone AND status = 'pending';

    -- A receiver the subscription job turned off (00059) comes back with START too.
    UPDATE sms_consents c
    SET status = 'stopped', stopped_at = NOW(), owner_told_at = NULL, updated_at = NOW(),
        resume_on_start = COALESCE((
            SELECT rs.is_active OR rs.deactivated_reason = 'subscription_expired'
            FROM receiver_settings rs WHERE rs.family_member_id = c.family_member_id), FALSE)
    WHERE phone = p_phone AND status = 'active';

    UPDATE receiver_settings rs SET is_active = FALSE, deactivated_reason = NULL
    FROM sms_consents c
    WHERE c.phone = p_phone AND c.status = 'stopped' AND rs.family_member_id = c.family_member_id
      AND rs.check_in_channel = 'sms' AND (rs.is_active OR rs.deactivated_reason IS NOT NULL);

    RETURN untold_text_consents(p_phone, 'stopped');
END;
$$;

CREATE OR REPLACE FUNCTION record_sms_opt_in(p_phone TEXT)
RETURNS JSONB
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = public, pg_temp AS $$
DECLARE
    v_back UUID[];
BEGIN
    UPDATE sms_opt_outs SET opted_in_at = NOW() WHERE phone = p_phone AND opted_in_at IS NULL;

    SELECT array_agg(family_member_id) INTO v_back FROM sms_consents
    WHERE phone = p_phone AND status = 'stopped' AND resume_on_start;
    UPDATE sms_consents
    SET status = 'active', stopped_at = NULL, owner_told_at = NULL, updated_at = NOW()
    WHERE phone = p_phone AND status = 'stopped';
    -- After the consents: require_text_consent() looks at them.
    UPDATE receiver_settings SET is_active = TRUE
    WHERE family_member_id = ANY(v_back) AND check_in_channel = 'sms';

    RETURN untold_text_consents(p_phone, 'active');
END;
$$;

-- NULL for someone who uses the app. Otherwise the number their prompts go to: the
-- one that agreed, not whatever users.phone says today.
CREATE OR REPLACE FUNCTION text_channel_for(p_receiver_id UUID, p_family_id UUID)
RETURNS JSONB
LANGUAGE sql STABLE SECURITY DEFINER
SET search_path = public, pg_temp AS $$
    SELECT jsonb_build_object('phone', c.phone, 'active', COALESCE(c.status = 'active', FALSE),
                              'owner_name', o.display_name)
    FROM family_members m
    JOIN receiver_settings rs ON rs.family_member_id = m.id
    JOIN families f ON f.id = m.family_id
    LEFT JOIN users o ON o.id = f.owner_id
    LEFT JOIN sms_consents c ON c.family_member_id = m.id AND c.status IN ('active', 'stopped')
    WHERE m.user_id = p_receiver_id AND m.family_id = p_family_id AND m.status = 'active'
      AND rs.check_in_channel = 'sms';
$$;

DO $$
DECLARE f TEXT;
BEGIN
    FOREACH f IN ARRAY ARRAY[
        'is_sms_opted_out(TEXT)', 'account_for_phone(TEXT)',
        'request_text_receiver(UUID, UUID, TEXT, TEXT, TIME, TEXT)', 'accept_text_consent(UUID, UUID, TEXT)',
        'move_text_receiver_to_app(UUID, UUID)', 'claim_sms_inbound(TEXT, TEXT, TEXT)', 'text_context(TEXT)',
        'untold_text_consents(TEXT, TEXT)', 'record_sms_opt_out(TEXT)', 'record_sms_opt_in(TEXT)',
        'text_channel_for(UUID, UUID)'
    ] LOOP
        EXECUTE format('REVOKE EXECUTE ON FUNCTION %s FROM PUBLIC, anon, authenticated', f);
        EXECUTE format('GRANT EXECUTE ON FUNCTION %s TO service_role', f);
    END LOOP;
END $$;

-- -----------------------------------------------------------------------------
-- 4. Clean-up and export
-- -----------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION purge_text_checkins()
RETURNS void
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = public, pg_temp AS $$
BEGIN
    DELETE FROM sms_inbound WHERE received_at < NOW() - INTERVAL '30 days';
    -- People who never agreed. Kept a month so that a no is remembered.
    DELETE FROM sms_consents
    WHERE consented_at IS NULL AND status <> 'active'
      AND GREATEST(expires_at, updated_at) < NOW() - INTERVAL '30 days';
    -- Accounts made for texting, never signed in to, and in no family any more.
    DELETE FROM auth.users a
    WHERE a.raw_app_meta_data->>'created_for' = 'text_checkins'
      AND a.phone_confirmed_at IS NULL AND a.email_confirmed_at IS NULL
      AND a.created_at < NOW() - INTERVAL '1 day'
      AND NOT EXISTS (SELECT 1 FROM family_members m WHERE m.user_id = a.id)
      AND NOT EXISTS (SELECT 1 FROM families f WHERE f.owner_id = a.id);
END;
$$;
REVOKE EXECUTE ON FUNCTION purge_text_checkins() FROM PUBLIC, anon, authenticated;

SELECT cron.schedule('purge-text-checkins', '53 3 * * *', $$SELECT purge_text_checkins()$$);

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
        -- Consent to texts this person gave, or asked someone for as an owner.
        'sms_consents', (
            SELECT COALESCE(jsonb_agg(row_to_json(sc)), '[]'::jsonb)
            FROM sms_consents sc
            WHERE sc.user_id = p_user_id OR sc.requested_by = p_user_id
        ),
        -- Matched on the number Supabase Auth verified, never users.phone.
        'sms_opt_out', (
            SELECT row_to_json(o) FROM sms_opt_outs o
            WHERE o.phone = '+' || auth_verified_phone()
        ),
        'sms_inbound', (
            SELECT COALESCE(jsonb_agg(row_to_json(si)), '[]'::jsonb)
            FROM sms_inbound si WHERE si.phone = '+' || auth_verified_phone()
        ),
        'exported_at', NOW()
    ) INTO result;

    RETURN result;
END;
$$ LANGUAGE plpgsql SECURITY DEFINER;

-- PostgREST finds a new table or function only after reloading its schema.
NOTIFY pgrst, 'reload schema';

COMMIT;
