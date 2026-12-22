-- TOP-009: Apple's notifications keep a paying family's check-ins running.
-- NOW() is fixed for the whole transaction, so all times are days from now and
-- "time passes" by moving a family's expiry back.

-- One owner with a receiver per given status. Returns the family.
CREATE FUNCTION pg_temp.family(
    p_status TEXT, p_expires NUMERIC, p_tier TEXT DEFAULT 'family', p_receivers INT DEFAULT 2, p_seats INT DEFAULT 3
) RETURNS UUID LANGUAGE plpgsql AS $$
DECLARE v_owner UUID := gen_random_uuid(); v_family UUID; v_user UUID; v_member UUID;
BEGIN
    INSERT INTO auth.users (id, email) VALUES (v_owner, v_owner || '@example.test');
    INSERT INTO families (name, owner_id, subscription_tier, subscription_status, subscription_expires_at, max_receivers, max_viewers)
    VALUES ('Test', v_owner, p_tier::subscription_tier, p_status::subscription_status, pg_temp.day(p_expires), p_seats, 5)
    RETURNING id INTO v_family;
    FOR i IN 1..p_receivers LOOP
        v_user := gen_random_uuid();
        INSERT INTO auth.users (id, email) VALUES (v_user, v_user || '@example.test');
        INSERT INTO family_members (family_id, user_id, role, status, joined_at)
        VALUES (v_family, v_user, 'receiver', 'active', NOW() + i * INTERVAL '1 second') RETURNING id INTO v_member;
        INSERT INTO receiver_settings (family_member_id, checkin_time, timezone)
        VALUES (v_member, date_trunc('minute', NOW() AT TIME ZONE 'UTC')::time, 'UTC')
        ON CONFLICT (family_member_id) DO UPDATE SET checkin_time = EXCLUDED.checkin_time, timezone = 'UTC';
    END LOOP;
    RETURN v_family;
END $$;
CREATE FUNCTION pg_temp.day(p NUMERIC) RETURNS TIMESTAMPTZ LANGUAGE sql AS $$ SELECT NOW() + p * INTERVAL '1 day' $$;

-- One notification, as the edge function sends it.
CREATE FUNCTION pg_temp.notify(
    p_family UUID, p_type TEXT, p_bought NUMERIC, p_expires NUMERIC, p_original TEXT DEFAULT NULL,
    p_product TEXT DEFAULT 'family.monthly', p_refunded NUMERIC DEFAULT NULL, p_signed NUMERIC DEFAULT NULL,
    p_grace NUMERIC DEFAULT NULL, p_uuid UUID DEFAULT gen_random_uuid()
) RETURNS TEXT LANGUAGE sql AS $$
    SELECT apply_app_store_notification(
        p_uuid, p_type, pg_temp.day(COALESCE(p_signed, p_bought)), NULL, 'Production',
        (SELECT owner_id FROM families WHERE id = p_family),
        COALESCE(p_original, p_family::text), 'tx' || p_bought, 'net.wellvo.' || p_product,
        pg_temp.day(p_bought), pg_temp.day(COALESCE(p_signed, p_bought)),
        pg_temp.day(p_expires), pg_temp.day(COALESCE(p_refunded, p_expires)), pg_temp.day(p_grace),
        plan.tier, plan.receivers, plan.viewers)
    FROM (SELECT 1) one LEFT JOIN (VALUES
        ('caregiver', 'caregiver', 1, 3), ('family', 'family', 3, 5), ('familyplus', 'family_plus', 6, 10)
    ) plan(prefix, tier, receivers, viewers) ON split_part(p_product, '.', 1) = plan.prefix $$;

CREATE FUNCTION pg_temp.eq(p_label TEXT, p_got TEXT, p_want TEXT) RETURNS VOID LANGUAGE plpgsql AS $$
BEGIN
    IF p_got IS DISTINCT FROM p_want THEN RAISE EXCEPTION '%: expected %, got %', p_label, p_want, p_got; END IF;
