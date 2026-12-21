-- 00055: an urgent response can share a day with "I'm OK"; routine ones cannot.
-- Runs the real migration files (minus their BEGIN/COMMIT, since every test is
-- one rolled-back transaction) so "before" and "after" are what production gets.
\set m44 `sed -E '/^(BEGIN|COMMIT);$/d' supabase/migrations/00044_checkin_slots.sql`
\set m53 `sed -E '/^(BEGIN|COMMIT);$/d' supabase/migrations/00053_checkin_local_day_dedup.sql`
\set m55 `sed -E '/^(BEGIN|COMMIT);$/d' supabase/migrations/00055_urgent_checkin_coexists.sql`

INSERT INTO auth.users (id, email) VALUES
    ('00000000-0000-0000-0000-000000000001', 'owner@example.test'),
    ('00000000-0000-0000-0000-000000000002', 'receiver@example.test');
INSERT INTO users (id, display_name) VALUES
    ('00000000-0000-0000-0000-000000000001', 'Owner'),
    ('00000000-0000-0000-0000-000000000002', 'Receiver')
ON CONFLICT (id) DO NOTHING;
INSERT INTO families (id, name, owner_id) VALUES
    ('00000000-0000-0000-0000-0000000000f1', 'Test', '00000000-0000-0000-0000-000000000001');

-- True when the insert is accepted, false when a unique index refuses it.
CREATE FUNCTION pg_temp.try_checkin(p_response TEXT, p_kid TEXT, p_slot TEXT, p_day DATE)
RETURNS BOOLEAN LANGUAGE plpgsql AS $$
BEGIN
    INSERT INTO checkins (receiver_id, family_id, source, response_type, kid_response_type,
                          slot_key, checked_in_at, local_date)
    VALUES ('00000000-0000-0000-0000-000000000002', '00000000-0000-0000-0000-0000000000f1',
            'app', p_response, p_kid, p_slot, p_day + TIME '12:00', p_day);
    RETURN TRUE;
EXCEPTION WHEN unique_violation THEN
    RETURN FALSE;
END $$;

-- Before: the 00053 index refuses a request for help on a checked-in day.
DROP INDEX idx_checkins_unique_daily_slot;
:m53
DO $$
BEGIN
    ASSERT pg_temp.try_checkin('ok', NULL, NULL, '2026-03-01'), 'before: first ok';
    ASSERT NOT pg_temp.try_checkin('need_help', NULL, NULL, '2026-03-01'), 'before: need_help should collide';
    ASSERT NOT pg_temp.try_checkin('call_me', NULL, NULL, '2026-03-01'), 'before: call_me should collide';
    ASSERT NOT pg_temp.try_checkin('ok', 'sos', NULL, '2026-03-01'), 'before: kid sos should collide';
END $$;

-- After, over the data the old index left behind.
:m55
DO $$
BEGIN
    ASSERT pg_temp.try_checkin('need_help', NULL, NULL, '2026-03-01'), 'after: need_help beside ok';
    ASSERT pg_temp.try_checkin('need_help', NULL, NULL, '2026-03-01'), 'after: a second need_help that day';
    ASSERT pg_temp.try_checkin('call_me', NULL, NULL, '2026-03-01'), 'after: call_me beside ok';
    ASSERT pg_temp.try_checkin('ok', 'sos', NULL, '2026-03-01'), 'after: kid sos beside ok';

    -- Routine check-ins are still one per day and slot.
    ASSERT NOT pg_temp.try_checkin('ok', NULL, NULL, '2026-03-01'), 'after: second ok must collide';
    ASSERT NOT pg_temp.try_checkin('ok', 'picking_me_up', NULL, '2026-03-01'), 'after: other kid responses must collide';
    ASSERT pg_temp.try_checkin('ok', NULL, '20:00', '2026-03-01'), 'after: another slot';
    ASSERT NOT pg_temp.try_checkin('ok', NULL, '20:00', '2026-03-01'), 'after: same slot must collide';

    -- And an "I'm OK" can follow a request for help.
    ASSERT pg_temp.try_checkin('need_help', NULL, NULL, '2026-03-02'), 'after: need_help first';
    ASSERT pg_temp.try_checkin('ok', NULL, NULL, '2026-03-02'), 'after: ok following need_help';
END $$;

-- Replaying any migration that has built this index leaves the new one alone.
CREATE TEMP TABLE def AS
    SELECT indexdef FROM pg_indexes WHERE indexname = 'idx_checkins_unique_daily_slot';
:m44
:m53
:m55
DO $$
BEGIN
    ASSERT (SELECT count(*) FROM def) = 1, 'index exists';
    ASSERT (SELECT i.indexdef = d.indexdef FROM pg_indexes i, def d
            WHERE i.indexname = 'idx_checkins_unique_daily_slot'), 'replay changed the index';
END $$;
