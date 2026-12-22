-- TOP-007: one App Store purchase serves one account, and replaying it is harmless.
INSERT INTO auth.users (id, email) VALUES
    ('00000000-0000-0000-0000-00000000000a', 'a@example.test'),
    ('00000000-0000-0000-0000-00000000000b', 'b@example.test');
INSERT INTO users (id, display_name) VALUES
    ('00000000-0000-0000-0000-00000000000a', 'A'),
    ('00000000-0000-0000-0000-00000000000b', 'B')
ON CONFLICT (id) DO NOTHING;

-- Times are days from now.
CREATE FUNCTION pg_temp.record(
    p_user TEXT, p_original TEXT, p_tx TEXT, p_product TEXT, p_bought INT, p_ends INT, p_signed INT DEFAULT NULL
) RETURNS JSONB LANGUAGE sql AS $$
    SELECT record_app_store_transaction(
        ('00000000-0000-0000-0000-00000000000' || p_user)::uuid, p_original, p_tx,
        'net.wellvo.' || p_product, 'Production', NOW() + p_bought * INTERVAL '1 day',
        NOW() + COALESCE(p_signed, p_bought) * INTERVAL '1 day', NOW() + p_ends * INTERVAL '1 day') $$;

CREATE FUNCTION pg_temp.expect(p_label TEXT, p_got JSONB, p_outcome TEXT, p_addons JSONB DEFAULT '[]') RETURNS VOID
LANGUAGE plpgsql AS $$
BEGIN
    IF p_got->>'outcome' IS DISTINCT FROM p_outcome OR p_got->'active_addons' IS DISTINCT FROM p_addons THEN
        RAISE EXCEPTION '%: expected % %, got %', p_label, p_outcome, p_addons, p_got;
    END IF;
END $$;

-- As the edge functions call it.
SET LOCAL ROLE service_role;
SELECT pg_temp.expect('first', pg_temp.record('a', '1000', '1', 'family.monthly', -40, -10), 'recorded');
CREATE TEMP TABLE before AS SELECT * FROM app_store_transactions;
SELECT pg_temp.expect('same user again', pg_temp.record('a', '1000', '1', 'family.monthly', -40, -10), 'recorded');
SELECT pg_temp.expect('another user', pg_temp.record('b', '1000', '1', 'family.monthly', -40, -10), 'other_account');
SELECT pg_temp.expect('another user, renewal', pg_temp.record('b', '1000', '2', 'family.monthly', -10, 20), 'other_account');
DO $$ BEGIN
    ASSERT (SELECT COUNT(*) FROM app_store_transactions) = 1, 'one row';
    ASSERT NOT EXISTS (SELECT * FROM app_store_transactions EXCEPT SELECT * FROM before), 'replays change nothing';
END $$;

SELECT pg_temp.expect('renewal', pg_temp.record('a', '1000', '2', 'familyplus.monthly', -10, 20), 'recorded');
SELECT pg_temp.expect('older transaction', pg_temp.record('a', '1000', '1', 'family.monthly', -40, -10), 'superseded');
SELECT pg_temp.expect('refund, signed later', pg_temp.record('a', '1000', '2', 'familyplus.monthly', -10, -1, 0), 'recorded');
SELECT pg_temp.expect('copy from before the refund', pg_temp.record('a', '1000', '2', 'familyplus.monthly', -10, 20), 'superseded');
DO $$ BEGIN
    ASSERT (SELECT transaction_id = '2' AND ends_at < NOW() FROM app_store_transactions), 'refund stands';
END $$;

SELECT pg_temp.expect('add-on', pg_temp.record('a', '3000', '5', 'addon.receiver', -1, 29), 'recorded',
    '["net.wellvo.addon.receiver"]');
SELECT pg_temp.expect('b has none of a''s add-ons', pg_temp.record('b', '4000', '6', 'family.monthly', -1, 29), 'recorded');
SELECT pg_temp.expect('refused, b still has none', pg_temp.record('b', '3000', '5', 'addon.receiver', -1, 29), 'other_account');

-- A plan renewal often reaches the server before the add-on's. The seat has to
-- survive that, or 00005 deactivates the receiver using it.
CREATE FUNCTION pg_temp.addon_state(p_ended INT, p_heard INTERVAL) RETURNS VOID LANGUAGE sql AS $$
    UPDATE app_store_transactions SET ends_at = NOW() - p_ended * INTERVAL '1 day' WHERE original_transaction_id = '3000';
    UPDATE app_store_transactions SET updated_at = NOW() - p_heard WHERE user_id = '00000000-0000-0000-0000-00000000000a' $$;
CREATE FUNCTION pg_temp.plan_again(p_label TEXT, p_addons JSONB) RETURNS VOID LANGUAGE plpgsql AS $$
BEGIN
    ASSERT active_app_store_addons('00000000-0000-0000-0000-00000000000a') = p_addons, p_label || ' (lookup)';
    PERFORM pg_temp.expect(p_label, pg_temp.record('a', '1000', '2', 'familyplus.monthly', -10, -1, 0), 'recorded', p_addons);
END $$;
SELECT pg_temp.addon_state(1, '6 hours');
SELECT pg_temp.plan_again('ended yesterday', '["net.wellvo.addon.receiver"]');
SELECT pg_temp.addon_state(30, '40 days');
SELECT pg_temp.plan_again('ended a month ago, app silent since', '["net.wellvo.addon.receiver"]');
SELECT pg_temp.plan_again('same launch, plan sent twice', '["net.wellvo.addon.receiver"]');
SELECT pg_temp.addon_state(30, '1 day');
SELECT pg_temp.plan_again('ended a month ago, app heard from since', '[]');

-- Clients can neither read the table nor call the function.
RESET ROLE;
DO $$
DECLARE r TEXT;
BEGIN
    FOREACH r IN ARRAY ARRAY['anon', 'authenticated'] LOOP
        ASSERT NOT has_table_privilege(r, 'app_store_transactions', 'SELECT, INSERT, UPDATE, DELETE'), r;
        ASSERT NOT has_function_privilege(r, 'record_app_store_transaction(uuid,text,text,text,text,timestamptz,timestamptz,timestamptz)', 'EXECUTE'), r;
        ASSERT NOT has_function_privilege(r, 'active_app_store_addons(uuid,timestamptz)', 'EXECUTE'), r;
    END LOOP;
    ASSERT (SELECT relrowsecurity FROM pg_class WHERE oid = 'app_store_transactions'::regclass), 'RLS on';
END $$;

-- Erasing an account removes its purchases and frees the subscription.
SELECT set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-00000000000a', TRUE);
SELECT delete_user_account('00000000-0000-0000-0000-00000000000a');
SELECT pg_temp.expect('after erasure', pg_temp.record('b', '1000', '2', 'familyplus.monthly', -10, 20), 'recorded');

-- The migration can be replayed without losing rows.
\set m58 `sed -E '/^(BEGIN|COMMIT);$/d' supabase/migrations/00058_app_store_transactions.sql`
:m58
DO $$ BEGIN ASSERT (SELECT COUNT(*) FROM app_store_transactions) = 2, 'kept'; END $$;