END $$;
-- "status tier seats expiry-in-days"
CREATE FUNCTION pg_temp.state(p_family UUID) RETURNS TEXT LANGUAGE sql AS $$
    SELECT concat_ws(' ', subscription_status, subscription_tier, max_receivers,
        COALESCE(round(extract(epoch FROM subscription_expires_at - NOW()) / 86400)::text, 'never'))
    FROM families WHERE id = p_family $$;
-- Receivers in joining order, "on" or "off:reason".
CREATE FUNCTION pg_temp.receivers(p_family UUID) RETURNS TEXT LANGUAGE sql AS $$
    SELECT string_agg(CASE WHEN is_active THEN 'on' ELSE 'off' END || COALESCE(':' || deactivated_reason, ''), ' ' ORDER BY joined_at)
    FROM receiver_settings rs JOIN family_members fm ON fm.id = rs.family_member_id WHERE family_id = p_family $$;
CREATE FUNCTION pg_temp.off_by_hand(p_family UUID) RETURNS VOID LANGUAGE sql AS $$
    UPDATE receiver_settings SET is_active = FALSE WHERE family_member_id = (
        SELECT id FROM family_members WHERE family_id = p_family AND role = 'receiver' ORDER BY joined_at LIMIT 1) $$;
CREATE FUNCTION pg_temp.active_members(p_family UUID) RETURNS TEXT LANGUAGE sql AS $$
    SELECT COUNT(*)::text FROM family_members WHERE family_id = p_family AND role = 'receiver' AND status = 'active' $$;
-- How many receivers dispatch prompts for this family now.
CREATE FUNCTION pg_temp.dispatched(p_family UUID) RETURNS TEXT LANGUAGE plpgsql AS $$
BEGIN
    DELETE FROM checkin_requests;
    PERFORM dispatch_scheduled_checkins();
    RETURN (SELECT COUNT(*) FROM checkin_requests WHERE family_id = p_family);
END $$;
SET LOCAL TIME ZONE 'UTC';

-- The story: the owner never opens the app. Subscribe, renew, lapse, renew.
DO $$
DECLARE f UUID := pg_temp.family('active', NULL, 'free', 2, 2);
BEGIN
    PERFORM pg_temp.eq('subscribe', pg_temp.notify(f, 'SUBSCRIBED', -31, 1), 'applied');
    PERFORM pg_temp.eq('subscribed', pg_temp.state(f), 'active family 3 1');
    PERFORM pg_temp.eq('renew', pg_temp.notify(f, 'DID_RENEW', 1, 31), 'applied');
    PERFORM pg_temp.eq('renewed', pg_temp.state(f), 'active family 3 31');
    PERFORM pg_temp.off_by_hand(f);

    -- 40 days later nothing has renewed.
    UPDATE families SET subscription_expires_at = pg_temp.day(-8) WHERE id = f;
    UPDATE app_store_transactions SET purchased_at = pg_temp.day(-38), signed_at = pg_temp.day(-38), ends_at = pg_temp.day(-8);
    PERFORM pg_temp.eq('expired', pg_temp.notify(f, 'EXPIRED', -38, -8, p_signed => -8), 'applied');
    PERFORM pg_temp.eq('grace', pg_temp.state(f), 'grace_period family 3 -8');
    PERFORM pg_temp.eq('still prompted in grace', pg_temp.dispatched(f), '1');
    PERFORM enforce_subscription_grace_period();
    PERFORM enforce_subscription_grace_period();
    PERFORM pg_temp.eq('job', pg_temp.state(f), 'expired family 3 -8');
    PERFORM pg_temp.eq('only the running receiver is marked', pg_temp.receivers(f), 'off off:subscription_expired');
    PERFORM pg_temp.eq('no prompts', pg_temp.dispatched(f), '0');

    PERFORM pg_temp.eq('resubscribe', pg_temp.notify(f, 'SUBSCRIBED', 0, 30), 'applied');
    PERFORM pg_temp.eq('back', pg_temp.state(f), 'active family 3 30');
    PERFORM pg_temp.eq('only the marked receiver is back', pg_temp.receivers(f), 'off on');
    PERFORM pg_temp.eq('prompts again', pg_temp.dispatched(f), '1');
