-- Daily OK: Let someone check in for themselves, with friends to alert.
-- Migration: 00065_solo_family_mode (story TOP-016)
--
-- WHY
-- An owner could only watch over someone else. Someone who lives alone wants
-- their own daily check-in, and friends told when they miss it.
--
-- WHAT CHANGES
--   * families.mode: 'family' (default) or 'solo'. In a solo family the owner is
--     the one who checks in, and everyone else is a viewer.
--   * set_family_mode(): the only way in or out, for the owner alone. A direct
--     write to the column is refused.
--   * family_mode_status(): what the app shows, above all nobody_to_alert.
--   * The owner's membership row keeps role 'owner', because policies, routing and
--     acknowledge_alert() depend on it. member_checks_in() decides who is prompted.
--   * dispatch_scheduled_checkins() (00059), undispatched_checkins() and
--     run_escalation_tick() (00060), escalation_tick() (00056),
--     sync_receiver_timezone_from_user() (00052), redeem_invite() (00054) and
--     guard_families_client_write() (00051): those bodies, plus the mode.
--
-- BEHAVIOUR NOTE FOR SUPPORT: dispatch used to prompt anyone with receiver
-- settings, whatever their role. Someone who was a receiver and then became the
-- owner or a viewer kept getting prompts, their answer was refused, and the family
-- was told they missed it. They are no longer prompted.
--
-- NOT IN SOLO FAMILIES: battery, inactivity, drift and location alerts and the
-- digest. All of them go to the owner about somebody else.
--
-- BACKWARD-COMPATIBLE (CLAUDE.md, section A): one new column with a default, new
-- functions and triggers, and bodies replaced with identical signatures. Nothing
-- new is allowed through RLS. The triggers only act on solo families, which no
-- shipped app can create. Safe to replay.

BEGIN;

ALTER TABLE families ADD COLUMN IF NOT EXISTS mode TEXT NOT NULL DEFAULT 'family'
    CHECK (mode IN ('family', 'solo'));

-- Whether this member is someone who is asked to check in.
CREATE OR REPLACE FUNCTION member_checks_in(
    p_role user_role, p_user_id UUID, p_owner_id UUID, p_mode TEXT
)
RETURNS BOOLEAN
LANGUAGE sql IMMUTABLE AS $$
    SELECT p_role = 'receiver'
        OR (p_mode = 'solo' AND p_role = 'owner' AND p_user_id = p_owner_id);
$$;

-- -----------------------------------------------------------------------------
-- 1. Guards
-- -----------------------------------------------------------------------------
-- 00051's body, plus the mode.
CREATE OR REPLACE FUNCTION guard_families_client_write()
RETURNS TRIGGER
LANGUAGE plpgsql AS $$
BEGIN
    IF NOT is_client_role() THEN
        RETURN NEW;
    END IF;

    IF TG_OP = 'INSERT' THEN
        -- A new family always starts on the base allowance; the subscription
        -- webhook (service_role) upgrades it once a purchase is verified.
        NEW.subscription_tier := 'free';
        NEW.subscription_status := 'active';
        NEW.subscription_expires_at := NULL;
        NEW.free_tier_expires_at := NULL;
        NEW.max_receivers := 1;
        NEW.max_viewers := 0;
        NEW.mode := 'family';
    ELSE
        NEW.id := OLD.id;
        -- Ownership moves only through transfer_family_ownership() (00045).
        -- Raise rather than silently keep: the RLS WITH CHECK already rejected
        -- this write, and a quiet no-op would tell the caller it had worked.
        IF NEW.owner_id IS DISTINCT FROM OLD.owner_id THEN
            RAISE EXCEPTION 'Use transfer_family_ownership to change the owner'
                USING ERRCODE = 'insufficient_privilege';
        END IF;
        IF NEW.mode IS DISTINCT FROM OLD.mode THEN
            RAISE EXCEPTION 'Use set_family_mode to change the mode'
                USING ERRCODE = 'insufficient_privilege';
        END IF;
        NEW.subscription_tier := OLD.subscription_tier;
        NEW.subscription_status := OLD.subscription_status;
        NEW.subscription_expires_at := OLD.subscription_expires_at;
        NEW.free_tier_expires_at := OLD.free_tier_expires_at;
        NEW.max_receivers := OLD.max_receivers;
        NEW.max_viewers := OLD.max_viewers;
    END IF;
    RETURN NEW;
END;
$$;

