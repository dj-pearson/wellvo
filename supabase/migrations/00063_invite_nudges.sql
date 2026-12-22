-- Daily OK: Remind families whose receiver never finished setting up.
-- Migration: 00063_invite_nudges (story TOP-013)
--
-- WHY
-- An invite nobody opened just expired after 7 days. Nobody was told, and the
-- family never got its first check-in.
--
-- WHAT CHANGES
--   * enqueue_invite_nudges(): hourly. Posts to /invite-nudge once per stage per
--     invite: 24 and 72 hours after it was sent for the owner, 48 for the one
--     text to the receiver. The server only sends that text when
--     INVITE_REMINDER_SMS_ENABLED is 'true'.
--   * start_invite_nudge(): what /invite-nudge calls before it sends anything.
--     Decides again, because a retry can arrive after the person has joined or
--     after 9pm, and keeps the invite working for another 7 days.
--   * invite_nudges: one row per invite and stage.
--   * invite_reminder_texts: one row per phone number ever texted, as a hash.
--     Separate because expired invites are deleted every night (00005), and an
--     owner who sends a second invite must not cause a second text.
--   * dispatch_outbox: a row can now be about an invite instead of a check-in
--     request, so nudges are retried the same way. sweep_dispatch_outbox()
--     (00056) and dispatch_health() (00060): those bodies, plus that.
--   * A used invite whose user is deleted stays used. 00050 clears used_by then,
--     which made the invite look as if nobody had ever joined with it.
--
-- STAGES
-- A stage is due for 24 hours, so quiet hours only delay it. An invite older
-- than 4 days when this first runs gets nothing.
--
-- BACKWARD-COMPATIBLE (CLAUDE.md, section A): new tables, functions and one new
-- cron job; one NOT NULL dropped on a server-only table; two bodies replaced with
-- identical signatures. If it runs before the edge functions are deployed,
-- /invite-nudge answers 404 and the next hourly run tries again. Safe to replay.

BEGIN;

-- -----------------------------------------------------------------------------
-- 1. Tables
-- -----------------------------------------------------------------------------
-- CASCADE: an invite is deleted once it has expired, and with its family.
ALTER TABLE dispatch_outbox
    ADD COLUMN IF NOT EXISTS invite_id UUID REFERENCES invite_tokens(id) ON DELETE CASCADE;
ALTER TABLE dispatch_outbox ALTER COLUMN checkin_request_id DROP NOT NULL;
ALTER TABLE dispatch_outbox DROP CONSTRAINT IF EXISTS dispatch_outbox_one_subject;
ALTER TABLE dispatch_outbox ADD CONSTRAINT dispatch_outbox_one_subject
    CHECK (num_nonnulls(checkin_request_id, invite_id) = 1);
CREATE INDEX IF NOT EXISTS idx_dispatch_outbox_invite
    ON dispatch_outbox(invite_id) WHERE invite_id IS NOT NULL;

CREATE TABLE IF NOT EXISTS invite_nudges (
    invite_id UUID NOT NULL REFERENCES invite_tokens(id) ON DELETE CASCADE,
    stage INT NOT NULL CHECK (stage IN (24, 48, 72)),
    outbox_id BIGINT REFERENCES dispatch_outbox(id) ON DELETE SET NULL,
    -- Set by the server once a push was accepted, so a retry for the email alone
    -- does not push again.
    push_sent_at TIMESTAMPTZ,
    created_at TIMESTAMPTZ NOT NULL DEFAULT NOW(),
    PRIMARY KEY (invite_id, stage)
);
CREATE INDEX IF NOT EXISTS idx_invite_nudges_outbox ON invite_nudges(outbox_id);

CREATE TABLE IF NOT EXISTS invite_reminder_texts (
    id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
    phone_hash TEXT NOT NULL UNIQUE,
    family_id UUID REFERENCES families(id) ON DELETE SET NULL,
    -- sending:   handed to the server; its answer is not known (yet)
    -- opted_out: Twilio refused because this person had replied STOP
    outcome TEXT NOT NULL DEFAULT 'sending'
        CHECK (outcome IN ('sending', 'sent', 'failed', 'opted_out')),
    created_at TIMESTAMPTZ NOT NULL DEFAULT NOW()
);
CREATE INDEX IF NOT EXISTS idx_invite_reminder_texts_family ON invite_reminder_texts(family_id, created_at);

