-- Daily OK: Let an owner invite someone who is alerted when a check-in is missed.
-- Migration: 00066_viewer_invites (story TOP-024)
--
-- WHY
-- Plans, policies and escalation all know viewers, but nothing could invite one, so
-- the last escalation step had nobody to go to. On the free plan the limit is 0,
-- which left someone checking in for themselves with nobody to alert at all.
--
-- WHAT CHANGES
--   * solo_free_viewers(): how many friends a solo family gets without paying. This
--     is the one place to change it.
--   * family_viewer_limit(): the limit that counts, from the mode and max_viewers.
--     max_viewers itself still holds only what was paid for, so a purchase, a renewal
--     or a client insert (00051 forces 0) cannot overwrite the free friend.
--   * create_viewer_invite(), list_family_viewers(), revoke_viewer_invite(),
--     remove_family_viewer(): for the edge function /family-viewers only. The caller
--     passes the signed-in user, and each function checks that they own the family.
--   * redeem_invite() and set_family_mode() (00065), handle_subscription_downgrade()
--     (00005): those bodies, using the limit above. redeem_invite() also no longer
--     lets an owner without a membership row join their own family as a viewer, and
--     leaves the role and name of someone who checks in to another family alone.
--   * Apps cannot see viewer invites in invite_tokens. See section 4.
--
-- WHAT HAPPENS TO THE FREE FRIEND
--   * Smaller plan, or none: the friend who joined first stays.
--   * Grace period over: nobody is removed. Check-ins stop until the owner pays.
--   * Leaving solo mode: viewers beyond the paid limit are removed, as family mode
--     never had a free one. Going back to solo does not bring them back; they need a
--     new invite, and family_mode_status() says nobody_to_alert until then.
--
-- BACKWARD-COMPATIBLE (CLAUDE.md, section A): new functions, bodies replaced with
-- identical signatures, and a policy that hides only rows that did not exist before.
-- Edge functions deployed ahead of it answer /family-viewers with a 503. Safe to replay.

BEGIN;

-- -----------------------------------------------------------------------------
-- 1. The limit
-- -----------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION solo_free_viewers()
RETURNS INT
LANGUAGE sql IMMUTABLE AS $$ SELECT 1 $$;

CREATE OR REPLACE FUNCTION family_viewer_limit(p_mode TEXT, p_max_viewers INT)
RETURNS INT
LANGUAGE sql IMMUTABLE AS $$
    SELECT GREATEST(COALESCE(p_max_viewers, 0), CASE WHEN p_mode = 'solo' THEN solo_free_viewers() ELSE 0 END);
$$;

-- Keeps those who joined first.
CREATE OR REPLACE FUNCTION deactivate_excess_viewers(p_family_id UUID, p_limit INT)
RETURNS void
LANGUAGE sql
SET search_path = public, pg_temp AS $$
    UPDATE family_members SET status = 'deactivated'
    WHERE id IN (
        SELECT fm.id FROM family_members fm
        WHERE fm.family_id = p_family_id AND fm.role = 'viewer' AND fm.status = 'active'
        ORDER BY fm.joined_at ASC, fm.id
        OFFSET p_limit
    );
$$;

-- 00005's body, except for the viewers.
CREATE OR REPLACE FUNCTION handle_subscription_downgrade()
RETURNS TRIGGER AS $$
BEGIN
    -- Only act when max_receivers decreased
    IF NEW.max_receivers < OLD.max_receivers THEN
        -- Deactivate excess active receivers (keep the oldest by joined_at)
        UPDATE family_members
        SET status = 'deactivated'
        WHERE id IN (
            SELECT fm.id
            FROM family_members fm
            WHERE fm.family_id = NEW.id
              AND fm.role = 'receiver'
              AND fm.status = 'active'
            ORDER BY fm.joined_at ASC
            OFFSET NEW.max_receivers
        );
    END IF;

    IF NEW.max_viewers < OLD.max_viewers THEN
        PERFORM deactivate_excess_viewers(NEW.id, family_viewer_limit(NEW.mode, NEW.max_viewers));
    END IF;

    RETURN NEW;