-- Moving a solo family to a new owner would end the old owner's check-ins
-- without a word, so it has to be switched off first.
CREATE OR REPLACE FUNCTION guard_solo_family_owner()
RETURNS TRIGGER
LANGUAGE plpgsql AS $$
BEGIN
    RAISE EXCEPTION 'Turn off your own check-ins before transferring this family'
        USING ERRCODE = 'check_violation';
END;
$$;

DROP TRIGGER IF EXISTS families_guard_solo_owner ON families;
CREATE TRIGGER families_guard_solo_owner
    BEFORE UPDATE OF owner_id ON families
    FOR EACH ROW
    WHEN (OLD.mode = 'solo' AND NEW.owner_id IS DISTINCT FROM OLD.owner_id)
    EXECUTE FUNCTION guard_solo_family_owner();

-- The owner stays the active owner and everyone else a viewer. Without this a
-- second person could be monitored on one slot, and an app that transfers
-- ownership in separate writes could turn the only friend into something no alert
-- goes to.
-- SECURITY DEFINER: only to read the family row, whatever the caller may see.
CREATE OR REPLACE FUNCTION guard_solo_family_members()
RETURNS TRIGGER
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = public, pg_temp AS $$
DECLARE
    v_owner UUID;
    v_mode TEXT;
BEGIN
    -- The lock makes this wait for a set_family_mode() still in progress, and then
    -- read what it wrote.
    SELECT f.owner_id, f.mode INTO v_owner, v_mode FROM families f
    WHERE f.id = NEW.family_id
    FOR KEY SHARE;
    IF v_mode IS DISTINCT FROM 'solo' THEN
        RETURN NEW;
    END IF;

    IF (NEW.user_id = v_owner AND (NEW.role <> 'owner' OR NEW.status <> 'active'))
       OR (NEW.user_id <> v_owner AND NEW.role <> 'viewer' AND NEW.status = 'active') THEN
        RAISE EXCEPTION 'This family is set up for its owner''s own check-ins'
            USING ERRCODE = 'check_violation';
    END IF;
    RETURN NEW;
END;
$$;

DROP TRIGGER IF EXISTS family_members_guard_solo ON family_members;
CREATE TRIGGER family_members_guard_solo
    BEFORE INSERT OR UPDATE OF role, status, user_id, family_id ON family_members
    FOR EACH ROW EXECUTE FUNCTION guard_solo_family_members();

-- 00054's body, except that a receiver cannot join a solo family.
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
    v_owns_family BOOLEAN;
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
                                  ELSE v_family.max_viewers END;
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
    -- receiver ("Mom") is what the family sees, as before.
    SELECT EXISTS (SELECT 1 FROM families WHERE owner_id = p_user_id) INTO v_owns_family;
    IF NOT v_owns_family THEN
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

-- -----------------------------------------------------------------------------
-- 2. What the owner calls
-- -----------------------------------------------------------------------------
-- nobody_to_alert:  solo, and no active viewer. The app must say so plainly.
-- checkins_running: solo, and prompts are going out. False when paused or when the
--                   subscription has ended.
CREATE OR REPLACE FUNCTION family_mode_status(p_family_id UUID)
RETURNS JSONB
LANGUAGE plpgsql STABLE SECURITY DEFINER
SET search_path = public, pg_temp AS $$
DECLARE
    v_family families;
    v_viewers INT;
BEGIN
    SELECT * INTO v_family FROM families WHERE id = p_family_id;
    -- One answer for both, so it does not tell which families exist.
    IF v_family.owner_id IS DISTINCT FROM auth.uid() OR auth.uid() IS NULL THEN
        RAISE EXCEPTION 'Only the family owner can do this'
            USING ERRCODE = 'insufficient_privilege';
    END IF;

    SELECT COUNT(*) INTO v_viewers FROM family_members
    WHERE family_id = p_family_id AND role = 'viewer' AND status = 'active';

    RETURN jsonb_build_object(
        'family_id', p_family_id,
        'mode', v_family.mode,
        'viewer_count', v_viewers,
        'nobody_to_alert', v_family.mode = 'solo' AND v_viewers = 0,
        'checkins_running', v_family.mode = 'solo'
            AND subscription_allows_checkins(v_family.subscription_status, v_family.subscription_expires_at)
            AND EXISTS (
                SELECT 1 FROM family_members fm JOIN receiver_settings rs ON rs.family_member_id = fm.id
                WHERE fm.family_id = p_family_id AND fm.user_id = v_family.owner_id
                  AND fm.status = 'active' AND rs.is_active AND NOT rs.schedule_paused)
    );
