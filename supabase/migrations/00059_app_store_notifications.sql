-- Daily OK: Keep paying families' check-ins running from App Store notifications.
-- Migration: 00059_app_store_notifications (story TOP-009)
--
-- WHY
-- A renewal reached this server only when the iOS app sent it. An owner who
-- renewed but did not open the app slid into grace_period and then expired, which
-- switched their receivers off, and paying again never switched them back on.
-- A 'cancelled' family lost its check-ins at once, though it had paid to the end
-- of the period.
--
-- WHAT CHANGES
--   * app_store_notifications and apply_app_store_notification(): called by the
--     /app-store-notifications edge function once it has verified Apple's signature.
--   * receiver_settings.deactivated_reason: 'subscription_expired' when the nightly
--     job turned the receiver off. NULL in every other case. A family going back to
--     'active', by any route, turns on exactly the marked receivers.
--   * app_store_transactions.grace_until: end of Apple's billing grace period, which
--     can outlast our 7 days. The nightly job waits for it.
--   * enforce_subscription_grace_period(): marks the receivers it turns off, moves
--     'cancelled' families into the normal grace path, and first checks the recorded
--     purchases for a later paid period.
--   * subscription_allows_checkins(): used by dispatch_scheduled_checkins(), whose
--     body is otherwise 00056's.
--
-- BACKWARD-COMPATIBLE (CLAUDE.md, section A): one new table, two nullable columns,
-- new functions and triggers, and two bodies replaced with identical signatures.
-- Edge functions deployed before it do not call it; those deployed ahead of it
-- answer Apple with a 503, and Apple sends the notification again. Safe to replay.

BEGIN;

-- -----------------------------------------------------------------------------
-- 1. Receivers turned off because the subscription ended
-- -----------------------------------------------------------------------------
DO $$
BEGIN
    IF NOT EXISTS (
        SELECT 1 FROM information_schema.columns
        WHERE table_schema = 'public' AND table_name = 'receiver_settings'
          AND column_name = 'deactivated_reason'
    ) THEN
        ALTER TABLE receiver_settings ADD COLUMN deactivated_reason TEXT;

        -- Receivers the job turned off before it recorded why. No app has ever
        -- offered an off switch, so in an expired family it was the job. Only on
        -- the first run: a replay must not mark one turned off since.
        UPDATE receiver_settings rs
        SET deactivated_reason = 'subscription_expired'
        FROM family_members fm
        JOIN families f ON f.id = fm.family_id
        WHERE rs.family_member_id = fm.id
          AND rs.is_active = FALSE
          AND f.subscription_status = 'expired';
    END IF;
END $$;

-- A receiver who is on has no reason to be off. Clearing it here means one turned
-- on by any route (an invite, support) and later off by hand stays off.
CREATE OR REPLACE FUNCTION clear_deactivated_reason()
RETURNS TRIGGER
LANGUAGE plpgsql AS $$
BEGIN
    NEW.deactivated_reason := NULL;
    RETURN NEW;
END;
$$;

DROP TRIGGER IF EXISTS receiver_settings_clear_deactivated_reason ON receiver_settings;
CREATE TRIGGER receiver_settings_clear_deactivated_reason
    BEFORE INSERT OR UPDATE ON receiver_settings
    FOR EACH ROW
    WHEN (NEW.is_active AND NEW.deactivated_reason IS NOT NULL)
    EXECUTE FUNCTION clear_deactivated_reason();

-- On families rather than in the notification handler, so that paying again
-- through the app, or on Google Play, brings the receivers back too.
CREATE OR REPLACE FUNCTION reactivate_expired_receivers()
RETURNS TRIGGER
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = public, pg_temp AS $$
BEGIN
    UPDATE receiver_settings rs
    SET is_active = TRUE
    FROM family_members fm
    WHERE rs.family_member_id = fm.id
      AND fm.family_id = NEW.id
      AND rs.is_active = FALSE
      AND rs.deactivated_reason = 'subscription_expired';
    RETURN NULL;
END;
$$;

DROP TRIGGER IF EXISTS families_reactivate_expired_receivers ON families;
CREATE TRIGGER families_reactivate_expired_receivers
    AFTER UPDATE OF subscription_status ON families
    FOR EACH ROW
    WHEN (NEW.subscription_status = 'active' AND OLD.subscription_status <> 'active')
    EXECUTE FUNCTION reactivate_expired_receivers();

-- -----------------------------------------------------------------------------
-- 2. The nightly job
-- -----------------------------------------------------------------------------
ALTER TABLE app_store_transactions ADD COLUMN IF NOT EXISTS grace_until TIMESTAMPTZ;