-- RLS on with no policy, and no table grants to clients: server-side only.
ALTER TABLE invite_nudges ENABLE ROW LEVEL SECURITY;
ALTER TABLE invite_reminder_texts ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON TABLE invite_nudges, invite_reminder_texts FROM PUBLIC, anon, authenticated;
GRANT SELECT, UPDATE ON TABLE invite_nudges, invite_reminder_texts TO service_role;

CREATE OR REPLACE FUNCTION keep_used_invite_closed()
RETURNS TRIGGER
LANGUAGE plpgsql AS $$
BEGIN
    NEW.expires_at := LEAST(NEW.expires_at, NOW());
    RETURN NEW;
END;
$$;
DROP TRIGGER IF EXISTS invite_tokens_keep_used_closed ON invite_tokens;
CREATE TRIGGER invite_tokens_keep_used_closed
    BEFORE UPDATE OF used_by ON invite_tokens
    FOR EACH ROW
    WHEN (OLD.used_by IS NOT NULL AND NEW.used_by IS NULL)
    EXECUTE FUNCTION keep_used_invite_closed();

-- -----------------------------------------------------------------------------
-- 2. Who gets one, and when
-- -----------------------------------------------------------------------------
-- 9pm to 9am local time. An unknown zone counts as New York, as in dispatch.
CREATE OR REPLACE FUNCTION is_nudge_quiet_time(p_tz TEXT, p_at TIMESTAMPTZ DEFAULT NOW())
RETURNS BOOLEAN
LANGUAGE sql STABLE AS $$
    SELECT EXTRACT(HOUR FROM p_at AT TIME ZONE
        CASE WHEN is_valid_timezone(p_tz) THEN p_tz ELSE 'America/New_York' END) NOT BETWEEN 9 AND 20;
$$;

-- Formatting and a leading NANP 1 do not matter, as in phones_match (00051).
CREATE OR REPLACE FUNCTION reminder_phone_hash(p_phone TEXT)
RETURNS TEXT
LANGUAGE sql IMMUTABLE AS $$
    SELECT encode(sha256(convert_to(regexp_replace(d, '^1(\d{10})$', '\1'), 'UTF8')), 'hex')
    FROM (SELECT regexp_replace(p_phone, '\D', '', 'g') AS d) x WHERE d <> '';
$$;

-- The only place that decides whether a number replied STOP. We see that when
-- Twilio refuses with 21610: after a reminder, or in the log of an alert text.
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
    );
$$;

-- NULL when the invite still waits for a receiver who could join with it now and
-- it is a decent hour for whoever this stage goes to. Otherwise why not.
CREATE OR REPLACE FUNCTION invite_nudge_blocked(p_invite_id UUID, p_stage INT)
RETURNS TEXT
LANGUAGE plpgsql STABLE SECURITY DEFINER
SET search_path = public, pg_temp AS $$
DECLARE
    v_invite invite_tokens;
    v_family families;
    v_tz TEXT;