END;
$$;

-- p_checkin_time and p_timezone are for 'solo'. Left out, they keep what is stored,
-- or start at 08:00 in the zone of the user's phone. Switching to 'solo' turns
-- alerts on, and with a time given it means every day at that time.
-- Returns family_mode_status().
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

REVOKE EXECUTE ON FUNCTION family_mode_status(UUID) FROM PUBLIC, anon;
REVOKE EXECUTE ON FUNCTION set_family_mode(UUID, TEXT, TIME, TEXT) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION family_mode_status(UUID) TO authenticated;
GRANT EXECUTE ON FUNCTION set_family_mode(UUID, TEXT, TIME, TEXT) TO authenticated;

-- -----------------------------------------------------------------------------
-- 3. Prompts and escalation. In each, member_checks_in() is the only change.
-- -----------------------------------------------------------------------------
-- 00052's body: the schedule follows the phone's timezone.
CREATE OR REPLACE FUNCTION sync_receiver_timezone_from_user()
RETURNS TRIGGER
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = public AS $$
BEGIN
    IF NEW.timezone IS DISTINCT FROM OLD.timezone AND is_valid_timezone(NEW.timezone) THEN
        UPDATE receiver_settings rs
        SET timezone = NEW.timezone
        FROM family_members fm
        JOIN families f ON f.id = fm.family_id
        WHERE rs.family_member_id = fm.id
          AND fm.user_id = NEW.id
          AND member_checks_in(fm.role, fm.user_id, f.owner_id, f.mode)
          AND rs.timezone IS DISTINCT FROM NEW.timezone;
    END IF;
    RETURN NEW;
END;
$$;

-- 00059's body.
CREATE OR REPLACE FUNCTION dispatch_scheduled_checkins()
RETURNS void AS $$
DECLARE
    -- A window is dispatched if it came due within this lookback and has no
    -- request yet today. Covers late or skipped pg_cron ticks.
    c_catch_up CONSTANT INTERVAL := INTERVAL '10 minutes';
    rec RECORD;
    v_tz TEXT;
    v_local_now TIMESTAMP;
    v_local_today DATE;
    v_local_midnight TIMESTAMPTZ;
    v_local_time TIME;
    current_dow TEXT;
    target_times TIME[];
    is_multi BOOLEAN;
    t TIME;
    v_due TIMESTAMP;
    v_slot_key TEXT;
    v_owner UUID;
    v_request_id UUID;