CREATE OR REPLACE FUNCTION enforce_subscription_grace_period()
RETURNS void AS $$
BEGIN
    -- The family row can hold an older period than the one Apple told us about: an
    -- app that has not seen the renewal yet sends the current period, and writes it
    -- over the new one. Before treating a family as lapsed, take the latest period
    -- recorded for its owner. Refunded ones are in the past, so they do not count.
    UPDATE families f
    SET subscription_expires_at = paid.ends_at,
        subscription_status = CASE f.subscription_status
            WHEN 'cancelled' THEN 'cancelled'::subscription_status ELSE 'active' END
    FROM (
        SELECT user_id, MAX(ends_at) AS ends_at
        FROM app_store_transactions
        WHERE product_id NOT LIKE '%.addon.%'
        GROUP BY user_id
    ) paid
    WHERE paid.user_id = f.owner_id
      AND paid.ends_at > NOW()
      AND f.subscription_expires_at < NOW();

    -- 7 days past the end of the paid period. 'cancelled' is here as well as below
    -- so that one cancelled long ago does not get a grace period now.
    UPDATE families f
    SET subscription_status = 'expired'
    WHERE f.subscription_status IN ('grace_period', 'cancelled')
      AND f.subscription_expires_at IS NOT NULL
      AND f.subscription_expires_at + INTERVAL '7 days' < NOW()
      AND NOT EXISTS (
          SELECT 1 FROM app_store_transactions t
          WHERE t.user_id = f.owner_id AND t.grace_until > NOW()
      );

    -- Only receivers that are on: one already off was turned off by someone else,
    -- and must not be marked.
    UPDATE receiver_settings rs
    SET is_active = FALSE,
        deactivated_reason = 'subscription_expired'
    FROM family_members fm
    JOIN families f ON f.id = fm.family_id
    WHERE rs.family_member_id = fm.id
      AND rs.is_active
      AND f.subscription_status = 'expired';

    -- Paid period over: start the grace period.
    UPDATE families
    SET subscription_status = 'grace_period'
    WHERE subscription_status IN ('active', 'cancelled')
      AND subscription_tier != 'free'
      AND subscription_expires_at IS NOT NULL
      AND subscription_expires_at < NOW();
END;
$$ LANGUAGE plpgsql SECURITY DEFINER;

-- -----------------------------------------------------------------------------
-- 3. Notifications
-- -----------------------------------------------------------------------------
CREATE TABLE IF NOT EXISTS app_store_notifications (
    notification_uuid UUID PRIMARY KEY,
    notification_type TEXT NOT NULL,
    subtype TEXT,
    environment TEXT,
    signed_at TIMESTAMPTZ NOT NULL,
    original_transaction_id TEXT,
    transaction_id TEXT,
    product_id TEXT,
    -- CASCADE: erasing an account removes its rows here too.
    user_id UUID REFERENCES users(id) ON DELETE CASCADE,
    -- What apply_app_store_notification() returned.
    outcome TEXT NOT NULL DEFAULT 'stored',
    received_at TIMESTAMPTZ NOT NULL DEFAULT NOW()
);

CREATE INDEX IF NOT EXISTS idx_app_store_notifications_user ON app_store_notifications(user_id);

-- RLS on with no policy, and no client grants: server-side only.
ALTER TABLE app_store_notifications ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON TABLE app_store_notifications FROM PUBLIC, anon, authenticated;
GRANT SELECT, INSERT, UPDATE ON TABLE app_store_notifications TO service_role;

