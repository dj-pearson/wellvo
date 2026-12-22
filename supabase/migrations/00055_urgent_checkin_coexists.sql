-- Daily OK: Let a Need Help / Call Me / kid SOS row share a day with "I'm OK".
-- Migration: 00055_urgent_checkin_coexists  (TOP-001)
--
-- idx_checkins_unique_daily_slot (00053) allows one check-in per receiver,
-- family, local day and slot, whatever it says. So a receiver who had already
-- checked in could not have a later request for help recorded that day. The
-- index now covers routine check-ins only. Repeats of an urgent response are
-- collapsed by process-checkin-response, on a two-minute window.
--
-- The index NAME is kept, and the definition still names local_date, so a
-- replay of 00044, 00049 or 00053 stays a no-op (see 00053).
--
-- BACKWARD-COMPATIBLE (CLAUDE.md section A): the predicate only narrows which
-- rows are constrained, so everything accepted before still is, and the build
-- cannot fail on existing data. The edge function works on either side of this
-- migration: before it, an urgent insert that collides falls back to the day's
-- existing row and the family is alerted anyway. Idempotent: safe to replay.

BEGIN;

DO $$
BEGIN
    IF NOT EXISTS (
        SELECT 1 FROM pg_indexes
        WHERE schemaname = 'public'
          AND indexname = 'idx_checkins_unique_daily_slot'
          AND indexdef LIKE '%local_date%'
          AND indexdef LIKE '%need_help%'
    ) THEN
        DROP INDEX IF EXISTS idx_checkins_unique_daily_slot;
        CREATE UNIQUE INDEX idx_checkins_unique_daily_slot
            ON checkins (receiver_id, family_id, local_date, COALESCE(slot_key, ''))
            WHERE local_date IS NOT NULL
              AND response_type NOT IN ('need_help', 'call_me')
              AND kid_response_type IS DISTINCT FROM 'sos';
    END IF;
END $$;

COMMIT;