END $$;

-- Paying again through the app writes only the families row.
DO $$
DECLARE f UUID := pg_temp.family('expired', -20);
BEGIN
    PERFORM pg_temp.off_by_hand(f);
    PERFORM enforce_subscription_grace_period();
    UPDATE families SET subscription_status = 'active', subscription_expires_at = pg_temp.day(30) WHERE id = f;
    PERFORM pg_temp.eq('app renewal', pg_temp.receivers(f), 'off on');
    -- Turned back on by an invite or by support, then off by hand: stays off.
    UPDATE families SET subscription_status = 'expired' WHERE id = f;
    PERFORM enforce_subscription_grace_period();
    UPDATE receiver_settings SET is_active = TRUE WHERE deactivated_reason IS NOT NULL;
    PERFORM pg_temp.eq('on has no reason', pg_temp.receivers(f), 'off on');
    UPDATE receiver_settings rs SET is_active = FALSE FROM family_members fm WHERE fm.id = family_member_id AND family_id = f;
    UPDATE families SET subscription_status = 'active' WHERE id = f;
    PERFORM pg_temp.eq('hand off after a lapse', pg_temp.receivers(f), 'off off');
END $$;

-- 'cancelled' keeps check-ins to the end of the paid period, then the grace path.
DO $$
DECLARE f UUID := pg_temp.family('cancelled', 5); g UUID := pg_temp.family('cancelled', -60);
BEGIN
    PERFORM pg_temp.eq('paid time left', pg_temp.dispatched(f), '2');
    PERFORM enforce_subscription_grace_period();
    PERFORM pg_temp.eq('job leaves it', pg_temp.state(f), 'cancelled family 3 5');
    PERFORM pg_temp.eq('cancelled long ago gets nothing', pg_temp.state(g) || ' ' || pg_temp.receivers(g) || ' ' || pg_temp.dispatched(g),
        'expired family 3 -60 off:subscription_expired off:subscription_expired 0');
    UPDATE families SET subscription_expires_at = pg_temp.day(-0.5) WHERE id = f;
    PERFORM pg_temp.eq('no gap before the job runs', pg_temp.dispatched(f), '2');
    PERFORM enforce_subscription_grace_period();
    PERFORM pg_temp.eq('grace', split_part(pg_temp.state(f), ' ', 1) || ' ' || pg_temp.dispatched(f), 'grace_period 2');
    UPDATE families SET subscription_expires_at = pg_temp.day(-7.1) WHERE id = f;
    PERFORM enforce_subscription_grace_period();
    PERFORM pg_temp.eq('expired', split_part(pg_temp.state(f), ' ', 1) || ' ' || pg_temp.dispatched(f), 'expired 0');

    f := pg_temp.family('cancelled', -7.1);
    PERFORM pg_temp.eq('grace is not longer than 7 days', pg_temp.dispatched(f), '0');
    f := pg_temp.family('cancelled', 1);
    PERFORM pg_temp.eq('renews after all', pg_temp.notify(f, 'DID_RENEW', 1, 31), 'applied');
    PERFORM pg_temp.eq('active again', pg_temp.state(f), 'active family 3 31');
    ASSERT subscription_allows_checkins('active', NULL) AND subscription_allows_checkins('grace_period', NOW() - INTERVAL '1 year')
        AND NOT subscription_allows_checkins('expired', NOW() + INTERVAL '1 day')
        AND NOT subscription_allows_checkins('cancelled', NULL), 'as before for the rest';
END $$;