-- Stores a verified notification and applies it, in one transaction: if any of it
-- fails nothing is stored, and Apple's next delivery starts afresh.
--
-- p_expires_at is the expiry of the period bought. p_ends_at is when access ends:
-- the same, or the refund date. p_tier and the seat limits describe the plan
-- p_product_id buys, NULL when it is not a plan.
--
-- Returns:
--   duplicate:       already stored. Nothing is changed.
--   stored:          a type this function does not act on.
--   no_account:      no user is known for the purchase.
--   no_family:       that user owns no family.
--   unknown_product: neither a plan nor an add-on.
--   not_current:     the family's paid period comes from another or a later
--                    purchase. The transaction is not recorded either, so if the app
--                    sends it, subscription-webhook still decides for itself.
--   superseded:      a newer transaction of this purchase was already applied.
--   applied
CREATE OR REPLACE FUNCTION apply_app_store_notification(
    p_notification_uuid UUID,
    p_type TEXT,
    p_signed_at TIMESTAMPTZ,
    p_subtype TEXT DEFAULT NULL,
    p_environment TEXT DEFAULT NULL,
    p_account_token UUID DEFAULT NULL,
    p_original_transaction_id TEXT DEFAULT NULL,
    p_transaction_id TEXT DEFAULT NULL,
    p_product_id TEXT DEFAULT NULL,
    p_purchased_at TIMESTAMPTZ DEFAULT NULL,
    p_transaction_signed_at TIMESTAMPTZ DEFAULT NULL,
    p_expires_at TIMESTAMPTZ DEFAULT NULL,
    p_ends_at TIMESTAMPTZ DEFAULT NULL,
    p_grace_until TIMESTAMPTZ DEFAULT NULL,
    p_tier TEXT DEFAULT NULL,
    p_max_receivers INT DEFAULT NULL,
    p_max_viewers INT DEFAULT NULL
)
RETURNS TEXT
LANGUAGE plpgsql
SET search_path = public, pg_temp AS $$
DECLARE
    v_outcome TEXT;
    v_user_id UUID;
    v_family families;
    v_prior app_store_transactions;
    v_refunded BOOLEAN := p_type IN ('REFUND', 'REVOKE');
    v_ends_at TIMESTAMPTZ := p_ends_at;
    v_is_addon BOOLEAN := COALESCE(p_product_id LIKE '%.addon.%', FALSE);
    v_same_purchase BOOLEAN;
    v_record JSONB;
    v_tier subscription_tier := p_tier::subscription_tier;
    v_max_receivers INT := p_max_receivers;
    v_max_viewers INT := p_max_viewers;
BEGIN
    INSERT INTO app_store_notifications (
        notification_uuid, notification_type, subtype, environment, signed_at,
        original_transaction_id, transaction_id, product_id
    ) VALUES (
        p_notification_uuid, p_type, p_subtype, p_environment, p_signed_at,
        p_original_transaction_id, p_transaction_id, p_product_id
    )
    ON CONFLICT (notification_uuid) DO NOTHING;
    IF NOT FOUND THEN
        RETURN 'duplicate';
    END IF;

    -- A block so that every outcome is written in one place, at the end.
    <<apply>>
    BEGIN
        v_outcome := 'stored';
        EXIT apply WHEN p_original_transaction_id IS NULL OR p_type NOT IN (
            'SUBSCRIBED', 'DID_RENEW', 'DID_CHANGE_RENEWAL_PREF', 'DID_FAIL_TO_RENEW',
            'GRACE_PERIOD_EXPIRED', 'EXPIRED', 'REFUND', 'REVOKE',
            -- These also move the end of the paid period, and need nothing extra.
            'OFFER_REDEEMED', 'RENEWAL_EXTENDED', 'REFUND_REVERSED'
        );

        -- The account that already holds the purchase, else the one it was bought for.
        v_outcome := 'no_account';
        SELECT user_id INTO v_user_id FROM app_store_transactions
        WHERE original_transaction_id = p_original_transaction_id;
        IF v_user_id IS NULL THEN
            SELECT id INTO v_user_id FROM users WHERE id = p_account_token;
        END IF;
        EXIT apply WHEN v_user_id IS NULL;

        -- Locked, so two notifications for one family are applied one at a time.
        v_outcome := 'no_family';
        SELECT * INTO v_family FROM families
        WHERE owner_id = v_user_id ORDER BY created_at LIMIT 1 FOR UPDATE;
        EXIT apply WHEN v_family.id IS NULL;

        v_outcome := 'unknown_product';
        EXIT apply WHEN v_tier IS NULL AND NOT v_is_addon;

        IF v_refunded THEN
            v_ends_at := LEAST(p_ends_at, p_signed_at);
        END IF;
        SELECT * INTO v_prior FROM app_store_transactions
        WHERE original_transaction_id = p_original_transaction_id;

        IF NOT v_is_addon THEN
            -- Whether the family's paid period came from this very purchase. Then
            -- its newest transaction decides, even if that ends sooner (a refund, a
            -- yearly plan changed to a monthly one). Otherwise only a period reaching
            -- at least as far may replace it. In whole seconds, because the iOS app
            -- sends its own expiry without the fraction.
            -- A paid plan with no expiry was bought on Google Play or set by us:
            -- Apple has no say in it until the app sends a purchase.
            v_same_purchase := COALESCE(
                date_trunc('second', v_prior.ends_at)
                    = date_trunc('second', v_family.subscription_expires_at), FALSE);
            v_outcome := 'not_current';
            EXIT apply WHEN p_expires_at IS NULL OR v_ends_at IS NULL OR (NOT v_same_purchase AND (
                (v_family.subscription_expires_at IS NULL
                    AND (v_family.subscription_tier <> 'free' OR v_ends_at <= NOW()))
                OR p_expires_at < date_trunc('second', v_family.subscription_expires_at)
            ));
        END IF;

        v_record := record_app_store_transaction(
            v_user_id, p_original_transaction_id, p_transaction_id, p_product_id, p_environment,
            p_purchased_at, p_transaction_signed_at, v_ends_at
        );
        v_outcome := v_record->>'outcome';
        EXIT apply WHEN v_outcome <> 'recorded';

        -- updated_at is how active_app_store_addons() knows when the app last sent
        -- its purchases. This did not come from the app, and counting it could make a
        -- paid add-on look dropped.
        UPDATE app_store_transactions
        SET updated_at = COALESCE(v_prior.updated_at, 'epoch'),
            grace_until = CASE WHEN v_refunded THEN NULL ELSE p_grace_until END
        WHERE original_transaction_id = p_original_transaction_id;
        v_outcome := 'applied';

        -- An add-on's seat is already there, or subscription-webhook adds it when the
        -- app sends the purchase. Nothing here may take it away.
        EXIT apply WHEN v_is_addon;

        IF v_ends_at <= NOW() THEN
            -- Over. Check-ins go on through the grace period, and the nightly job
            -- ends them. The plan stays as it was, as for any other lapse.
            UPDATE families
            SET subscription_expires_at = v_ends_at,
                subscription_status = CASE subscription_status
                    WHEN 'expired' THEN 'expired'::subscription_status ELSE 'grace_period' END
            WHERE id = v_family.id;
            EXIT apply;
        END IF;

        -- Paid through v_ends_at. A smaller plan waits while a larger one bought
        -- separately is still paid for.
        IF v_tier < v_family.subscription_tier AND NOT v_same_purchase
           AND v_family.subscription_expires_at > GREATEST(NOW(), p_purchased_at) THEN
            v_tier := v_family.subscription_tier;
        END IF;

        IF v_tier IN ('family', 'family_plus') THEN
            v_max_receivers := v_max_receivers + (
                SELECT COUNT(*) FROM jsonb_array_elements_text(v_record->'active_addons') a
                WHERE a LIKE '%.addon.receiver');
            v_max_viewers := v_max_viewers + (
                SELECT COUNT(*) FROM jsonb_array_elements_text(v_record->'active_addons') a
                WHERE a LIKE '%.addon.viewer');
        END IF;
        -- Lowering a limit deactivates the newest members for good (00005), so only
        -- a move to a smaller plan does it.
        IF v_tier >= v_family.subscription_tier THEN
            v_max_receivers := GREATEST(v_max_receivers, v_family.max_receivers);
            v_max_viewers := GREATEST(v_max_viewers, v_family.max_viewers);
        END IF;

        UPDATE families
        SET subscription_status = 'active',
            subscription_expires_at = v_ends_at,
            subscription_tier = v_tier,
            max_receivers = v_max_receivers,
            max_viewers = v_max_viewers
        WHERE id = v_family.id;
    END apply;

    UPDATE app_store_notifications
    SET outcome = v_outcome, user_id = v_user_id
    WHERE notification_uuid = p_notification_uuid;
    RETURN v_outcome;