BEGIN
    FOR rec IN
        SELECT
            rs.id AS setting_id,
            fm.user_id AS receiver_id,
            fm.family_id,
            f.owner_id,
            rs.checkin_time,
            rs.timezone,
            rs.grace_period_minutes,
            rs.schedule_type,
            rs.weekend_checkin_time,
            rs.custom_schedule,
            rs.quiet_hours_start,
            rs.quiet_hours_end
        FROM receiver_settings rs
        JOIN family_members fm ON fm.id = rs.family_member_id
        JOIN families f ON f.id = fm.family_id
        WHERE rs.is_active = TRUE
          AND rs.schedule_paused = FALSE
          AND fm.status = 'active'
          AND member_checks_in(fm.role, fm.user_id, f.owner_id, f.mode)
          AND subscription_allows_checkins(f.subscription_status, f.subscription_expires_at)
    LOOP
        BEGIN
            v_tz := CASE WHEN is_valid_timezone(rec.timezone) THEN rec.timezone
                         ELSE 'America/New_York' END;
            v_local_now := NOW() AT TIME ZONE v_tz;
            v_local_today := v_local_now::date;
            -- Local midnight as an absolute instant, independent of the
            -- session timezone.
            v_local_midnight := v_local_today::timestamp AT TIME ZONE v_tz;
            v_local_time := v_local_now::time;
            current_dow := LOWER(TO_CHAR(v_local_now, 'Dy'));

            -- Quiet hours, including ranges that wrap midnight.
            IF rec.quiet_hours_start IS NOT NULL AND rec.quiet_hours_end IS NOT NULL THEN
                IF (rec.quiet_hours_start <= rec.quiet_hours_end
                        AND v_local_time BETWEEN rec.quiet_hours_start AND rec.quiet_hours_end)
                   OR (rec.quiet_hours_start > rec.quiet_hours_end
                        AND (v_local_time >= rec.quiet_hours_start OR v_local_time <= rec.quiet_hours_end))
                THEN
                    CONTINUE;
                END IF;
            END IF;

            CASE rec.schedule_type
                WHEN 'daily' THEN
                    target_times := ARRAY[rec.checkin_time];
                WHEN 'weekday_weekend' THEN
                    IF current_dow IN ('sat', 'sun') THEN
                        target_times := ARRAY[COALESCE(rec.weekend_checkin_time, rec.checkin_time)];
                    ELSE
                        target_times := ARRAY[rec.checkin_time];
                    END IF;
                WHEN 'custom' THEN
                    IF rec.custom_schedule IS NOT NULL
                       AND rec.custom_schedule->'multiTimes' ? current_dow
                       AND jsonb_typeof(rec.custom_schedule->'multiTimes'->current_dow) = 'array'
                       AND jsonb_array_length(rec.custom_schedule->'multiTimes'->current_dow) > 0
                    THEN
                        SELECT array_agg(elem::time)
                        INTO target_times
                        FROM jsonb_array_elements_text(rec.custom_schedule->'multiTimes'->current_dow) AS elem;
                    ELSIF rec.custom_schedule IS NOT NULL
                          AND rec.custom_schedule ? current_dow
                          AND rec.custom_schedule->>current_dow IS NOT NULL
                    THEN
                        target_times := ARRAY[(rec.custom_schedule->>current_dow)::time];
                    ELSE
                        CONTINUE;
                    END IF;
                ELSE
                    target_times := ARRAY[rec.checkin_time];
            END CASE;

            is_multi := COALESCE(array_length(target_times, 1), 0) > 1;
            v_owner := rec.owner_id;

            FOREACH t IN ARRAY target_times LOOP
                -- Seconds are ignored so "08:00:30" behaves like "08:00".
                v_due := v_local_today + date_trunc('minute', t::interval)::time;
                CONTINUE WHEN v_due > v_local_now OR v_due <= v_local_now - c_catch_up;

                -- slot_key distinguishes windows on a multi-window day; NULL on
                -- a single-window day keeps the legacy one-per-day dedup.
                v_slot_key := CASE WHEN is_multi THEN to_char(t, 'HH24:MI') ELSE NULL END;

                -- Per-slot: skip if this slot already has a check-in today.
                CONTINUE WHEN EXISTS (
                    SELECT 1 FROM checkins c
                    WHERE c.receiver_id = rec.receiver_id
                      AND c.family_id = rec.family_id
                      AND c.checked_in_at >= v_local_midnight
                      AND COALESCE(c.slot_key, '') = COALESCE(v_slot_key, '')
                );

                -- Per-slot idempotency: at most one scheduled request per slot
                -- per local day, however many ticks see the window as due.
                CONTINUE WHEN EXISTS (
                    SELECT 1 FROM checkin_requests cr
                    WHERE cr.receiver_id = rec.receiver_id
                      AND cr.family_id = rec.family_id
                      AND cr.type = 'scheduled'
                      AND cr.created_at >= v_local_midnight
                      AND COALESCE(cr.slot_key, '') = COALESCE(v_slot_key, '')
                );

                INSERT INTO checkin_requests (
                    family_id, receiver_id, requested_by, type, status,
                    escalation_step, next_escalation_at, slot_key
                ) VALUES (
                    rec.family_id,
                    rec.receiver_id,
                    v_owner,
                    'scheduled',
                    'pending',
                    0,
                    NOW() + (rec.grace_period_minutes || ' minutes')::interval,
                    v_slot_key
                )
                RETURNING id INTO v_request_id;

                PERFORM enqueue_dispatch(
                    '/send-checkin-notification',
                    v_request_id,
                    jsonb_build_object(
                        'receiver_id', rec.receiver_id,
                        'family_id', rec.family_id,
                        'type', 'scheduled',
                        'slot_key', v_slot_key
                    )
                );
            END LOOP;
        EXCEPTION WHEN OTHERS THEN
            -- One malformed row (bad custom_schedule time, etc.) must not stop
            -- every other receiver's check-in for this minute.
            RAISE WARNING 'dispatch_scheduled_checkins: skipped settings % (%): %',
                rec.setting_id, SQLSTATE, SQLERRM;
        END;
    END LOOP;
END;
$$ LANGUAGE plpgsql SECURITY DEFINER;