-- Older and repeated notifications change nothing.
DO $$
DECLARE f UUID := pg_temp.family('active', 1); v_id UUID := gen_random_uuid(); v_before TEXT; t TEXT;
BEGIN
    PERFORM pg_temp.eq('first', pg_temp.notify(f, 'DID_RENEW', 1, 31, p_uuid => v_id), 'applied');
    UPDATE families SET max_viewers = 9 WHERE id = f;
    SELECT x::text INTO v_before FROM families x WHERE x.id = f;
    PERFORM pg_temp.eq('replay', pg_temp.notify(f, 'EXPIRED', 2, 2, p_uuid => v_id), 'duplicate');
    FOREACH t IN ARRAY ARRAY['SUBSCRIBED', 'DID_RENEW', 'DID_CHANGE_RENEWAL_PREF', 'DID_FAIL_TO_RENEW', 'GRACE_PERIOD_EXPIRED', 'EXPIRED', 'REFUND', 'REVOKE'] LOOP
        PERFORM pg_temp.eq(t || ' for the period before', pg_temp.notify(f, t, -29, 1, p_signed => 2,
            p_refunded => CASE WHEN t IN ('REFUND', 'REVOKE') THEN 0 END), 'superseded');
        PERFORM pg_temp.eq(t || ' for another, shorter subscription', pg_temp.notify(f, t, 2, 20, 'other' || t), 'not_current');
    END LOOP;
    PERFORM pg_temp.eq('older copy of the same transaction', pg_temp.notify(f, 'DID_RENEW', 1, 31, p_signed => 0.5), 'superseded');
    PERFORM pg_temp.eq('unknown type', pg_temp.notify(f, 'PRICE_INCREASE', 5, 60), 'stored');
    PERFORM pg_temp.eq('no purchase', apply_app_store_notification(gen_random_uuid(), 'TEST', NOW()), 'stored');
    PERFORM pg_temp.eq('new product', pg_temp.notify(f, 'DID_RENEW', 5, 60, p_product => 'gold.monthly'), 'unknown_product');
    ASSERT v_before = (SELECT x::text FROM families x WHERE x.id = f), 'family untouched';
    ASSERT (SELECT COUNT(*) FROM app_store_notifications WHERE outcome = 'stored') = 2, 'unknown types are kept';
    ASSERT (SELECT COUNT(*) FROM app_store_notifications WHERE notification_uuid = v_id) = 1, 'one row per id';
    ASSERT NOT EXISTS (SELECT 1 FROM app_store_transactions WHERE original_transaction_id LIKE 'other%'), 'left for the app to send';
END $$;

-- Before this purchase was ever recorded (an older app build sent it, in whole seconds).
DO $$
DECLARE f UUID := pg_temp.family('active', 20);
BEGIN
    UPDATE families SET subscription_expires_at = date_trunc('second', subscription_expires_at) WHERE id = f;
    PERFORM pg_temp.eq('late renewal', pg_temp.notify(f, 'DID_RENEW', -40, -10), 'not_current');
    PERFORM pg_temp.eq('late expiry', pg_temp.notify(f, 'EXPIRED', -40, -10), 'not_current');
    PERFORM pg_temp.eq('late refund', pg_temp.notify(f, 'REFUND', -40, -10, p_refunded => -1, p_signed => 0), 'not_current');
    PERFORM pg_temp.eq('unchanged', pg_temp.state(f), 'active family 3 20');
    PERFORM pg_temp.eq('refund of this period', pg_temp.notify(f, 'REFUND', -10, 20, p_refunded => -1, p_signed => 0), 'applied');
    PERFORM pg_temp.eq('refunded', pg_temp.state(f), 'grace_period family 3 -1');
    PERFORM pg_temp.eq('refund undone', pg_temp.notify(f, 'REFUND_REVERSED', -10, 20, p_signed => 0.1), 'applied');
    PERFORM pg_temp.eq('restored', pg_temp.state(f), 'active family 3 20');
    PERFORM pg_temp.eq('revoked', pg_temp.notify(f, 'REVOKE', -10, 20, p_refunded => 0, p_signed => 0.2), 'applied');
    PERFORM pg_temp.eq('revoked', pg_temp.state(f), 'grace_period family 3 0');
END $$;