END;
$$;

REVOKE EXECUTE ON FUNCTION apply_app_store_notification(
    UUID, TEXT, TIMESTAMPTZ, TEXT, TEXT, UUID, TEXT, TEXT, TEXT, TIMESTAMPTZ, TIMESTAMPTZ,
    TIMESTAMPTZ, TIMESTAMPTZ, TIMESTAMPTZ, TEXT, INT, INT
) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION apply_app_store_notification(
    UUID, TEXT, TIMESTAMPTZ, TEXT, TEXT, UUID, TEXT, TEXT, TEXT, TIMESTAMPTZ, TIMESTAMPTZ,
    TIMESTAMPTZ, TIMESTAMPTZ, TIMESTAMPTZ, TEXT, INT, INT
) TO service_role;

-- -----------------------------------------------------------------------------
-- 4. Dispatch
-- -----------------------------------------------------------------------------
-- 'cancelled' means the owner will not renew, not that the paid time is over. The
-- 7 days match enforce_subscription_grace_period(), which moves the family on
-- some hours after the period ends; without them check-ins would pause until then.
CREATE OR REPLACE FUNCTION subscription_allows_checkins(
    p_status subscription_status, p_expires_at TIMESTAMPTZ
)
RETURNS BOOLEAN
LANGUAGE sql STABLE AS $$
    SELECT p_status IN ('active', 'grace_period')
        OR (p_status = 'cancelled'
            AND COALESCE(p_expires_at + INTERVAL '7 days' >= NOW(), FALSE));
$$;

-- 00056's body, except that the subscription check is the function above.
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

COMMIT;