END;
$$ LANGUAGE plpgsql SECURITY DEFINER;

-- -----------------------------------------------------------------------------
-- 2. Joining, and leaving solo mode
-- -----------------------------------------------------------------------------
-- 00065's body, except the owner check, the viewer limit, and that someone who checks in
-- to another family keeps their role and name when they join this one as a viewer.
CREATE OR REPLACE FUNCTION redeem_invite(
    p_invite_id UUID,
    p_user_id UUID,
    p_timezone TEXT DEFAULT NULL
)
RETURNS JSONB
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = public AS $$
DECLARE
    v_invite invite_tokens;
    v_family families;
    v_member family_members;
    v_limit INT;
    v_active INT;
    v_tz TEXT;
    v_keeps_profile BOOLEAN;
    v_owner_name TEXT;
BEGIN
    SELECT * INTO v_invite
    FROM invite_tokens
    WHERE id = p_invite_id
    FOR UPDATE;

    IF NOT FOUND
       OR v_invite.used_by IS NOT NULL
       OR v_invite.expires_at <= NOW()
       OR v_invite.role NOT IN ('receiver', 'viewer') THEN
        RETURN jsonb_build_object('status', 'invalid');
    END IF;

    SELECT * INTO v_family FROM families WHERE id = v_invite.family_id FOR UPDATE;
    IF NOT FOUND THEN
        RETURN jsonb_build_object('status', 'invalid');
    END IF;

    SELECT display_name INTO v_owner_name FROM users WHERE id = v_family.owner_id;

    -- Some owners have no membership row (see 00021), so the check below misses them,
    -- and they would become a viewer of their own family.
    IF v_family.owner_id = p_user_id THEN
        RETURN jsonb_build_object(
            'status', 'already_member',
            'family_id', v_invite.family_id,
            'role', 'owner',
            'owner_name', v_owner_name
        );
    END IF;

    SELECT * INTO v_member
    FROM family_members
    WHERE family_id = v_invite.family_id AND user_id = p_user_id;

    IF FOUND AND v_member.status = 'active' THEN
        RETURN jsonb_build_object(
            'status', 'already_member',
            'family_id', v_invite.family_id,
            'role', v_member.role,
            'owner_name', v_owner_name
        );
    END IF;

    -- In a solo family the owner is the one who checks in.
    IF v_family.mode = 'solo' AND v_invite.role = 'receiver' THEN
        RETURN jsonb_build_object('status', 'limit_reached', 'family_id', v_invite.family_id);
    END IF;

    -- Plan limit, checked at the moment of joining (the family row is locked,
    -- so two concurrent joins cannot both take the last slot).
    v_limit := CASE v_invite.role WHEN 'receiver' THEN v_family.max_receivers
                                  ELSE family_viewer_limit(v_family.mode, v_family.max_viewers) END;
    SELECT count(*) INTO v_active
    FROM family_members
    WHERE family_id = v_invite.family_id
      AND role = v_invite.role
      AND status = 'active'
      AND user_id <> p_user_id;
    IF v_active >= COALESCE(v_limit, 0) THEN
        RETURN jsonb_build_object('status', 'limit_reached', 'family_id', v_invite.family_id);
    END IF;

    INSERT INTO family_members (family_id, user_id, role, status, joined_at)
    VALUES (v_invite.family_id, p_user_id, v_invite.role, 'active', NOW())
    ON CONFLICT (family_id, user_id) DO UPDATE
        SET role = EXCLUDED.role,
            status = 'active',
            joined_at = EXCLUDED.joined_at
    RETURNING * INTO v_member;

    IF v_invite.role = 'receiver' THEN
        SELECT CASE
                   WHEN is_valid_timezone(p_timezone) THEN p_timezone
                   WHEN is_valid_timezone(u.timezone) THEN u.timezone
                   ELSE 'America/New_York'
               END
        INTO v_tz
        FROM users u WHERE u.id = p_user_id;

        INSERT INTO receiver_settings (family_member_id, checkin_time, timezone, receiver_mode)
        VALUES (
            v_member.id,
            COALESCE(v_invite.checkin_time, '08:00'),
            COALESCE(v_tz, 'America/New_York'),
            COALESCE(v_invite.receiver_mode, 'standard')
        )
        ON CONFLICT (family_member_id) DO UPDATE
            SET checkin_time = EXCLUDED.checkin_time,
                timezone = EXCLUDED.timezone,
                receiver_mode = EXCLUDED.receiver_mode,
                is_active = TRUE;
    END IF;

    -- users.role drives app routing. Someone who owns a family stays an owner
    -- and keeps the name they chose; otherwise the owner's name for the
    -- receiver ("Mom") is what the family sees, as before. A friend's name for someone
    -- must not replace it in the alerts about them, so it stays when they join as a viewer.
    SELECT EXISTS (SELECT 1 FROM families WHERE owner_id = p_user_id)
        OR (v_invite.role = 'viewer' AND EXISTS (
            SELECT 1 FROM family_members
            WHERE user_id = p_user_id AND role = 'receiver' AND status = 'active'
        ))
    INTO v_keeps_profile;
    IF NOT v_keeps_profile THEN
        UPDATE users
        SET role = v_invite.role,
            display_name = CASE
                WHEN v_invite.name IS NOT NULL AND btrim(v_invite.name) <> '' THEN v_invite.name
                ELSE display_name
            END
        WHERE id = p_user_id;
    END IF;

    UPDATE invite_tokens SET used_by = p_user_id WHERE id = v_invite.id;

    -- Any other open invite this family sent to the same person is now moot;
    -- leaving it live let a removed receiver silently re-join via auto-join.
    UPDATE invite_tokens
    SET expires_at = NOW()
    WHERE family_id = v_invite.family_id
      AND id <> v_invite.id
      AND used_by IS NULL
      AND expires_at > NOW()
      AND v_invite.phone IS NOT NULL
      AND phones_match(phone, v_invite.phone);

    RETURN jsonb_build_object(
        'status', 'joined',
        'family_id', v_invite.family_id,
        'member_id', v_member.id,
        'role', v_invite.role,
        'checkin_time', v_invite.checkin_time,
        'name', v_invite.name,
        'owner_name', v_owner_name
    );