-- Apple renews up to a day early. An app that has not seen the renewal then sends the
-- period before it, and its write shortens the family row. The renewal must still count.
DO $$
DECLARE f UUID; v_status TEXT;
BEGIN
    FOREACH v_status IN ARRAY ARRAY['active', 'grace_period', 'cancelled', 'expired'] LOOP
        f := pg_temp.family('active', 0.5);
        PERFORM pg_temp.eq('early renewal', pg_temp.notify(f, 'DID_RENEW', 0.5, 30.5, p_signed => -0.1), 'applied');
        UPDATE families SET subscription_expires_at = pg_temp.day(0.5) WHERE id = f;
        -- 9 days later.
        UPDATE families SET subscription_expires_at = pg_temp.day(-8.5), subscription_status = v_status::subscription_status WHERE id = f;
        UPDATE app_store_transactions SET ends_at = pg_temp.day(22) WHERE original_transaction_id = f::text;
        PERFORM enforce_subscription_grace_period();
        PERFORM pg_temp.eq('paid, was ' || v_status, pg_temp.state(f) || ' ' || pg_temp.receivers(f) || ' ' || pg_temp.dispatched(f),
            CASE v_status WHEN 'cancelled' THEN 'cancelled' ELSE 'active' END || ' family 3 22 on on 2');

        -- Refunded, or only an add-on left: nothing holds the family up.
        UPDATE families SET subscription_expires_at = pg_temp.day(-8.5) WHERE id = f;
        UPDATE app_store_transactions SET ends_at = pg_temp.day(-8.5) WHERE original_transaction_id = f::text;
        PERFORM record_app_store_transaction((SELECT owner_id FROM families WHERE id = f), 'extra' || f, 'a',
            'net.wellvo.addon.receiver', 'Production', NOW(), NOW(), pg_temp.day(22));
        PERFORM enforce_subscription_grace_period();
        PERFORM enforce_subscription_grace_period();
        PERFORM pg_temp.eq('not paid', pg_temp.state(f) || ' ' || pg_temp.dispatched(f), 'expired family 3 -9 0');
    END LOOP;
END $$;

-- A failed renewal: Apple's grace period can outlast our 7 days.
DO $$
DECLARE f UUID := pg_temp.family('active', -8);
BEGIN
    PERFORM pg_temp.eq('failed', pg_temp.notify(f, 'DID_FAIL_TO_RENEW', -38, -8, p_signed => -8, p_grace => 8), 'applied');
    PERFORM enforce_subscription_grace_period();
    PERFORM pg_temp.eq('Apple still retrying', pg_temp.state(f) || ' ' || pg_temp.dispatched(f), 'grace_period family 3 -8 2');
    PERFORM pg_temp.eq('grace over', pg_temp.notify(f, 'GRACE_PERIOD_EXPIRED', -38, -8, p_signed => 0, p_grace => 0), 'applied');
    PERFORM enforce_subscription_grace_period();
    PERFORM pg_temp.eq('expired', pg_temp.state(f) || ' ' || pg_temp.dispatched(f), 'expired family 3 -8 0');
    PERFORM pg_temp.eq('recovered', pg_temp.notify(f, 'DID_RENEW', 0, 30, p_signed => 0.1), 'applied');
    PERFORM pg_temp.eq('recovered', pg_temp.state(f) || ' ' || pg_temp.dispatched(f), 'active family 3 30 2');
END $$;