BEGIN
    SELECT * INTO v_invite FROM invite_tokens WHERE id = p_invite_id;
    SELECT * INTO v_family FROM families WHERE id = v_invite.family_id;
    -- Viewer invites are not reminded about, and a solo family takes no receiver.
    IF v_family.id IS NULL
       OR v_invite.role <> 'receiver'
       OR v_invite.used_by IS NOT NULL
       -- Expired, cancelled or replaced. The apps and the server close an invite
       -- by writing their own clock here, which can be ahead of ours. One that is
       -- still open has at least 3 days left while it can be reminded about.
       OR v_invite.expires_at <= NOW() + INTERVAL '1 day'
       OR v_family.mode = 'solo'
       OR NOT subscription_allows_checkins(v_family.subscription_status, v_family.subscription_expires_at)
       -- redeem_invite would answer limit_reached.
       OR (SELECT COUNT(*) FROM family_members fm
           WHERE fm.family_id = v_family.id AND fm.role = 'receiver' AND fm.status = 'active')
          >= COALESCE(v_family.max_receivers, 0)
       -- Joined with another invite.
       OR EXISTS (
           SELECT 1 FROM family_members fm
           JOIN users u ON u.id = fm.user_id
           JOIN auth.users au ON au.id = fm.user_id
           WHERE fm.family_id = v_family.id AND fm.status = 'active'
             AND (phones_match(u.phone, v_invite.phone) OR phones_match(au.phone, v_invite.phone)))
    THEN
        RETURN 'not_waiting';
    END IF;

    SELECT timezone INTO v_tz FROM users WHERE id = v_family.owner_id;
    IF p_stage = 48 THEN
        -- Known only if they already have an account with this number.
        v_tz := COALESCE((
            SELECT u.timezone FROM users u JOIN auth.users au ON au.id = u.id
            WHERE phones_match(au.phone, v_invite.phone) AND is_valid_timezone(u.timezone)
            LIMIT 1), v_tz);
    END IF;
    RETURN CASE WHEN is_nudge_quiet_time(v_tz) THEN 'quiet_hours' END;
END;
$$;

-- -----------------------------------------------------------------------------
-- 3. The hourly job
-- -----------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION enqueue_invite_nudges()
RETURNS void
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = public, pg_temp AS $$
DECLARE
    rec RECORD;
    v_body JSONB;
    v_outbox BIGINT;
BEGIN
    -- The server never took it (an old build, or an outage longer than the
    -- outbox retries), so the stage is still owed.
    DELETE FROM invite_nudges n USING dispatch_outbox o
    WHERE o.id = n.outbox_id AND o.status IN ('failed', 'rejected') AND n.push_sent_at IS NULL;

    FOR rec IN
        SELECT i.id AS invite_id, s.stage
        FROM invite_tokens i
        JOIN (VALUES (24), (48), (72)) s(stage)
          ON i.created_at <= NOW() - make_interval(hours => s.stage)
         AND i.created_at > NOW() - make_interval(hours => s.stage + 24)
        WHERE i.role = 'receiver' AND i.used_by IS NULL AND i.expires_at > NOW()
          AND NOT EXISTS (
              SELECT 1 FROM invite_nudges n WHERE n.invite_id = i.id AND n.stage = s.stage)
    LOOP
        BEGIN
            CONTINUE WHEN invite_nudge_blocked(rec.invite_id, rec.stage) IS NOT NULL;

            INSERT INTO invite_nudges (invite_id, stage) VALUES (rec.invite_id, rec.stage)
            ON CONFLICT DO NOTHING;
            CONTINUE WHEN NOT FOUND;

            v_body := jsonb_build_object('invite_id', rec.invite_id, 'stage', rec.stage);
            INSERT INTO dispatch_outbox (invite_id, path, body, net_request_id)
            VALUES (rec.invite_id, '/invite-nudge', v_body, post_dispatch('/invite-nudge', v_body))
            RETURNING id INTO v_outbox;
            UPDATE invite_nudges SET outbox_id = v_outbox
            WHERE invite_id = rec.invite_id AND stage = rec.stage;
        EXCEPTION WHEN OTHERS THEN
            RAISE WARNING 'enqueue_invite_nudges: skipped invite % (%): %', rec.invite_id, SQLSTATE, SQLERRM;
        END;
    END LOOP;
END;
$$;

-- -----------------------------------------------------------------------------
-- 4. What the server calls. It answers {"send": false, "reason": ...} or what
--    to send. The link and code are in the answer and stored nowhere new.
-- -----------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION start_invite_nudge(p_invite_id UUID, p_stage INT)
RETURNS JSONB
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = public, pg_temp AS $$
DECLARE
    v_invite invite_tokens;
    v_family families;
    v_nudge invite_nudges;
    v_reason TEXT;
    v_text UUID;