-- 00060's body: the check on the function above, so the two must agree.
CREATE OR REPLACE FUNCTION undispatched_checkins()
RETURNS INT
LANGUAGE sql STABLE SECURITY DEFINER
SET search_path = public, pg_temp AS $$
    WITH zones AS MATERIALIZED (
        SELECT name FROM pg_timezone_names
    ), settings AS (
        SELECT fm.user_id AS receiver_id, fm.family_id,
               rs.schedule_type, rs.checkin_time, rs.weekend_checkin_time, rs.custom_schedule,
               rs.quiet_hours_start AS quiet_from, rs.quiet_hours_end AS quiet_to,
               tz.name AS tz, NOW() AT TIME ZONE tz.name AS local_now,
               LOWER(TO_CHAR(NOW() AT TIME ZONE tz.name, 'Dy')) AS dow
        FROM receiver_settings rs
        JOIN family_members fm ON fm.id = rs.family_member_id
        JOIN families f ON f.id = fm.family_id
        LEFT JOIN zones z ON z.name = rs.timezone
        CROSS JOIN LATERAL (SELECT COALESCE(z.name, 'America/New_York') AS name) tz
        WHERE rs.is_active AND NOT rs.schedule_paused
          AND fm.status = 'active'
          AND member_checks_in(fm.role, fm.user_id, f.owner_id, f.mode)
          AND subscription_allows_checkins(f.subscription_status, f.subscription_expires_at)
    ), days AS (
        SELECT s.*, CASE
            WHEN schedule_type = 'custom' THEN CASE
                WHEN jsonb_typeof(custom_schedule->'multiTimes'->dow) = 'array'
                     AND custom_schedule->'multiTimes'->dow <> '[]' THEN custom_schedule->'multiTimes'->dow
                WHEN custom_schedule->>dow IS NOT NULL THEN jsonb_build_array(custom_schedule->>dow)
                ELSE '[]' END
            WHEN schedule_type = 'weekday_weekend' AND dow IN ('sat', 'sun')
                THEN jsonb_build_array(COALESCE(weekend_checkin_time, checkin_time)::text)
            ELSE jsonb_build_array(checkin_time::text)
        END AS times
        FROM settings s
        WHERE quiet_from IS NULL OR quiet_to IS NULL OR NOT CASE
            WHEN quiet_from <= quiet_to THEN local_now::time BETWEEN quiet_from AND quiet_to
            ELSE local_now::time >= quiet_from OR local_now::time <= quiet_to END
    ), slots AS (
        SELECT d.receiver_id, d.family_id, d.local_now,
               d.local_now::date::timestamp AT TIME ZONE d.tz AS local_midnight,
               -- Text that is not a time has no due moment, so it is not counted.
               CASE WHEN e.value ~ '^([01]?\d|2[0-3]):[0-5]\d(:[0-5]\d(\.\d+)?)?$'
                    THEN date_trunc('minute', e.value::time::interval) END AS at,
               jsonb_array_length(d.times) > 1 AS is_multi
        FROM days d CROSS JOIN LATERAL jsonb_array_elements_text(d.times) e
    )
    SELECT COUNT(*)::int FROM slots s
    WHERE s.local_now::date + s.at <= s.local_now
      -- dispatch_scheduled_checkins' catch-up window.
      AND s.local_now::date + s.at > s.local_now - INTERVAL '10 minutes'
      AND NOT EXISTS (
          SELECT 1 FROM checkins c
          WHERE c.receiver_id = s.receiver_id AND c.family_id = s.family_id
            AND c.checked_in_at >= s.local_midnight
            AND COALESCE(c.slot_key, '') = CASE WHEN s.is_multi THEN to_char(s.at, 'HH24:MI') ELSE '' END)
      AND NOT EXISTS (
          SELECT 1 FROM checkin_requests cr
          WHERE cr.receiver_id = s.receiver_id AND cr.family_id = s.family_id
            AND cr.type = 'scheduled' AND cr.created_at >= s.local_midnight
            AND COALESCE(cr.slot_key, '') = CASE WHEN s.is_multi THEN to_char(s.at, 'HH24:MI') ELSE '' END);
$$;

-- 00056's body. Matching the solo owner's row is what makes their escalation
-- switch and reminder interval count.
CREATE OR REPLACE FUNCTION escalation_tick()
RETURNS void AS $$
DECLARE
    rec RECORD;