END;
$$;

-- 00065's body, except that leaving solo mode ends the free friend.
CREATE OR REPLACE FUNCTION set_family_mode(
    p_family_id UUID,
    p_mode TEXT,
    p_checkin_time TIME DEFAULT NULL,
    p_timezone TEXT DEFAULT NULL
)
RETURNS JSONB
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = public, pg_temp AS $$
DECLARE
    v_family families;
    v_member_id UUID;
    v_starting BOOLEAN;
    v_tz TEXT;
BEGIN
    SELECT * INTO v_family FROM families WHERE id = p_family_id FOR UPDATE;
    IF v_family.owner_id IS DISTINCT FROM auth.uid() OR auth.uid() IS NULL THEN
        RAISE EXCEPTION 'Only the family owner can do this'
            USING ERRCODE = 'insufficient_privilege';
    END IF;
    IF p_mode IS NULL OR p_mode NOT IN ('family', 'solo') THEN
        RAISE EXCEPTION 'Unknown mode' USING ERRCODE = 'invalid_parameter_value';
    END IF;

    IF p_mode = 'family' THEN
        IF v_family.mode = 'solo' THEN
            UPDATE families SET mode = 'family' WHERE id = p_family_id;
            -- The free friend is for solo families only; paid viewers stay.
            PERFORM deactivate_excess_viewers(p_family_id, family_viewer_limit('family', v_family.max_viewers));
            -- No reason stored, so that renewing does not turn it back on.
            UPDATE receiver_settings rs
            SET is_active = FALSE, deactivated_reason = NULL
            FROM family_members fm
            WHERE rs.family_member_id = fm.id
              AND fm.family_id = p_family_id AND fm.user_id = v_family.owner_id;
            -- Friends must not be alerted about a check-in that was called off.
            UPDATE checkin_requests SET status = 'expired'
            WHERE family_id = p_family_id AND receiver_id = v_family.owner_id AND status = 'pending';
        END IF;
        RETURN family_mode_status(p_family_id);
    END IF;

    v_starting := v_family.mode <> 'solo';
    IF v_starting AND EXISTS (
        SELECT 1 FROM family_members
        WHERE family_id = p_family_id AND user_id <> v_family.owner_id
          AND role <> 'viewer' AND status = 'active'
    ) THEN
        RAISE EXCEPTION 'Someone else already checks in to this family'
            USING ERRCODE = 'check_violation';
    END IF;

    -- Some owners have no membership row (see 00021).
    INSERT INTO family_members (family_id, user_id, role, status, joined_at)
    VALUES (p_family_id, v_family.owner_id, 'owner', 'active', NOW())
    ON CONFLICT (family_id, user_id) DO UPDATE SET role = 'owner', status = 'active'
    RETURNING id INTO v_member_id;

    IF is_valid_timezone(p_timezone) THEN
        v_tz := p_timezone;
    ELSIF v_starting THEN
        SELECT u.timezone INTO v_tz FROM users u
        WHERE u.id = v_family.owner_id AND is_valid_timezone(u.timezone);
    END IF;

    INSERT INTO receiver_settings (family_member_id, checkin_time, timezone)
    VALUES (v_member_id, COALESCE(p_checkin_time, '08:00'), COALESCE(v_tz, 'America/New_York'))
    ON CONFLICT (family_member_id) DO NOTHING;
    -- Always an UPDATE for the timezone: on INSERT, 00052's trigger takes New York
    -- for the column default and replaces it, also when the caller asked for it.
    UPDATE receiver_settings
    SET checkin_time = COALESCE(p_checkin_time, checkin_time),
        timezone = COALESCE(v_tz, timezone),
        is_active = is_active OR v_starting,
        schedule_paused = schedule_paused AND NOT v_starting,
        -- The row may be from when someone else owned the family and this person
        -- was its receiver. Their schedule would hide the time chosen now, and
        -- their alerts switch would leave the friends out.
        escalation_enabled = escalation_enabled OR v_starting,
        receiver_mode = CASE WHEN v_starting THEN 'standard' ELSE receiver_mode END,
        schedule_type = CASE WHEN v_starting AND p_checkin_time IS NOT NULL THEN 'daily' ELSE schedule_type END,
        quiet_hours_start = CASE WHEN v_starting AND p_checkin_time IS NOT NULL THEN NULL ELSE quiet_hours_start END,
        quiet_hours_end = CASE WHEN v_starting AND p_checkin_time IS NOT NULL THEN NULL ELSE quiet_hours_end END
    WHERE family_member_id = v_member_id;

    UPDATE families SET mode = 'solo' WHERE id = p_family_id AND mode <> 'solo';
    RETURN family_mode_status(p_family_id);
