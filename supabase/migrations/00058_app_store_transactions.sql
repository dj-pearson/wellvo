-- Daily OK: Tie each verified App Store purchase to one account.
-- Migration: 00058_app_store_transactions (story TOP-007)
--
-- subscription-webhook calls record_app_store_transaction() after it has
-- verified Apple's signature. An original transaction id identifies one
-- purchase across all its renewals and plan changes, so it is the primary key:
-- the first account to present it owns it, and the row keeps the newest
-- transaction seen.
--
-- BACKWARD-COMPATIBLE (CLAUDE.md, section A): one new table and two new
-- functions. Edge functions deployed before it do not call it; those deployed
-- ahead of it log the missing function and serve the purchase (log mode).
-- Safe to replay.

BEGIN;

CREATE TABLE IF NOT EXISTS app_store_transactions (
    original_transaction_id TEXT PRIMARY KEY,
    -- CASCADE: erasing an account removes its purchases here and frees the
    -- subscription for the account its owner opens next.
    user_id UUID NOT NULL REFERENCES users(id) ON DELETE CASCADE,
    -- The newest transaction processed for this purchase.
    transaction_id TEXT NOT NULL,
    product_id TEXT NOT NULL,
    environment TEXT NOT NULL,
    purchased_at TIMESTAMPTZ NOT NULL,
    signed_at TIMESTAMPTZ NOT NULL,
    -- Expiry, or the refund date when Apple took the purchase back.
    ends_at TIMESTAMPTZ,
    created_at TIMESTAMPTZ NOT NULL DEFAULT NOW(),
    updated_at TIMESTAMPTZ NOT NULL DEFAULT NOW()
);

CREATE INDEX IF NOT EXISTS idx_app_store_transactions_user ON app_store_transactions(user_id);

-- RLS on with no policy, and no client grants: server-side only.
ALTER TABLE app_store_transactions ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON TABLE app_store_transactions FROM PUBLIC, anon, authenticated;
GRANT SELECT, INSERT, UPDATE ON TABLE app_store_transactions TO service_role;

-- Product ids of the add-ons a user still holds.
--
-- Lowering a family's seat limit deactivates its newest receivers for good
-- (00005), and nothing tells this server about a renewal until the app sends it.
-- The plan is often sent first, so an add-on past its date may simply not have
-- been sent yet. It counts as gone only when both hold:
--   * it ended over 7 days ago, the grace a plan gets in 00005;
--   * the app has sent purchases since it ended, at least an hour ago, so a
--     renewal would have arrived with them.
-- p_heard_at: when the app last sent purchases, if this call follows a write that
-- would hide it.
CREATE OR REPLACE FUNCTION active_app_store_addons(p_user_id UUID, p_heard_at TIMESTAMPTZ DEFAULT NULL)
RETURNS JSONB
LANGUAGE sql STABLE
SET search_path = public, pg_temp AS $$
    SELECT COALESCE(jsonb_agg(product_id ORDER BY product_id), '[]'::jsonb)
    FROM app_store_transactions
    WHERE user_id = p_user_id
      AND product_id LIKE '%.addon.%'
      AND (ends_at IS NULL
           OR ends_at > NOW() - INTERVAL '7 days'
           OR ends_at >= COALESCE(
               p_heard_at,
               (SELECT MAX(updated_at) FROM app_store_transactions
                WHERE user_id = p_user_id AND updated_at < NOW() - INTERVAL '1 hour'),
               '-infinity'));
$$;

-- Returns {"outcome": ..., "active_addons": [product ids]}.
--   recorded:      new, or the same transaction again. Apply it.
--   superseded:    a newer transaction of this purchase was already applied.
--   other_account: the purchase belongs to a different user. Nothing is changed.
CREATE OR REPLACE FUNCTION record_app_store_transaction(
    p_user_id UUID,
    p_original_transaction_id TEXT,
    p_transaction_id TEXT,
    p_product_id TEXT,
    p_environment TEXT,
    p_purchased_at TIMESTAMPTZ,
    p_signed_at TIMESTAMPTZ,
    p_ends_at TIMESTAMPTZ
)
RETURNS JSONB
LANGUAGE plpgsql
SET search_path = public, pg_temp AS $$
DECLARE
    v_outcome TEXT := 'recorded';
    v_heard_at TIMESTAMPTZ;
BEGIN
    SELECT MAX(updated_at) INTO v_heard_at
    FROM app_store_transactions
    WHERE user_id = p_user_id AND updated_at < NOW() - INTERVAL '1 hour';

    -- One statement, so two accounts presenting the same purchase at the same
    -- moment cannot both get it.
    INSERT INTO app_store_transactions AS t (
        original_transaction_id, user_id, transaction_id, product_id, environment,
        purchased_at, signed_at, ends_at
    ) VALUES (
        p_original_transaction_id, p_user_id, p_transaction_id, p_product_id, p_environment,
        p_purchased_at, p_signed_at, p_ends_at
    )
    ON CONFLICT (original_transaction_id) DO UPDATE SET
        transaction_id = EXCLUDED.transaction_id,
        product_id = EXCLUDED.product_id,
        environment = EXCLUDED.environment,
        purchased_at = EXCLUDED.purchased_at,
        signed_at = EXCLUDED.signed_at,
        ends_at = EXCLUDED.ends_at,
        updated_at = NOW()
    WHERE t.user_id = EXCLUDED.user_id
      AND (EXCLUDED.purchased_at, EXCLUDED.signed_at) >= (t.purchased_at, t.signed_at);

    IF NOT FOUND THEN
        SELECT CASE WHEN user_id = p_user_id THEN 'superseded' ELSE 'other_account' END
        INTO v_outcome
        FROM app_store_transactions
        WHERE original_transaction_id = p_original_transaction_id;
    END IF;

    RETURN jsonb_build_object(
        'outcome', v_outcome,
        'active_addons', active_app_store_addons(p_user_id, v_heard_at)
    );
END;
$$;

REVOKE EXECUTE ON FUNCTION record_app_store_transaction(
    UUID, TEXT, TEXT, TEXT, TEXT, TIMESTAMPTZ, TIMESTAMPTZ, TIMESTAMPTZ
) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION record_app_store_transaction(
    UUID, TEXT, TEXT, TEXT, TEXT, TIMESTAMPTZ, TIMESTAMPTZ, TIMESTAMPTZ
) TO service_role;

REVOKE EXECUTE ON FUNCTION active_app_store_addons(UUID, TIMESTAMPTZ) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION active_app_store_addons(UUID, TIMESTAMPTZ) TO service_role;

COMMIT;