-- Changing plan. A paid receiver is never switched off.
DO $$
DECLARE f UUID := pg_temp.family('active', NULL, 'free', 1, 1);
BEGIN
    PERFORM pg_temp.notify(f, 'SUBSCRIBED', -10, 355, p_product => 'caregiver.yearly');
    PERFORM pg_temp.eq('upgrade ends sooner', pg_temp.notify(f, 'DID_CHANGE_RENEWAL_PREF', 0, 30, p_product => 'familyplus.monthly'), 'applied');
    PERFORM pg_temp.eq('upgraded', pg_temp.state(f), 'active family_plus 6 30');
    -- A downgrade is announced with the current plan's transaction and starts at renewal.
    PERFORM pg_temp.notify(f, 'DID_CHANGE_RENEWAL_PREF', 0, 30, p_product => 'familyplus.monthly', p_signed => 1);
    PERFORM pg_temp.eq('not yet', pg_temp.state(f), 'active family_plus 6 30');
    PERFORM pg_temp.notify(f, 'DID_RENEW', 30, 60, p_product => 'family.monthly');
    PERFORM pg_temp.eq('downgraded', pg_temp.state(f), 'active family 3 60');

    -- Four receivers, the fourth on a paid add-on the app last sent 40 days ago.
    f := pg_temp.family('active', 1, 'family', 4, 4);
    PERFORM record_app_store_transaction((SELECT owner_id FROM families WHERE id = f), 'addon', 'a1',
        'net.wellvo.addon.receiver', 'Production', pg_temp.day(-40), pg_temp.day(-40), pg_temp.day(-10));
    UPDATE app_store_transactions SET updated_at = pg_temp.day(-40) WHERE original_transaction_id = 'addon';
    PERFORM pg_temp.notify(f, 'DID_RENEW', 1, 31);
    PERFORM pg_temp.eq('plan renewal keeps the add-on seat', pg_temp.state(f) || ' ' || pg_temp.active_members(f), 'active family 4 31 4');
    -- A notification is not the app sending its purchases (00058). A day later the
    -- app sends the plan first, and the add-on must still count.
    UPDATE app_store_transactions SET updated_at = updated_at - INTERVAL '1 day';
    ASSERT active_app_store_addons((SELECT owner_id FROM families WHERE id = f)) = '["net.wellvo.addon.receiver"]', 'add-on still counts';
    PERFORM pg_temp.eq('add-on renews', pg_temp.notify(f, 'DID_RENEW', -10, 20, 'addon', 'addon.receiver'), 'applied');
    PERFORM pg_temp.eq('add-on refunded', pg_temp.notify(f, 'REFUND', -10, 20, 'addon', 'addon.receiver', -1, 0), 'applied');
    PERFORM pg_temp.eq('plan untouched by the add-on', pg_temp.state(f), 'active family 4 31');

    -- A smaller plan bought separately while the larger is paid for.
    f := pg_temp.family('active', 10, 'family_plus', 5, 6);
    PERFORM pg_temp.notify(f, 'SUBSCRIBED', 0, 30, p_product => 'caregiver.monthly');
    PERFORM pg_temp.eq('larger plan stands', pg_temp.state(f) || ' ' || pg_temp.active_members(f), 'active family_plus 6 30 5');
    -- Resubscribing to a smaller plan after a lapse is a real downgrade.
    f := pg_temp.family('grace_period', -3, 'family_plus', 5, 6);
    PERFORM pg_temp.notify(f, 'SUBSCRIBED', 0, 30, p_product => 'caregiver.monthly');
    PERFORM pg_temp.eq('smaller plan', pg_temp.state(f) || ' ' || pg_temp.active_members(f), 'active caregiver 1 30 1');
    -- Paid on Google Play, or granted by us: no expiry.
    f := pg_temp.family('active', NULL, 'family_plus', 5, 6);
    PERFORM pg_temp.eq('Play', pg_temp.notify(f, 'DID_RENEW', 0, 30, p_product => 'caregiver.monthly'), 'not_current');
    PERFORM pg_temp.eq('Play', pg_temp.notify(f, 'EXPIRED', -30, 0, p_product => 'caregiver.monthly'), 'not_current');
    PERFORM pg_temp.eq('Play plan stands', pg_temp.state(f), 'active family_plus 6 never');
END $$;