END;
$$;

-- -----------------------------------------------------------------------------
-- 3. What /family-viewers calls
-- -----------------------------------------------------------------------------
-- Each returns 'not_owner' for a family that does not exist too, so the answer does
-- not tell which families exist.

-- Open invites count toward the limit, so an owner cannot send more than can be
-- accepted. A second invite to the same number replaces the first, also when that was
-- to check in, as /invite-receiver does the other way round. Raises unique_violation
-- when the pairing code is taken; the caller tries another.
CREATE OR REPLACE FUNCTION create_viewer_invite(
    p_family_id UUID,
    p_owner_id UUID,
    p_name TEXT,
    p_phone TEXT,
    p_token TEXT,
    p_pairing_code TEXT
)
RETURNS JSONB
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = public, pg_temp AS $$
DECLARE
    v_family families;
    v_limit INT;
    v_active INT;
    v_pending INT;
    v_invite invite_tokens;
BEGIN
    -- redeem_invite() takes the same lock, so nobody joins between the count and the insert.
    SELECT * INTO v_family FROM families WHERE id = p_family_id FOR UPDATE;
    IF v_family.owner_id IS DISTINCT FROM p_owner_id OR p_owner_id IS NULL THEN
        RETURN jsonb_build_object('status', 'not_owner');
    END IF;

    v_limit := family_viewer_limit(v_family.mode, v_family.max_viewers);
    SELECT count(*) INTO v_active FROM family_members
    WHERE family_id = p_family_id AND role = 'viewer' AND status = 'active';
    SELECT count(*) INTO v_pending FROM invite_tokens
    WHERE family_id = p_family_id AND role = 'viewer' AND used_by IS NULL AND expires_at > NOW()
      AND NOT phones_match(phone, p_phone);
    IF v_active + v_pending >= v_limit THEN
        RETURN jsonb_build_object('status', 'limit_reached', 'max_viewers', v_limit,
            'viewer_count', v_active, 'pending_count', v_pending);
    END IF;

    -- SKIP LOCKED: an invite being accepted right now is locked by redeem_invite(),
    -- which is waiting for the family row. Waiting for it here would be a deadlock.
    UPDATE invite_tokens SET expires_at = NOW()
    WHERE id IN (
        SELECT id FROM invite_tokens
        WHERE family_id = p_family_id AND used_by IS NULL AND expires_at > NOW()
          AND phones_match(phone, p_phone)
        FOR UPDATE SKIP LOCKED
    );

    INSERT INTO invite_tokens (family_id, role, phone, name, token, pairing_code)
    VALUES (p_family_id, 'viewer', p_phone, p_name, p_token, p_pairing_code)
    RETURNING * INTO v_invite;

    RETURN jsonb_build_object('status', 'created', 'invite_id', v_invite.id,
        'expires_at', v_invite.expires_at, 'mode', v_family.mode);