BEGIN
    FOR rec IN
        SELECT
            cr.id AS request_id,
            cr.family_id,
            cr.receiver_id,
            cr.escalation_step,
            cr.requested_by,
            f.owner_id,
            COALESCE(rs.reminder_interval_minutes, 30) AS reminder_interval_minutes
        FROM checkin_requests cr
        JOIN families f ON f.id = cr.family_id
        LEFT JOIN family_members fm
               ON fm.family_id = cr.family_id
              AND fm.user_id = cr.receiver_id
              AND member_checks_in(fm.role, fm.user_id, f.owner_id, f.mode)
        LEFT JOIN receiver_settings rs ON rs.family_member_id = fm.id
        WHERE cr.status = 'pending'
          AND cr.next_escalation_at <= NOW()
          AND COALESCE(rs.escalation_enabled, TRUE) = TRUE
          AND (cr.snoozed_until IS NULL OR cr.snoozed_until <= NOW())
    LOOP
        IF rec.escalation_step >= 3 THEN
            -- Closing the request cancels its unconfirmed sends, so wait for
            -- them: with a short reminder interval the viewers' alert may still
            -- be retrying. Two hours outlasts every retry; the limit is there so
            -- a stopped sweep cannot hold requests open for good.
            UPDATE checkin_requests cr
            SET status = 'missed'
            WHERE cr.id = rec.request_id
              AND cr.status = 'pending'
              AND NOT EXISTS (
                  SELECT 1 FROM dispatch_outbox o
                  WHERE o.checkin_request_id = cr.id
                    AND o.status IN ('sent', 'retry')
                    AND GREATEST(o.created_at, cr.snoozed_until) > NOW() - INTERVAL '2 hours'
              );
        ELSE
            UPDATE checkin_requests
            SET escalation_step = rec.escalation_step + 1,
                next_escalation_at = NOW() + (rec.reminder_interval_minutes || ' minutes')::interval
            WHERE id = rec.request_id
              AND status = 'pending';

            -- Answered between the SELECT and this UPDATE: nothing to send.
            CONTINUE WHEN NOT FOUND;

            PERFORM enqueue_dispatch(
                '/escalation-tick',
                rec.request_id,
                jsonb_build_object(
                    'request_id', rec.request_id,
                    'receiver_id', rec.receiver_id,
                    'family_id', rec.family_id,
                    'escalation_step', rec.escalation_step + 1,
                    'owner_id', rec.owner_id
                )
            );
        END IF;
    END LOOP;
END;
$$ LANGUAGE plpgsql SECURITY DEFINER;

-- 00060's body.
CREATE OR REPLACE FUNCTION run_escalation_tick()
RETURNS void
LANGUAGE plpgsql AS $$
DECLARE
    v_last_id BIGINT;
    v_due INT;
    v_enqueued INT;
BEGIN
    SELECT COALESCE(MAX(id), 0) INTO v_last_id FROM public.dispatch_outbox;

    BEGIN
        -- escalation_tick's own conditions. Requests at step 3 are closed, not sent.
        SELECT COUNT(*) INTO v_due
        FROM public.checkin_requests cr
        JOIN public.families f ON f.id = cr.family_id
        LEFT JOIN public.family_members fm
               ON fm.family_id = cr.family_id AND fm.user_id = cr.receiver_id
              AND public.member_checks_in(fm.role, fm.user_id, f.owner_id, f.mode)
        LEFT JOIN public.receiver_settings rs ON rs.family_member_id = fm.id
        WHERE cr.status = 'pending'
          AND cr.escalation_step < 3
          AND cr.next_escalation_at <= NOW()
          AND COALESCE(rs.escalation_enabled, TRUE)
          AND (cr.snoozed_until IS NULL OR cr.snoozed_until <= NOW());
    EXCEPTION WHEN OTHERS THEN
        RAISE WARNING 'escalation due count failed (%): %', SQLSTATE, SQLERRM;
    END;

    PERFORM public.escalation_tick();

    BEGIN
        SELECT COUNT(*) INTO v_enqueued FROM public.dispatch_outbox
        WHERE id > v_last_id AND created_at = NOW() AND path = '/escalation-tick';
        INSERT INTO public.dispatch_heartbeats (job, due, enqueued)
        VALUES ('escalation', v_due, v_enqueued);
    EXCEPTION WHEN OTHERS THEN
        RAISE WARNING 'escalation heartbeat not recorded (%): %', SQLSTATE, SQLERRM;
    END;
END;
$$;

-- PostgREST finds new columns and functions only after reloading its schema.
NOTIFY pgrst, 'reload schema';

COMMIT;