BEGIN
    -- The lock makes this wait for someone joining right now.
    SELECT * INTO v_invite FROM invite_tokens WHERE id = p_invite_id FOR UPDATE;
    v_reason := invite_nudge_blocked(p_invite_id, p_stage);
    IF v_reason = 'quiet_hours' THEN
        -- A retry that ran past 9pm. The hourly job picks it up in the morning.
        DELETE FROM invite_nudges
        WHERE invite_id = p_invite_id AND stage = p_stage AND push_sent_at IS NULL;
    END IF;
    SELECT * INTO v_nudge FROM invite_nudges WHERE invite_id = p_invite_id AND stage = p_stage;
    IF v_reason IS NULL AND v_nudge.invite_id IS NULL THEN
        v_reason := 'not_scheduled';
    END IF;
    SELECT * INTO v_family FROM families WHERE id = v_invite.family_id;

    IF v_reason IS NULL AND p_stage = 48 THEN
        IF phone_opted_out_of_texts(v_invite.phone) THEN
            v_reason := 'opted_out';
        ELSIF (SELECT COUNT(*) FROM invite_reminder_texts t
               WHERE t.family_id = v_family.id AND t.created_at > NOW() - INTERVAL '7 days')
              >= v_family.max_receivers THEN
            -- Invites are not capped, but strangers must not be texted in bulk.
            v_reason := 'family_limit';
        ELSE
            -- Taken before sending and never given back: a lost answer costs the
            -- reminder rather than sending it twice.
            INSERT INTO invite_reminder_texts (phone_hash, family_id)
            SELECT h, v_family.id FROM reminder_phone_hash(v_invite.phone) h WHERE h IS NOT NULL
            ON CONFLICT DO NOTHING
            RETURNING id INTO v_text;
            IF v_text IS NULL THEN
                v_reason := 'already_texted';
            END IF;
        END IF;
    END IF;
    IF v_reason IS NOT NULL THEN
        RETURN jsonb_build_object('send', FALSE, 'reason', v_reason);
    END IF;

    IF p_stage <> 48 THEN
        -- The same link and code keep working, so the text the receiver already
        -- has is still good.
        UPDATE invite_tokens SET expires_at = GREATEST(expires_at, NOW() + INTERVAL '7 days')
        WHERE id = p_invite_id;
    END IF;
    RETURN jsonb_build_object(
        'send', TRUE,
        'owner_id', v_family.owner_id,
        'owner_name', (SELECT display_name FROM users WHERE id = v_family.owner_id),
        'receiver_name', v_invite.name,
        'phone', CASE WHEN p_stage = 48 THEN v_invite.phone END,
        'token', v_invite.token,
        'pairing_code', v_invite.pairing_code,
        'push_sent', v_nudge.push_sent_at IS NOT NULL,
        'text_id', v_text
    );
END;
$$;

REVOKE EXECUTE ON FUNCTION is_nudge_quiet_time(TEXT, TIMESTAMPTZ) FROM PUBLIC, anon, authenticated;
REVOKE EXECUTE ON FUNCTION reminder_phone_hash(TEXT) FROM PUBLIC, anon, authenticated;
REVOKE EXECUTE ON FUNCTION phone_opted_out_of_texts(TEXT) FROM PUBLIC, anon, authenticated;
REVOKE EXECUTE ON FUNCTION invite_nudge_blocked(UUID, INT) FROM PUBLIC, anon, authenticated;
REVOKE EXECUTE ON FUNCTION enqueue_invite_nudges() FROM PUBLIC, anon, authenticated;
REVOKE EXECUTE ON FUNCTION start_invite_nudge(UUID, INT) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION start_invite_nudge(UUID, INT) TO service_role;

-- -----------------------------------------------------------------------------
-- 5. The outbox, for rows that are about an invite
-- -----------------------------------------------------------------------------
-- 00056's body, except that only check-ins are cancelled with their request.
CREATE OR REPLACE FUNCTION sweep_dispatch_outbox()
RETURNS void
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = public, pg_temp AS $$
DECLARE
    c_max_attempts CONSTANT INT := 8;
    c_no_response_after CONSTANT INTERVAL := INTERVAL '2 minutes';
    c_max_backoff_minutes CONSTANT INT := 15;
    -- The sweep ticks once a minute; without this, a tick landing a few
    -- milliseconds early would push each resend back by a whole minute.
    c_tick_jitter CONSTANT INTERVAL := INTERVAL '5 seconds';
    c_keep CONSTANT INTERVAL := INTERVAL '7 days';
    rec RECORD;
    v_due TIMESTAMPTZ;
    v_error TEXT;
    v_request RECORD;