END;
$$;

CREATE OR REPLACE FUNCTION list_family_viewers(p_family_id UUID, p_owner_id UUID)
RETURNS JSONB
LANGUAGE plpgsql STABLE SECURITY DEFINER
SET search_path = public, pg_temp AS $$
DECLARE
    v_family families;
BEGIN
    SELECT * INTO v_family FROM families WHERE id = p_family_id;
    IF v_family.owner_id IS DISTINCT FROM p_owner_id OR p_owner_id IS NULL THEN
        RETURN jsonb_build_object('status', 'not_owner');
    END IF;

    RETURN jsonb_build_object(
        'status', 'ok',
        'mode', v_family.mode,
        'max_viewers', family_viewer_limit(v_family.mode, v_family.max_viewers),
        'viewers', (
            SELECT COALESCE(jsonb_agg(jsonb_build_object(
                'user_id', fm.user_id, 'name', u.display_name, 'joined_at', fm.joined_at
            ) ORDER BY fm.joined_at, fm.id), '[]'::jsonb)
            FROM family_members fm JOIN users u ON u.id = fm.user_id
            WHERE fm.family_id = p_family_id AND fm.role = 'viewer' AND fm.status = 'active'
        ),
        'invites', (
            SELECT COALESCE(jsonb_agg(jsonb_build_object(
                'id', i.id, 'name', i.name, 'phone', i.phone, 'token', i.token,
                'pairing_code', i.pairing_code, 'created_at', i.created_at, 'expires_at', i.expires_at
            ) ORDER BY i.created_at, i.id), '[]'::jsonb)
            FROM invite_tokens i
            WHERE i.family_id = p_family_id AND i.role = 'viewer'
              AND i.used_by IS NULL AND i.expires_at > NOW()
        )
    );
END;
$$;