-- Whose purchase it is.
DO $$
DECLARE f UUID := pg_temp.family('active', 1); g UUID := pg_temp.family('active', 1); v_receiver UUID;
BEGIN
    PERFORM pg_temp.eq('no account', pg_temp.notify(NULL, 'DID_RENEW', 1, 31, 'untied'), 'no_account');
    SELECT user_id INTO v_receiver FROM family_members WHERE family_id = f AND role = 'receiver' LIMIT 1;
    PERFORM pg_temp.eq('no family', apply_app_store_notification(gen_random_uuid(), 'DID_RENEW', NOW(), NULL, 'Production', v_receiver,
        'r', 'r', 'net.wellvo.family.monthly', NOW(), NOW(), pg_temp.day(30), pg_temp.day(30), NULL, 'family', 3, 5), 'no_family');
    -- Bought without an account, and tied to one when the app sent it.
    PERFORM record_app_store_transaction((SELECT owner_id FROM families WHERE id = f), 'tied', 't0',
        'net.wellvo.family.monthly', 'Production', pg_temp.day(-29), pg_temp.day(-29), pg_temp.day(1));
    PERFORM pg_temp.eq('known purchase', pg_temp.notify(NULL, 'DID_RENEW', 1, 31, 'tied'), 'applied');
    PERFORM pg_temp.eq('its owner', pg_temp.state(f), 'active family 3 31');
    PERFORM pg_temp.eq('held by another account', pg_temp.notify(g, 'DID_RENEW', 31, 61, 'tied'), 'applied');
    PERFORM pg_temp.eq('its owner, not the named one', pg_temp.state(f) || ', ' || pg_temp.state(g), 'active family 3 61, active family 3 1');
END $$;

-- The edge functions' role can call it, clients can do nothing here.
CREATE TEMP TABLE service_family AS SELECT pg_temp.family('expired', -9) AS id;
SELECT enforce_subscription_grace_period();
GRANT SELECT ON service_family TO service_role;
SET LOCAL ROLE service_role;
SELECT pg_temp.eq('service_role', pg_temp.notify(id, 'DID_RENEW', 0, 30), 'applied') FROM service_family;
SELECT pg_temp.eq('service_role', pg_temp.receivers(id), 'on on') FROM service_family;
RESET ROLE;
DO $$
DECLARE r TEXT; v_fn regprocedure := (SELECT oid FROM pg_proc WHERE proname = 'apply_app_store_notification');
BEGIN
    ASSERT has_function_privilege('service_role', v_fn, 'EXECUTE');
    FOREACH r IN ARRAY ARRAY['anon', 'authenticated'] LOOP
        ASSERT NOT has_table_privilege(r, 'app_store_notifications', 'SELECT, INSERT, UPDATE, DELETE'), r;
        ASSERT NOT has_function_privilege(r, v_fn, 'EXECUTE'), r;
    END LOOP;
    ASSERT (SELECT relrowsecurity FROM pg_class WHERE oid = 'app_store_notifications'::regclass), 'RLS on';
END $$;

-- Erasing an account removes its notifications.
SELECT set_config('request.jwt.claim.sub', (SELECT owner_id::text FROM families f JOIN service_family USING (id)), TRUE);
DO $$
DECLARE v_user UUID := auth.uid();
BEGIN
    ASSERT EXISTS (SELECT 1 FROM app_store_notifications WHERE user_id = v_user), 'has one';
    PERFORM delete_user_account(v_user);
    ASSERT NOT EXISTS (SELECT 1 FROM app_store_notifications WHERE user_id = v_user), 'erased';
END $$;

-- Replaying the migration keeps rows and marks nobody. The first run marks the
-- receivers the old job turned off, and only those in expired families.
CREATE TEMP TABLE replay AS SELECT pg_temp.family('expired', -20, 'family', 1) AS lapsed, pg_temp.family('active', 20, 'family', 1) AS paying;
SELECT pg_temp.off_by_hand(lapsed), pg_temp.off_by_hand(paying) FROM replay;
CREATE TEMP TABLE before AS SELECT * FROM app_store_notifications;
\set m59 `sed -E '/^(BEGIN|COMMIT);$/d' supabase/migrations/00059_app_store_notifications.sql`
:m59
DO $$ BEGIN ASSERT NOT EXISTS (SELECT * FROM before EXCEPT SELECT * FROM app_store_notifications), 'kept'; END $$;
SELECT pg_temp.eq('replay marks nobody', pg_temp.receivers(lapsed) || ', ' || pg_temp.receivers(paying), 'off, off') FROM replay;
DROP TRIGGER receiver_settings_clear_deactivated_reason ON receiver_settings;
ALTER TABLE receiver_settings DROP COLUMN deactivated_reason;
:m59
SELECT pg_temp.eq('first run', pg_temp.receivers(lapsed) || ', ' || pg_temp.receivers(paying), 'off:subscription_expired, off') FROM replay;