BEGIN
    FOR rec IN
        WITH responses AS MATERIALIZED (
            SELECT DISTINCT ON (r.id) r.id, r.status_code, r.timed_out, r.error_msg, r.created
            FROM net._http_response r
            ORDER BY r.id, r.created DESC
        )
        SELECT o.id, o.status, o.path, o.body, o.attempts, o.checkin_request_id,
               o.last_sent_at, o.next_attempt_at,
               r.id IS NOT NULL AS answered, r.status_code, r.timed_out, r.error_msg
        FROM dispatch_outbox o
        -- pg_net ids can restart after a crash, so an older response with the
        -- same id is not ours. The minute of slack is because "created" is when
        -- the worker's batch began, not when the answer arrived.
        LEFT JOIN responses r
               ON r.id = o.net_request_id
              AND r.created >= o.last_sent_at - INTERVAL '1 minute'
        WHERE o.status IN ('sent', 'retry')
        ORDER BY o.id
        -- Two overlapping sweeps must not both resend a row.
        FOR UPDATE OF o SKIP LOCKED
    LOOP
        BEGIN
            v_due := rec.next_attempt_at;

            IF rec.status = 'sent' THEN
                IF rec.status_code BETWEEN 200 AND 299 THEN
                    UPDATE dispatch_outbox
                    SET status = 'delivered', last_status_code = rec.status_code,
                        last_error = NULL, completed_at = NOW()
                    WHERE id = rec.id;
                    CONTINUE;
                END IF;

                IF rec.status_code BETWEEN 400 AND 499 AND rec.status_code NOT IN (408, 429) THEN
                    UPDATE dispatch_outbox
                    SET status = 'rejected', last_status_code = rec.status_code,
                        last_error = 'HTTP ' || rec.status_code, completed_at = NOW()
                    WHERE id = rec.id;
                    CONTINUE;
                END IF;

                CONTINUE WHEN NOT rec.answered AND rec.last_sent_at > NOW() - c_no_response_after;

                v_error := CASE
                    WHEN NOT rec.answered THEN 'no response'
                    WHEN rec.timed_out THEN 'timed out'
                    WHEN rec.status_code IS NOT NULL THEN 'HTTP ' || rec.status_code
                    ELSE COALESCE(rec.error_msg, 'request failed')
                END;

                IF rec.attempts >= c_max_attempts THEN
                    UPDATE dispatch_outbox
                    SET status = 'failed', last_status_code = rec.status_code,
                        last_error = v_error, completed_at = NOW()
                    WHERE id = rec.id;
                    RAISE WARNING 'dispatch_outbox: gave up on row % (%) after % attempts: %',
                        rec.id, rec.path, rec.attempts, v_error;
                    CONTINUE;
                END IF;

                v_due := rec.last_sent_at - c_tick_jitter + make_interval(
                    mins => LEAST(c_max_backoff_minutes, (2 ^ (rec.attempts - 1))::int));
                UPDATE dispatch_outbox
                SET status = 'retry', next_attempt_at = v_due,
                    last_status_code = rec.status_code, last_error = v_error
                WHERE id = rec.id;
            END IF;

            -- Read now rather than in the loop query: the receiver may have
            -- answered while earlier rows were being handled.
            -- A nudge has no request, so both are NULL: the server checks the
            -- invite itself before it sends anything.
            SELECT cr.status, cr.snoozed_until INTO v_request
            FROM checkin_requests cr
            WHERE cr.id = rec.checkin_request_id;

            IF rec.checkin_request_id IS NOT NULL AND v_request.status IS DISTINCT FROM 'pending' THEN
                UPDATE dispatch_outbox
                SET status = 'cancelled', completed_at = NOW()
                WHERE id = rec.id;
                CONTINUE;
            END IF;

            -- A snooze defers the resend, as it defers escalation_tick.
            CONTINUE WHEN v_due > NOW() OR v_request.snoozed_until > NOW();

            UPDATE dispatch_outbox
            SET status = 'sent', attempts = rec.attempts + 1,
                net_request_id = post_dispatch(rec.path, rec.body),
                last_sent_at = NOW(), next_attempt_at = NULL
            WHERE id = rec.id;
        EXCEPTION WHEN OTHERS THEN
            -- The row keeps its previous state and is picked up next minute.
            RAISE WARNING 'sweep_dispatch_outbox: skipped row % (%): %',
                rec.id, SQLSTATE, SQLERRM;
        END;
    END LOOP;

    DELETE FROM dispatch_outbox WHERE created_at < NOW() - c_keep;