-- 'not_found' when it was already used, revoked or expired, or is not a viewer invite.
CREATE OR REPLACE FUNCTION revoke_viewer_invite(p_family_id UUID, p_owner_id UUID, p_invite_id UUID)
RETURNS JSONB
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = public, pg_temp AS $$
BEGIN
    IF p_owner_id IS NULL OR NOT EXISTS (
        SELECT 1 FROM families WHERE id = p_family_id AND owner_id = p_owner_id
    ) THEN
        RETURN jsonb_build_object('status', 'not_owner');
    END IF;

    UPDATE invite_tokens SET expires_at = NOW()
    WHERE id = p_invite_id AND family_id = p_family_id AND role = 'viewer'
      AND used_by IS NULL AND expires_at > NOW();
    RETURN jsonb_build_object('status', CASE WHEN FOUND THEN 'revoked' ELSE 'not_found' END);
END;
$$;

CREATE OR REPLACE FUNCTION remove_family_viewer(p_family_id UUID, p_owner_id UUID, p_user_id UUID)
RETURNS JSONB
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = public, pg_temp AS $$
BEGIN
    PERFORM 1 FROM families WHERE id = p_family_id AND owner_id = p_owner_id FOR UPDATE;
    IF NOT FOUND THEN
        RETURN jsonb_build_object('status', 'not_owner');
    END IF;

    UPDATE family_members SET status = 'deactivated'
    WHERE family_id = p_family_id AND user_id = p_user_id AND role = 'viewer' AND status = 'active';
    IF NOT FOUND THEN
        RETURN jsonb_build_object('status', 'not_found');
    END IF;

    -- An open invite to the same number would let them straight back in at their next
    -- sign-in (auto-join).
    UPDATE invite_tokens i SET expires_at = NOW()
    WHERE i.id IN (
        SELECT o.id FROM invite_tokens o
        WHERE o.family_id = p_family_id AND o.used_by IS NULL AND o.expires_at > NOW()
          AND (EXISTS (SELECT 1 FROM auth.users a WHERE a.id = p_user_id AND phones_match(a.phone, o.phone))
               OR EXISTS (SELECT 1 FROM invite_tokens used
                          WHERE used.family_id = p_family_id AND used.used_by = p_user_id
                            AND phones_match(used.phone, o.phone)))
        FOR UPDATE OF o SKIP LOCKED
    );
    RETURN jsonb_build_object('status', 'removed');
END;
$$;

REVOKE EXECUTE ON FUNCTION deactivate_excess_viewers(UUID, INT) FROM PUBLIC, anon, authenticated;
REVOKE EXECUTE ON FUNCTION create_viewer_invite(UUID, UUID, TEXT, TEXT, TEXT, TEXT) FROM PUBLIC, anon, authenticated;
REVOKE EXECUTE ON FUNCTION list_family_viewers(UUID, UUID) FROM PUBLIC, anon, authenticated;
REVOKE EXECUTE ON FUNCTION revoke_viewer_invite(UUID, UUID, UUID) FROM PUBLIC, anon, authenticated;
REVOKE EXECUTE ON FUNCTION remove_family_viewer(UUID, UUID, UUID) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION create_viewer_invite(UUID, UUID, TEXT, TEXT, TEXT, TEXT) TO service_role;
GRANT EXECUTE ON FUNCTION list_family_viewers(UUID, UUID) TO service_role;
GRANT EXECUTE ON FUNCTION revoke_viewer_invite(UUID, UUID, UUID) TO service_role;
GRANT EXECUTE ON FUNCTION remove_family_viewer(UUID, UUID, UUID) TO service_role;

-- -----------------------------------------------------------------------------
-- 4. Installed apps
-- -----------------------------------------------------------------------------
-- The iOS app lists every open invite it can read as someone waiting to check in, and
-- "Re-send" makes a new invite of that kind. On a viewer invite that would replace it
-- and turn the friend into someone who is asked to check in every day. So apps see
-- viewer invites through /family-viewers only.
DROP POLICY IF EXISTS "Viewer invites are managed by the server" ON invite_tokens;
CREATE POLICY "Viewer invites are managed by the server"
    ON invite_tokens AS RESTRICTIVE FOR ALL TO anon, authenticated
    USING (role <> 'viewer');

-- PostgREST finds new functions only after reloading its schema.
NOTIFY pgrst, 'reload schema';

COMMIT;