END;
$$;

-- 00060's body, counting check-ins only.
CREATE OR REPLACE FUNCTION dispatch_health()
RETURNS TABLE (tick_age_seconds DOUBLE PRECISION, delivered BIGINT, undelivered BIGINT)
LANGUAGE sql STABLE SECURITY DEFINER
SET search_path = public, pg_temp AS $$
    SELECT
        -- The newest tick of whichever job is further behind, so one running job
        -- cannot hide the other. NULL until both have run.
        (SELECT CASE WHEN COUNT(t.latest) = 2 THEN EXTRACT(EPOCH FROM NOW() - MIN(t.latest))::float8 END
         FROM (SELECT (SELECT MAX(h.tick_at) FROM dispatch_heartbeats h WHERE h.job = j.job) AS latest
               FROM (VALUES ('dispatch'), ('escalation')) j(job)) t),
        o.delivered,
        o.undelivered + m.missed
    FROM (
        SELECT
            COUNT(*) FILTER (WHERE d.status = 'delivered') AS delivered,
            COUNT(*) FILTER (WHERE
                d.status = 'failed'
                -- The server records a prompt it could not send because the
                -- receiver has no device. It did its part, so that is not a
                -- failure of dispatch, and one such family must not keep the
                -- alarm on. A rejection it never recorded is one.
                OR (d.status = 'rejected' AND NOT EXISTS (
                        SELECT 1 FROM notification_log nl
                        WHERE nl.checkin_request_id = d.checkin_request_id
                          AND nl.type = 'checkin_reminder'
                          AND d.path = '/send-checkin-notification'))
                -- Still trying after 5 minutes: the outbox takes an hour to give
                -- up, too long to wait. A snoozed request is waiting on purpose.
                OR (d.status IN ('sent', 'retry')
                    AND d.created_at <= NOW() - INTERVAL '5 minutes'
                    AND NOT EXISTS (
                        SELECT 1 FROM checkin_requests cr
                        WHERE cr.id = d.checkin_request_id AND cr.snoozed_until > NOW()))
            ) AS undelivered
        FROM dispatch_outbox d
        WHERE d.created_at > NOW() - INTERVAL '1 hour'
          -- Setup nudges are not check-ins: they must neither raise this alarm
          -- nor dilute a real failure.
          AND d.checkin_request_id IS NOT NULL
    ) o, (
        -- Work that never reached the outbox. Skipped twice running, because a
        -- single skip is caught up by the next run. A window is counted by ten
        -- runs in a row, so this takes the largest count, not the sum: a floor.
        SELECT COALESCE(MAX(LEAST(s.skipped, s.skipped_before)), 0) AS missed
        FROM (SELECT h.due - h.enqueued AS skipped,
                     LAG(h.due - h.enqueued) OVER (PARTITION BY h.job ORDER BY h.tick_at, h.id) AS skipped_before
              FROM dispatch_heartbeats h
              WHERE h.tick_at > NOW() - INTERVAL '1 hour') s
        -- LEAST ignores NULLs, and "not counted" is not a skip.
        WHERE s.skipped IS NOT NULL AND s.skipped_before IS NOT NULL
    ) m;
$$;

-- Seven past, so 9am sharp is never a rounding question.
SELECT cron.schedule(
    'enqueue-invite-nudges',
    '7 * * * *',
    $$SELECT enqueue_invite_nudges()$$
);

-- PostgREST finds a new function only after reloading its schema.
NOTIFY pgrst, 'reload schema';

COMMIT;
